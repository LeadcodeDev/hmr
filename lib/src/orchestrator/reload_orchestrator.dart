import 'dart:async';

import '../domain/events.dart';
import '../pipeline/debounce.dart';
import '../pipeline/file_watcher.dart';
import '../pipeline/filters.dart';
import '../strategies/run_strategy.dart';

class ReloadOrchestrator {
  final RunStrategy strategy;
  final FileWatcher watcher;
  final List<FsFilter> filters;
  final Duration debounce;

  // Synchronous so that the strategy's last events are delivered before
  // [stop] completes.
  final _events = StreamController<RunnerEvent>.broadcast(sync: true);
  late final StreamSubscription<RunnerEvent> _strategySub;
  StreamSubscription<FsEvent>? _sub;

  ReloadOrchestrator({
    required this.strategy,
    required this.watcher,
    this.filters = const [],
    this.debounce = Duration.zero,
  }) {
    _strategySub = strategy.events.listen(
      _events.add,
      onError: _events.addError,
    );
  }

  /// Everything the strategy emits, plus one [FileChanged] per accepted file
  /// event.
  Stream<RunnerEvent> get events => _events.stream;

  Future<void> start() async {
    await strategy.start();

    Stream<FsEvent> stream = watcher.stream;
    for (final f in filters) {
      stream = stream.where(f);
    }
    stream = stream.map((e) {
      final change = FileChanged(DateTime.now(), e);
      _events.add(change);
      unawaited(strategy.send(change));
      return e;
    });
    if (debounce > Duration.zero) {
      stream = stream.transform(debounceTrailing(debounce));
    }
    _sub = stream.listen((e) => strategy.reload(trigger: e.path, fileEvent: e));
  }

  /// Triggers an out-of-band reload (e.g. from a hot key) using the same
  /// pipeline as a file save.
  Future<ReloadOutcome> reload({String trigger = 'manual'}) =>
      strategy.reload(trigger: trigger);

  /// Forces a full restart of the child, bypassing hot reload.
  Future<ReloadOutcome> restart({String trigger = 'manual'}) =>
      strategy.restart(trigger: trigger);

  Future<void> stop() async {
    await _sub?.cancel();
    await watcher.dispose();
    await strategy.dispose();
    await _strategySub.cancel();
    await _events.close();
  }
}
