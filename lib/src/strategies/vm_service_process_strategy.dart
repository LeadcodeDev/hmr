import 'dart:async';
import 'dart:collection';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:vm_service/vm_service.dart';

import '../domain/events.dart';
import '../orchestrator/runtime_bridge.dart';
import 'child_process.dart';
import 'run_strategy.dart';
import 'vm_service_launcher.dart';

typedef VmServiceLauncherFn = Future<LaunchResult> Function(
    File entrypoint, List<String> args);

enum OutputChannel { stdout, stderr }

/// Receives each line printed by the child.
typedef OutputHandler = void Function(OutputChannel channel, String line);

/// Default [OutputHandler]: prints on the matching stream of this process.
void printOutput(OutputChannel channel, String line) =>
    (channel == OutputChannel.stdout ? stdout : stderr).writeln(line);

/// Exit code of the `dart` executable when the program does not compile.
const _compileErrorExitCode = 254;

/// Stderr lines kept for crash reports. The VM prints the uncaught exception
/// last, and every line has already been shown live.
const _maxStderrLines = 1000;

class _ReloadRequest {
  String trigger;
  FsEvent? fileEvent;
  late final Future<ReloadOutcome> outcome;

  _ReloadRequest(this.trigger, this.fileEvent);
}

class VmServiceProcessStrategy implements RunStrategy {
  final File entrypoint;
  final List<String> args;
  final VmServiceLauncherFn _launcher;

  /// Defaults to [printOutput].
  final OutputHandler onOutput;

  /// Relayed to the child's stdin. Paused while no child is running, so bytes
  /// received during a restart reach the next child.
  final Stream<List<int>>? input;

  /// How long the child may take to exit on SIGTERM before it is killed.
  final Duration killTimeout;

  Process? _process;
  VmService? _service;
  String? _mainIsolateId;
  String? _serviceUri;
  String? _devToolsUri;
  RuntimeBridge? _bridge;
  StreamSubscription<List<int>>? _inputSub;
  bool _inputDone = false;
  Future<void> _lastOperation = Future.value();
  _ReloadRequest? _waiting;
  bool _disposed = false;

  final _events = StreamController<RunnerEvent>.broadcast();

  /// Runs [operation] once every earlier one is done, so that at most one
  /// child exists at any time.
  Future<T> _serialized<T>(Future<T> Function() operation) {
    final result = _lastOperation.then((_) => operation());
    _lastOperation = result.then((_) {}, onError: (_) {});
    return result;
  }

  void _emit(RunnerEvent e) {
    if (_events.isClosed) return;
    _events.add(e);
    unawaited(_bridge?.dispatch(e));
  }

  VmServiceProcessStrategy({
    required this.entrypoint,
    this.args = const [],
    this.input,
    this.onOutput = printOutput,
    this.killTimeout = const Duration(seconds: 5),
    VmServiceLauncherFn? launcher,
  }) : _launcher = launcher ?? launchWithVmService;

  @override
  Stream<RunnerEvent> get events => _events.stream;

  /// Launches the child. When it does not compile, emits [CompileFailed] and
  /// returns normally: the next [reload] launches it again.
  @override
  Future<void> start() => _serialized(_start);

  Future<void> _start() async {
    if (_disposed) return;
    final sw = Stopwatch()..start();
    try {
      await _launch();
    } on LaunchException catch (e) {
      _emit(CompileFailed(DateTime.now(), e.toString()));
      return;
    }
    _emit(RunnerStarted(
      DateTime.now(),
      elapsed: sw.elapsed,
      entrypoint: entrypoint.path,
      serviceUri: _serviceUri,
      devToolsUri: _devToolsUri,
    ));
  }

