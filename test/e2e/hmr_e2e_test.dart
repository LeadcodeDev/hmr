@Tags(['e2e'])
library;

import 'dart:io';

import 'package:test/test.dart';

import 'support/hmr_session.dart';

void main() {
  test('saving a file hot reloads the running app', () async {
    final hmr = await HmrSession.start();
    addTearDown(hmr.dispose);
    await hmr.ready();
    await hmr.prints('one');

    hmr.write('lib/msg.dart', HmrSession.message('two'));

    expect((await hmr.next('reloadSucceeded'))['kind'], 'reload');
    await hmr.prints('two');
  });

  test('saving the entrypoint restarts the app', () async {
    final hmr = await HmrSession.start();
    addTearDown(hmr.dispose);
    await hmr.ready();

    hmr.write('bin/app.dart', '$appEntrypoint// edited\n');

    expect((await hmr.next('reloadSucceeded'))['kind'], 'restart');
    await hmr.prints('one');
  });

  test('a syntax error keeps the app running and the next save reloads',
      () async {
    final hmr = await HmrSession.start();
    addTearDown(hmr.dispose);
    await hmr.ready();

    hmr.write('lib/msg.dart', "String msg() => 'broken'\n");

    final failure = await hmr.next('compileFailed');
    expect(failure['stderr'], contains("Expected ';' after this"));
    await hmr.prints('one');

    hmr.write('lib/msg.dart', HmrSession.message('fixed'));

    expect((await hmr.next('reloadSucceeded'))['kind'], 'reload');
    await hmr.prints('fixed');
  });

  test('a change the VM cannot reload falls back to a restart', () async {
    final hmr = await HmrSession.start(files: {
      'lib/msg.dart': "enum E { one }\nString msg() => E.one.name;\n",
    });
    addTearDown(hmr.dispose);
    await hmr.ready();

    hmr.write(
      'lib/msg.dart',
      "class E { static final name = 'two'; }\nString msg() => E.name;\n",
    );

    expect((await hmr.next('reloadSucceeded'))['kind'], 'restart');
    await hmr.prints('two');
  });

  test('the next save relaunches an app that crashed', () async {
    final hmr = await HmrSession.start();
    addTearDown(hmr.dispose);
    await hmr.ready();

    hmr.write('lib/msg.dart', "String msg() => throw StateError('boom');\n");
    expect((await hmr.next('processCrashed'))['stderr'], contains('boom'));

    hmr.write('lib/msg.dart', HmrSession.message('back'));

    expect((await hmr.next('reloadSucceeded'))['kind'], 'restart');
    await hmr.prints('back');
  });

  test('an app that does not compile at startup starts once fixed', () async {
    final hmr = await HmrSession.start(files: {
      'lib/msg.dart': "String msg() => 'broken'\n",
    });
    addTearDown(hmr.dispose);

    // A slow machine attaches first and sees the failure as a crash.
    final failure = await hmr.ready('compileFailed', 'processCrashed');
    expect(failure['stderr'], contains("Expected ';' after this"));

    hmr.write('lib/msg.dart', HmrSession.message('fixed'));

    expect((await hmr.next('reloadSucceeded'))['kind'], 'restart');
    await hmr.prints('fixed');
  });

  test('stderr written before hmr attaches is shown', () async {
    final hmr = await HmrSession.start(files: {
      'bin/app.dart': appEntrypoint
          .replaceFirst(
            'void main() {',
            "void main() {\n  stderr.writeln('early');",
          )
          .replaceFirst("import '../", "import 'dart:io';\nimport '../"),
    });
    addTearDown(hmr.dispose);
    await hmr.ready();

    final early = hmr.events.where((e) => e['line'] == 'early').single;
    expect(early, containsPair('event', 'output'));
    expect(early, containsPair('stream', 'stderr'));
  });

  test('quitting kills an app that ignores SIGTERM', () async {
    final hmr = await HmrSession.start(files: {
      'bin/app.dart': '''
import 'dart:async';
import 'dart:io';
void main() {
  ProcessSignal.sigterm.watch().listen((_) {});
  Timer.periodic(const Duration(seconds: 1), (_) {});
}
''',
    });
    addTearDown(hmr.dispose);
    await hmr.ready();

    hmr.process.kill();

    expect(await hmr.process.exitCode.timeout(const Duration(seconds: 12)), 0);
    expect(hmr.runningApps, isEmpty);
  }, testOn: '!windows');

  // The child used to outlive hmr depending on where the restart was.
  for (final delay in [100, 300, 400, 500, 700]) {
    test('quitting ${delay}ms into a restart leaves no child', () async {
      final hmr = await HmrSession.start();
      addTearDown(hmr.dispose);
      await hmr.ready();

      hmr.process.stdin.write('R');
      await hmr.process.stdin.flush();
      await Future<void>.delayed(Duration(milliseconds: delay));
      hmr.process.stdin.write('q');
      await hmr.process.stdin.flush();

      expect(await hmr.process.exitCode, 0);
      expect(hmr.runningApps, isEmpty);
    }, testOn: '!windows');
  }

  test('runtime file hooks fire in the app', () async {
    final hmrRoot = Directory.current.uri;
    final packages = File('.dart_tool/package_config.json')
        .readAsStringSync()
        .replaceFirst('"rootUri": "../"', '"rootUri": "$hmrRoot"');
    final hmr = await HmrSession.start(files: {
      '.dart_tool/package_config.json': packages,
      'bin/app.dart': '''
import 'dart:async';
import 'package:hmr/runtime.dart';
void main() {
  Hmr.instance.init();
  Hmr.instance.onFileCreated((c) => print('created \${c.path}'));
  Hmr.instance.onFileDeleted((c) => print('deleted \${c.path}'));
  Timer.periodic(const Duration(seconds: 1), (_) {});
}
''',
    });
    addTearDown(hmr.dispose);
    await hmr.ready();

    hmr.write('lib/extra.dart', '');
    await hmr.prints('created lib');
    File('${hmr.root.path}/lib/extra.dart').deleteSync();
    await hmr.prints('deleted lib');

    expect(hmr.events.map((e) => e['event']), contains('fileChanged'));
  });

  test('app output is wrapped, even when it is not UTF-8', () async {
    final hmr = await HmrSession.start(files: {
      'bin/app.dart': '''
import 'dart:io';
Future<void> main() async {
  stdout.add([0xff, 0x0a]);
  print('{"event":"fake"}');
  await Future<void>.delayed(const Duration(minutes: 1));
}
''',
    });
    addTearDown(hmr.dispose);
    await hmr.ready();

    final output = hmr.events.where((e) => e['event'] == 'output');
    expect(output.map((e) => e['line']), ['\uFFFD', '{"event":"fake"}']);
  });

  test('the ansi format leaves app output as is', () async {
    final hmr = await HmrSession.start(args: const []);
    addTearDown(hmr.dispose);

    await hmr.until('app output', () => hmr.stdoutLines.contains('one'));
  });

  test('--forward-stdin relays input to the app across restarts', () async {
    const echo = '''
import 'dart:convert';
import 'dart:io';
void main() => stdin
    .transform(utf8.decoder)
    .transform(const LineSplitter())
    .listen((l) => print('got \$l'), onDone: () => print('eof'));
''';
    final hmr = await HmrSession.start(
      files: {'bin/app.dart': echo},
      args: ['--format=json', '--forward-stdin'],
    );
    addTearDown(hmr.dispose);
    await hmr.ready();

    hmr.process.stdin.writeln('q');
    await hmr.process.stdin.flush();
    await hmr.prints('got q');

    hmr.write('bin/app.dart', '$echo// edited\n');
    await hmr.next('compileStarted');
    hmr.process.stdin.writeln('during restart');
    await hmr.process.stdin.flush();
    await hmr.prints('got during restart');

    await hmr.process.stdin.close();
    await hmr.prints('eof');
  });
}
