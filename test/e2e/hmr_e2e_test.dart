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
}
