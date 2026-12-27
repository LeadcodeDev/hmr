@Tags(['e2e'])
library;

import 'package:test/test.dart';

import 'support/hmr_session.dart';

void main() {
  test('falls back to bin/main.dart', () async {
    final hmr = await HmrSession.start(files: {
      'pubspec.yaml': 'name: other\n',
      'bin/main.dart': appEntrypoint,
    });
    addTearDown(hmr.dispose);

    expect((await hmr.next('started'))['entrypoint'], endsWith('main.dart'));
  });

  final invalid = {
    'a scalar hmr block': ('name: app\nhmr: true\n', 'expected a map'),
    'an unclosed glob': (
      'name: app\nhmr:\n  includes: ["lib/{a,b"]\n',
      'invalid glob "lib/{a,b"',
    ),
    'an empty pubspec': ('', 'expected a map of fields'),
    'a malformed pubspec': ('name: [app\n', 'pubspec.yaml'),
    'a missing entrypoint': (
      'name: app\nhmr:\n  entrypoint: bin/nope.dart\n',
      'file not found',
    ),
  };
  invalid.forEach((label, scenario) {
    final (pubspec, message) = scenario;
    test('$label is reported as a config error', () async {
      final hmr = await HmrSession.start(files: {'pubspec.yaml': pubspec});
      addTearDown(hmr.dispose);

      expect(await hmr.process.exitCode, 1);
      await hmr.until('config error', () => hmr.stderrLines.isNotEmpty);
      expect(hmr.stderrLines.first, startsWith('[hmr] config error'));
      expect(hmr.stderrLines.join(), contains(message));
    });
  });
}