  Future<void> _launch() async {
    final result = await _launcher(entrypoint, args);
    final process = result.process;
    final service = result.service;
    _process = process;
    _service = service;
    _serviceUri = result.serviceUri;
    _devToolsUri = result.devToolsUri;
    final errors = Queue<String>();
    final stderrDone = Completer<void>();
    result.stdoutLines.listen((line) => onOutput(OutputChannel.stdout, line));
    result.stderrLines.listen(
      (line) {
        onOutput(OutputChannel.stderr, line);
        errors.add(line);
        if (errors.length > _maxStderrLines) errors.removeFirst();
      },
      onDone: () {
        if (!stderrDone.isCompleted) stderrDone.complete();
      },
      onError: (_, __) {
        if (!stderrDone.isCompleted) stderrDone.complete();
      },
    );
    Future<LaunchException> failure(int exitCode) async {
      await stderrDone.future
          .timeout(const Duration(seconds: 2), onTimeout: () {});
      await _killProcess();
      return LaunchException(exitCode, errors.join('\n'));
    }

    // Compilation runs after the VM service is up, so a broken entrypoint can
    // accept the connection, even answer a few calls, and only then exit.
    int? exitedWith;
    unawaited(process.exitCode.then((code) => exitedWith = code));
    try {
      _mainIsolateId = await _resolveMainIsolateId(service);
    } catch (_) {
      final exitCode = await process.exitWithin(const Duration(seconds: 2));
      throw await failure(exitCode);
    }
    _bridge = RuntimeBridge(service: service, isolateId: _mainIsolateId!);
    await _bridge!.init();
    if (exitedWith == _compileErrorExitCode) {
      throw await failure(_compileErrorExitCode);
    }
    _watchForCrash(process, errors, stderrDone.future);
    _relayInput(process);
  }

  void _relayInput(Process process) {
    final input = this.input;
    if (input == null) return;

    // Writing to a child that has just exited fails; its exit is reported
    // through the exit code.
    process.stdin.done.ignore();
    if (_inputDone) {
      process.stdin.close().ignore();
      return;
    }
    final sub = _inputSub ??= input.listen(null)
      ..onDone(() {
        _inputDone = true;
        _process?.stdin.close().ignore();
      });
    sub.onData(process.stdin.add);
    if (sub.isPaused) sub.resume();

    process.exitCode.then((_) {
      if (identical(process, _process)) _pauseInput();
    });
  }

  void _pauseInput() {
    final sub = _inputSub;
    if (sub != null && !sub.isPaused) sub.pause();
  }

  void _watchForCrash(
    Process process,
    Queue<String> errors,
    Future<void> stderrDone,
  ) {
    process.exitCode.then((code) async {
      if (code == 0 || !identical(process, _process)) return;
      // Wait for the stderr stream to fully drain so the stack trace is
      // complete — the OS may deliver the exit code before the last lines
      // are decoded. Cap the wait so a stuck stream can't block forever.
      await stderrDone.timeout(
        const Duration(seconds: 2),
        onTimeout: () {},
      );
      _emit(ProcessCrashed(DateTime.now(), code, errors.join('\n')));
    });
  }

  Future<String> _resolveMainIsolateId(VmService service) async {
    final vm = await service.getVM();
    final isolates = vm.isolates ?? [];
    final main = isolates.firstWhere(
      (i) => !(i.isSystemIsolate ?? false),
      orElse: () => isolates.first,
    );
    return main.id!;
  }

  /// A reload picks up everything on disk when it begins, so requests made
  /// while one is still waiting for its turn join it.
  @override
  Future<ReloadOutcome> reload({
    String trigger = 'manual',
    FsEvent? fileEvent,
  }) {
    final waiting = _waiting;
    if (waiting != null) {
      // The entrypoint decides between a reload and a restart: keep it.
      if (!_isEntrypoint(waiting.trigger)) {
        waiting.trigger = trigger;
        waiting.fileEvent = fileEvent;
      }
      return waiting.outcome;
    }

    final request = _waiting = _ReloadRequest(trigger, fileEvent);
    return request.outcome = _serialized(() {
      _waiting = null;
      return _doReload(request.trigger, request.fileEvent);
    });
  }

  bool _isEntrypoint(String trigger) =>
      p.canonicalize(trigger) == p.canonicalize(entrypoint.path);

  @override
  Future<ReloadOutcome> restart({
    String trigger = 'manual',
    FsEvent? fileEvent,
  }) =>
      _serialized(() => _doRestart(trigger, fileEvent));

