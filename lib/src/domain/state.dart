import 'dart:async';
import 'dart:isolate';

@Deprecated('Unused. Will be removed in 3.0.0.')
sealed class RunnerState {
  const RunnerState();
}

@Deprecated('Unused. Will be removed in 3.0.0.')
class Idle extends RunnerState {
  const Idle();
}

@Deprecated('Unused. Will be removed in 3.0.0.')
class Compiling extends RunnerState {
  final Completer<void> cancel;
  Compiling(this.cancel);
}

@Deprecated('Unused. Will be removed in 3.0.0.')
class Running extends RunnerState {
  final Isolate isolate;
  final SendPort? appPort;
  const Running(this.isolate, this.appPort);
}

@Deprecated('Unused. Will be removed in 3.0.0.')
class Failed extends RunnerState {
  final String stderr;
  const Failed(this.stderr);
}
