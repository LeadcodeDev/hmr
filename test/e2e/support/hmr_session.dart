import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

const appEntrypoint = '''
import 'dart:async';
import '../lib/msg.dart';
void main() {
  Timer.periodic(const Duration(milliseconds: 100), (_) => print(msg()));
}
''';

const appPubspec = '''
name: app
environment:
  sdk: ^3.5.3
''';

/// A real `hmr` process supervising a throwaway project.
class HmrSession {
  final Directory root;
  final Process process;
  final List<String> stdoutLines = [];
  final List<String> stderrLines = [];
  int _cursor = 0;

  HmrSession._(this.root, this.process) {
    _collect(process.stdout, stdoutLines);
    _collect(process.stderr, stderrLines);
  }

  static Future<HmrSession> start({
    Map<String, String> files = const {},
    List<String> args = const ['--format=json'],
  }) async {
    final temp = await Directory.systemTemp.createTemp('hmr_e2e_');
    final root = Directory(await temp.resolveSymbolicLinks());
    final session = {
      'pubspec.yaml': appPubspec,
      'bin/app.dart': appEntrypoint,
      'lib/msg.dart': message('one'),
      ...files,
    };
    session.forEach((path, content) => _write(root, path, content));

    final hmrRoot = Directory.current.path;
    final process = await Process.start(
      'dart',
      [
        '--packages=${p.join(hmrRoot, '.dart_tool', 'package_config.json')}',
        p.join(hmrRoot, 'bin', 'hmr.dart'),
        ...args,
      ],
      workingDirectory: root.path,
    );
    return HmrSession._(root, process);
  }

  static String message(String text) => "String msg() => '$text';\n";

  List<Map<String, Object?>> get events => [
        for (final line in stdoutLines)
          if (line.startsWith('{')) jsonDecode(line) as Map<String, Object?>,
      ];

  void write(String path, String content) => _write(root, path, content);

  /// Waits for the next event called [name] or [or], skipping the ones before it.
  Future<Map<String, Object?>> next(String name, [String? or]) async {
    late Map<String, Object?> found;
    await until('event $name', () {
      final seen = events;
      while (_cursor < seen.length) {
        final event = seen[_cursor++];
        if (event['event'] == name || event['event'] == or) {
          found = event;
          return true;
        }
      }
      return false;
    });
    return found;
  }

  /// Waits for [name], then lets the file watcher settle.
  Future<Map<String, Object?>> ready([
    String name = 'started',
    String? or,
  ]) async {
    final event = await next(name, or);
    await Future<void>.delayed(const Duration(seconds: 1));
    return event;
  }

  /// Waits until the app prints [text] after this call.
  Future<void> prints(String text) {
    final from = stdoutLines.length;
    return until(
      'app output "$text"',
      () => stdoutLines.skip(from).any((l) => l.contains(text)),
    );
  }

  Future<void> until(String what, bool Function() condition) async {
    final deadline = DateTime.now().add(const Duration(seconds: 20));
    while (!condition()) {
      if (DateTime.now().isAfter(deadline)) {
        throw TimeoutException(
          'No $what.\nstdout:\n${stdoutLines.join('\n')}\n'
          'stderr:\n${stderrLines.join('\n')}',
        );
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }

  /// Command lines of the supervised app still running.
  List<String> get runningApps {
    final ps = Process.runSync('ps', ['-axo', 'command']);
    final app = p.join(root.path, 'bin', 'app.dart');
    return LineSplitter.split(ps.stdout as String)
        .where((command) => command.contains(app))
        .toList();
  }

  Future<void> dispose() async {
    process.kill();
    await process.exitCode.timeout(
      const Duration(seconds: 15),
      onTimeout: () {
        process.kill(ProcessSignal.sigkill);
        return process.exitCode;
      },
    );
    try {
      await root.delete(recursive: true);
    } on FileSystemException {
      // Windows keeps the directory locked while the killed child winds down.
    }
  }

  static void _write(Directory root, String path, String content) =>
      File(p.join(root.path, path))
        ..createSync(recursive: true)
        ..writeAsStringSync(content);

  static void _collect(Stream<List<int>> source, List<String> lines) => source
      .transform(const Utf8Decoder(allowMalformed: true))
      .transform(const LineSplitter())
      .listen(lines.add);
}
