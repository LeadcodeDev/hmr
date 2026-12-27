import 'dart:async';
import 'dart:collection';
import 'dart:io';

import 'package:hmr/src/domain/events.dart';
import 'package:hmr/src/strategies/run_strategy.dart';
import 'package:hmr/src/strategies/vm_service_launcher.dart';
import 'package:hmr/src/strategies/vm_service_process_strategy.dart';
import 'package:test/test.dart';
import 'package:vm_service/vm_service.dart';

// ---------------------------------------------------------------------------
// Fakes
// ---------------------------------------------------------------------------

/// Minimal Process stub — only kill() and exitCode are called by the strategy.
class _FakeProcess implements Process {
  final _exitCompleter = Completer<int>();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    if (!_exitCompleter.isCompleted) _exitCompleter.complete(0);
    return true;
  }

  /// Test helper: simulates a non-zero exit (e.g. uncaught exception in user
  /// code) without going through kill().
  void crashWith(int code) {
    if (!_exitCompleter.isCompleted) _exitCompleter.complete(code);
  }

  @override
  Future<int> get exitCode => _exitCompleter.future;

  @override
  int get pid => 0;
}

/// Minimal VmService stub — only getVM(), reloadSources(), and dispose() are used.
class _FakeVmService extends VmService {
  final Queue<bool> _reloadResults;
  bool disposed = false;

  _FakeVmService(List<bool> results)
      : _reloadResults = Queue.of(results),
        super(const Stream.empty(), (_) {});

  @override
  Future<VM> getVM() async {
    return VM()
      ..isolates = [
        IsolateRef(id: 'isolates/1', isSystemIsolate: false),
      ];
  }

  @override
  Future<Isolate> getIsolate(String isolateId) async {
    return Isolate(extensionRPCs: const []);
  }

  @override
  Future<ReloadReport> reloadSources(
    String isolateId, {
    bool? force,
    bool? pause,
    String? rootLibUri,
    String? packagesUri,
  }) async {
    final success = _reloadResults.removeFirst();
    return ReloadReport()..success = success;
  }

  @override
  Future<void> dispose() async {
    disposed = true;
  }
}

Process _fakeProcess() => _FakeProcess();

LaunchResult _fakeLaunchResult(_FakeVmService svc) => LaunchResult(
      process: _fakeProcess(),
      service: svc,
      stderrLines: const Stream<String>.empty(),
      serviceUri: 'http://127.0.0.1:0/test/',
      devToolsUri: null,
    );

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

