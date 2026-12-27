@Tags(['e2e'])
library;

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
      'bin/app.dart': appEntrypoint.replaceFirst(
        'void main() {',
        "void main() {\n  stderr.writeln('early');",
      ).replaceFirst("import '../", "import 'dart:io';\nimport '../"),
    });
    addTearDown(hmr.dispose);
    await hmr.ready();

    expect(hmr.stderrLines, contains('early'));
  });
}
