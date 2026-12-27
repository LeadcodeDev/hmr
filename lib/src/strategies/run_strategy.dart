import 'dart:async';

import '../domain/events.dart';

enum ReloadOutcome { ok, fallbackUsed, failed }

abstract interface class RunStrategy {
  Stream<RunnerEvent> get events;
  Future<void> start();
  Future<ReloadOutcome> reload({String trigger, FsEvent? fileEvent});

  /// Forces a full restart of the child, bypassing hot reload. Emits the same
  /// `CompileStarted → CompileSucceeded → ReloadSucceeded(hotRestart)` shape
  /// as a shape-change fallback.
  Future<ReloadOutcome> restart({String trigger, FsEvent? fileEvent});

  /// Hands [message] to the running child. The orchestrator uses it to forward
  /// the [FileChanged] events it produces to the runtime hooks.
  Future<void> send(Object? message);
  Future<void> dispose();
}