void main() {
  late File entrypoint;

  setUp(() => entrypoint = File('lib/main.dart'));

  test('reload returns ok and emits hotReload when reloadSources succeeds',
      () async {
    final fakeService = _FakeVmService([true]);

    final strategy = VmServiceProcessStrategy(
      entrypoint: entrypoint,
      launcher: (_, __) async => _fakeLaunchResult(fakeService),
    );

    final events = <RunnerEvent>[];
    strategy.events.listen(events.add);

    await strategy.start();
    final outcome = await strategy.reload(trigger: 'test.dart');
    await strategy.dispose();

    expect(outcome, ReloadOutcome.ok);
    expect(events, [
      isA<RunnerStarted>(),
      isA<CompileStarted>(),
      isA<CompileSucceeded>(),
      isA<ReloadSucceeded>()
          .having((e) => e.kind, 'kind', ReloadKind.hotReload),
      isA<RunnerStopped>(),
    ]);
  });

  test('falls back to hotRestart when reloadSources reports failure', () async {
    int launchCount = 0;

    final strategy = VmServiceProcessStrategy(
      entrypoint: entrypoint,
      launcher: (_, __) async {
        launchCount++;
        // First launch: reload fails (shape change).
        // Second launch (after restart): succeeds.
        final svc = _FakeVmService(launchCount == 1 ? [false] : [true]);
        return _fakeLaunchResult(svc);
      },
    );

    final events = <RunnerEvent>[];
    strategy.events.listen(events.add);

    await strategy.start();
    final outcome = await strategy.reload(trigger: 'test.dart');
    await strategy.dispose();

    expect(launchCount, 2, reason: 'should restart after shape-change failure');
    expect(outcome, ReloadOutcome.fallbackUsed);
    expect(
      events,
      containsAllInOrder([
        isA<RunnerStarted>(),
        isA<CompileStarted>(),
        isA<CompileSucceeded>(),
        isA<ReloadSucceeded>()
            .having((e) => e.kind, 'kind', ReloadKind.hotRestart),
        isA<RunnerStopped>(),
      ]),
    );
  });

  test('restart() forces hotRestart and relaunches the child', () async {
    int launchCount = 0;

    final strategy = VmServiceProcessStrategy(
      entrypoint: entrypoint,
      launcher: (_, __) async {
        launchCount++;
        return _fakeLaunchResult(_FakeVmService(const []));
      },
    );

    final events = <RunnerEvent>[];
    strategy.events.listen(events.add);

    await strategy.start();
    final outcome = await strategy.restart(trigger: 'hotkey:R');
    await strategy.dispose();

    expect(launchCount, 2, reason: 'restart should relaunch');
    expect(outcome, ReloadOutcome.fallbackUsed);
    expect(
      events,
      containsAllInOrder([
        isA<RunnerStarted>(),
        isA<CompileStarted>().having((e) => e.trigger, 'trigger', 'hotkey:R'),
        isA<CompileSucceeded>(),
        isA<ReloadSucceeded>()
            .having((e) => e.kind, 'kind', ReloadKind.hotRestart),
        isA<RunnerStopped>(),
      ]),
    );
  });

  test('emits ProcessCrashed with the complete stack trace on non-zero exit',
      () async {
    final crashProc = _FakeProcess();
    final stderrCtl = StreamController<String>();

    final strategy = VmServiceProcessStrategy(
      entrypoint: entrypoint,
      launcher: (_, __) async => LaunchResult(
        process: crashProc,
        service: _FakeVmService(const []),
        stderrLines: stderrCtl.stream,
        serviceUri: 'http://127.0.0.1:0/test/',
        devToolsUri: null,
      ),
    );

    final events = <RunnerEvent>[];
    strategy.events.listen(events.add);

    await strategy.start();

    // Simulate the child writing an uncaught exception with a full trace
    // before exiting with a non-zero code.
    stderrCtl.add('Unhandled exception:');
    stderrCtl.add('StateError: simulated crash');
    stderrCtl.add('#0      MyService.connect (file:///app/lib/svc.dart:42:5)');
    stderrCtl.add('#1      main (file:///app/bin/main.dart:10:3)');
    stderrCtl.add('#2      _delayEntrypointInvocation.<anonymous closure>');
    await stderrCtl.close();
    crashProc.crashWith(255);

    // Wait for the watcher's debounced emit.
    await Future<void>.delayed(const Duration(milliseconds: 100));

    final crashes = events.whereType<ProcessCrashed>().toList();
    expect(crashes, hasLength(1));
    expect(crashes.single.exitCode, 255);
    final trace = crashes.single.stderr;
    // Every line must survive verbatim — no truncation.
    expect(trace, contains('Unhandled exception:'));
    expect(trace, contains('StateError: simulated crash'));
    expect(trace, contains('#0      MyService.connect'));
    expect(trace, contains('#1      main'));
    expect(trace, contains('#2      _delayEntrypointInvocation'));

    await strategy.dispose();
  });

  test('killed process (exit 0 via kill) does NOT emit ProcessCrashed',
      () async {
    final strategy = VmServiceProcessStrategy(
      entrypoint: entrypoint,
      launcher: (_, __) async => _fakeLaunchResult(_FakeVmService(const [])),
    );

    final events = <RunnerEvent>[];
    strategy.events.listen(events.add);

    await strategy.start();
    await strategy.dispose();

    expect(events.whereType<ProcessCrashed>(), isEmpty);
  });

  test('dispose emits RunnerStopped', () async {
    final strategy = VmServiceProcessStrategy(
      entrypoint: entrypoint,
      launcher: (_, __) async => _fakeLaunchResult(_FakeVmService([])),
    );

    final events = <RunnerEvent>[];
    strategy.events.listen(events.add);

    await strategy.start();
    await strategy.dispose();

    expect(events.last, isA<RunnerStopped>());
  });

  test('reloads requested while one is waiting share it', () async {
    final service = _FakeVmService([true, true]);
    final strategy = VmServiceProcessStrategy(
      entrypoint: entrypoint,
      launcher: (_, __) async => _fakeLaunchResult(service),
    );
    final events = <RunnerEvent>[];
    strategy.events.listen(events.add);
    await strategy.start();

    final running = strategy.reload(trigger: 'a.dart');
    await Future<void>.delayed(Duration.zero);
    final joined = [
      strategy.reload(trigger: 'b.dart'),
      strategy.reload(trigger: 'c.dart'),
      strategy.reload(trigger: 'd.dart'),
    ];
    await Future.wait([running, ...joined]);
    await strategy.dispose();

    expect(
      events.whereType<CompileStarted>().map((e) => e.trigger),
      ['a.dart', 'd.dart'],
    );
  });

  test('a joined entrypoint change still forces a restart', () async {
    var launches = 0;
    final strategy = VmServiceProcessStrategy(
      entrypoint: entrypoint,
      launcher: (_, __) async {
        launches++;
        return _fakeLaunchResult(_FakeVmService([true]));
      },
    );
    await strategy.start();

    await Future.wait([
      strategy.reload(trigger: 'a.dart'),
      strategy.reload(trigger: entrypoint.path),
      strategy.reload(trigger: 'b.dart'),
    ]);
    await strategy.dispose();

    expect(launches, 2);
  });

  test('the crash report keeps the end of a long stderr', () async {
    final process = _FakeProcess();
    final strategy = VmServiceProcessStrategy(
      entrypoint: entrypoint,
      onOutput: (_, __) {},
      launcher: (_, __) async => LaunchResult(
        process: process,
        service: _FakeVmService(const []),
        stderrLines: Stream.fromIterable([
          for (var i = 0; i < 5000; i++) 'log $i',
          'Unhandled exception:',
        ]),
        serviceUri: 'http://127.0.0.1:0/test/',
        devToolsUri: null,
      ),
    );
    final crash = strategy.events.firstWhere((e) => e is ProcessCrashed);
    await strategy.start();
    process.crashWith(255);

    final lines = ((await crash) as ProcessCrashed).stderr.split('\n');
    await strategy.dispose();

    expect(lines, hasLength(1000));
    expect(lines.last, 'Unhandled exception:');
  });
}