  Future<ReloadOutcome> _doRestart(String trigger, FsEvent? fileEvent) async {
    if (_disposed) return ReloadOutcome.failed;
    _emit(CompileStarted(
      DateTime.now(),
      trigger,
      fileEvent: fileEvent,
      kind: ReloadKind.hotRestart,
    ));
    return _relaunch(Stopwatch()..start());
  }

  Future<ReloadOutcome> _doReload(String trigger, FsEvent? fileEvent) async {
    if (_disposed) return ReloadOutcome.failed;
    // Entry point changes require a full restart — main() won't re-execute
    // after a hot reload so any initialisation changes would be invisible.
    // We decide before emitting so the CompileStarted event carries the
    // correct kind hint for presenters.
    final isEntrypoint = _isEntrypoint(trigger);
    _emit(CompileStarted(
      DateTime.now(),
      trigger,
      fileEvent: fileEvent,
      kind: isEntrypoint ? ReloadKind.hotRestart : ReloadKind.hotReload,
    ));
    final sw = Stopwatch()..start();

    final service = _service;
    final isolateId = _mainIsolateId;
    if (isEntrypoint || service == null || isolateId == null) {
      return await _relaunch(sw);
    }

    try {
      final report = await service.reloadSources(isolateId, force: true);
      if (report.success ?? false) {
        _emit(CompileSucceeded(DateTime.now(), sw.elapsed));
        _emit(ReloadSucceeded(DateTime.now(), ReloadKind.hotReload));
        return ReloadOutcome.ok;
      }

      final notices = _notices(report);
      final reason = notices.map((n) => n['message']).join('\n');
      if (_isCompileError(notices)) {
        _emit(CompileFailed(DateTime.now(), reason));
        return ReloadOutcome.failed;
      }

      stderr.writeln('[hmr] hot-reload rejected '
          '(${reason.isEmpty ? 'no notices' : reason}) — restarting');
      return await _relaunch(sw);
    } on RPCError catch (e) {
      if (e.message == 'Service connection disposed') {
        return await _relaunch(sw);
      }
      _emit(CompileFailed(DateTime.now(), e.message));
      return ReloadOutcome.failed;
    } catch (_) {
      return await _relaunch(sw);
    }
  }

  static List<Map<Object?, Object?>> _notices(ReloadReport report) {
    final notices = report.json?['notices'];
    return notices is List ? notices.whereType<Map>().toList() : const [];
  }

  /// The VM names the offending `class` when it cannot apply a valid program;
  /// a program that does not compile only gets the compiler output.
  static bool _isCompileError(List<Map<Object?, Object?>> notices) =>
      notices.isNotEmpty &&
      notices.every((n) =>
          !n.containsKey('class') && '${n['message']}'.contains('Error: '));

  Future<ReloadOutcome> _relaunch(Stopwatch sw) async {
    try {
      await _killProcess();
      await _launch();
      _emit(CompileSucceeded(DateTime.now(), sw.elapsed));
      _emit(ReloadSucceeded(DateTime.now(), ReloadKind.hotRestart));
      return ReloadOutcome.fallbackUsed;
    } catch (restartErr) {
      _emit(CompileFailed(DateTime.now(), restartErr.toString()));
      return ReloadOutcome.failed;
    }
  }

  Future<void> _killProcess() async {
    _pauseInput();
    try {
      await _service?.dispose();
    } catch (_) {}
    _service = null;
    _mainIsolateId = null;
    _bridge = null;
    final proc = _process;
    _process = null; // clear before kill so _watchForCrash ignores this exit
    if (proc == null) return;
    proc.kill(ProcessSignal.sigterm);
    await proc.exitWithin(killTimeout);
  }

  @override
  Future<void> send(Object? message) async {
    if (message is RunnerEvent) await _bridge?.dispatch(message);
  }

  @override
  Future<void> dispose() {
    _disposed = true;
    return _serialized(_dispose);
  }

  Future<void> _dispose() async {
    if (_events.isClosed) return;
    await _killProcess();
    await _inputSub?.cancel();
    _emit(RunnerStopped(DateTime.now()));
    await _events.close();
  }
}
