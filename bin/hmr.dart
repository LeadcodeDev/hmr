import 'dart:io';

import 'package:args/args.dart';
import 'package:glob/glob.dart';
import 'package:hmr/hmr.dart';
import 'package:yaml/yaml.dart';

final _argParser = ArgParser()
  ..addOption(
    'format',
    abbr: 'f',
    allowed: ['ansi', 'json'],
    defaultsTo: 'ansi',
    help:
        'Output format: "ansi" (human-readable) or "json" (one JSON object per line).',
  )
  ..addFlag(
    'forward-stdin',
    negatable: false,
    help: 'Send stdin to the app instead of reading hot keys from it.',
  )
  ..addFlag('help',
      abbr: 'h', negatable: false, help: 'Show this help message.');

Future<void> main(List<String> arguments) async {
  final ArgResults args;
  try {
    args = _argParser.parse(arguments);
  } on FormatException catch (e) {
    stderr.writeln('[hmr] ${e.message}');
    stderr.writeln(_argParser.usage);

    exit(1);
  }

  if (args['help'] as bool) {
    stdout.writeln('Usage: hmr [options] [-- app-args...]');
    stdout.writeln(_argParser.usage);

    exit(0);
  }

  final appArgs = args.rest;
  final forwardStdin = args['forward-stdin'] as bool;

  final pubSpecFile = File('pubspec.yaml');
  if (!pubSpecFile.existsSync()) {
    stderr.writeln(
        '[hmr] pubspec.yaml not found, please run inside a Dart project.');
    exit(1);
  }

  final YamlMap pubSpec;
  final Config? config;
  final File entrypoint;
  try {
    pubSpec = _parsePubspec(pubSpecFile);
    config = pubSpec['hmr'] == null ? null : Config.parse(pubSpec['hmr']);
    entrypoint = _resolveEntrypoint(config, pubSpec['name']);
  } on ConfigError catch (e) {
    _fail('config error: $e');
  } on EntrypointResolutionError catch (e) {
    _fail('$e');
  }

  final presenter =
      args['format'] == 'json' ? JsonPresenter() : AnsiPresenter();
  final strategy = VmServiceProcessStrategy(
    entrypoint: entrypoint,
    args: appArgs,
    input: forwardStdin ? stdin : null,
    onOutput: presenter is JsonPresenter ? presenter.writeOutput : printOutput,
  );

  final root = Directory.current.path;

  // `.dart_tool` is always excluded — the user cannot opt back in. Everything
  // else is overridable: when `hmr.excludes` is set in pubspec.yaml the user
  // takes full responsibility for what gets filtered, otherwise we apply a
  // sensible default list (tests, build/doc dirs, IDE config, editor temp
  // artefacts).
  final excludes = config?.excludes ?? defaultExcludes;
  final orchestrator = ReloadOrchestrator(
    strategy: strategy,
    watcher: FileWatcher(root),
    filters: [
      ignoreSegment(const ['.dart_tool']),
      excludeGlobs(anchorGlobs(root, excludes)),
      includeGlobs(
        anchorGlobs(root, config?.includes ?? [Glob('**.dart')]),
      ),
    ],
    debounce: Duration(milliseconds: config?.debounce ?? 0),
  );

  presenter.attach(orchestrator.events);

  final hotKeys = HotKeyController();

  var shuttingDown = false;
  Future<void> cleanup() async {
    if (shuttingDown) return;
    shuttingDown = true;

    await hotKeys.stop();
    await orchestrator.stop();
    await presenter.dispose();

    exit(0);
  }

  ProcessSignal.sigint.watch().listen((_) => cleanup());
  // Dart cannot watch SIGTERM on Windows.
  if (!Platform.isWindows) {
    ProcessSignal.sigterm.watch().listen((_) => cleanup());
  }

  hotKeys.keys.listen((key) {
    switch (key) {
      case HotKey.reload:
        orchestrator.reload(trigger: 'hotkey:r');
      case HotKey.restart:
        orchestrator.restart(trigger: 'hotkey:R');
      case HotKey.quit:
      case HotKey.ctrlC:
        cleanup();
      case HotKey.help:
        stderr.writeln(
          '[hmr] r: reload | R: restart | c: clear | q: quit | h: help',
        );
      case HotKey.clear:
        if (presenter is AnsiPresenter) stdout.write('\x1B[2J\x1B[H');
    }
  });

  if (!forwardStdin) hotKeys.start();

  try {
    await orchestrator.start();
  } catch (e) {
    await hotKeys.stop();
    stderr.writeln('[hmr] could not start: $e');
    exit(1);
  }
}

YamlMap _parsePubspec(File file) {
  try {
    final yaml = loadYaml(file.readAsStringSync());
    if (yaml is YamlMap) return yaml;
  } on YamlException catch (e) {
    throw ConfigError('pubspec.yaml', e.message);
  }
  throw ConfigError('pubspec.yaml', 'expected a map of fields');
}

File _resolveEntrypoint(Config? config, Object? packageName) {
  final configured = config?.entrypoint;
  final entrypoint = EntrypointResolver(
    projectRoot: Directory.current,
    packageName: packageName is String ? packageName : null,
  ).resolve(cliArg: configured);

  // An explicit entrypoint never falls back to another file.
  if (configured != null && !entrypoint.existsSync()) {
    throw ConfigError('entrypoint', 'file not found: ${entrypoint.path}');
  }
  return entrypoint;
}

Never _fail(String message) {
  final (red, reset) =
      stderr.hasTerminal ? ('\x1B[31m', '\x1B[0m') : ('', '');
  stderr.writeln('$red[hmr] $message$reset');
  exit(1);
}
