import 'dart:io';

extension ChildProcess on Process {
  /// Exit code of a child expected to stop by itself, killed after [grace].
  Future<int> exitWithin(Duration grace) => this.exitCode.timeout(
        grace,
        onTimeout: () {
          kill(ProcessSignal.sigkill);
          return this.exitCode;
        },
      );
}
