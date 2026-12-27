import 'package:glob/glob.dart';
import 'package:path/path.dart' as p;

import '../domain/events.dart';

typedef FsFilter = bool Function(FsEvent event);

FsFilter ignoreSegment(List<String> forbidden) {
  return (event) {
    final segments = p.split(event.path);
    return !segments.any(forbidden.contains);
  };
}

FsFilter includeGlobs(List<Glob> globs) {
  return (event) => globs.any((g) => g.matches(event.path));
}

FsFilter excludeGlobs(List<Glob> globs) {
  return (event) => !globs.any((g) => g.matches(event.path));
}

/// Anchors [globs] at [root], leaving absolute patterns untouched.
///
/// `Glob.matches` makes the path absolute before matching, so a relative
/// pattern such as `**/*.dart` never matches. [root] is quoted because it may
/// contain glob syntax, and uses `/` because `\` is an escape in a glob, even
/// on Windows.
List<Glob> anchorGlobs(
  String root,
  Iterable<Glob> globs, {
  p.Context? context,
}) {
  final ctx = context ?? p.context;
  final prefix = Glob.quote(p.posix.joinAll(ctx
      .split(root)
      .map((segment) => segment.replaceAll(ctx.separator, '/'))));
  return [
    for (final glob in globs)
      Glob(
        ctx.isAbsolute(glob.pattern)
            ? glob.pattern
            : p.posix.join(prefix, glob.pattern),
        context: ctx,
      ),
  ];
}

/// Default exclusion globs applied when the user does not set `hmr.excludes`
/// in `pubspec.yaml`. Covers tests, common build/doc directories, IDE config,
/// and editor temp/backup artefacts that would otherwise trigger spurious
/// reloads. `.dart_tool` is excluded separately and unconditionally — it
/// stays excluded even when the user provides a custom `excludes` list.
List<Glob> get defaultExcludes => [
      Glob('test/**'),
      Glob('build/**'),
      Glob('doc/**'),
      Glob('docs/**'),
      Glob('.git/**'),
      Glob('.idea/**'),
      Glob('.vscode/**'),
      Glob('**/.#*'),
      Glob('**/*~'),
      Glob('**/*.swp'),
      Glob('**/*.swo'),
      Glob('**/___jb_*___*'),
      Glob('**/*.tmp'),
      Glob('**/*.bak'),
      Glob('**/.DS_Store'),
    ];
