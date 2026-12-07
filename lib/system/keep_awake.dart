import 'dart:ffi';
import 'dart:io';

/// Keeps the PC from going to sleep until the returned function is called. Linux: a `systemd-inhibit` child that holds
/// a sleep lock while its `cat` reads the app's pipe: closing the pipe ends both, and so does the app ending (crashed or
/// not), so nothing is left behind.
/// Windows: SetThreadExecutionState on the app's main thread. Elsewhere, or when it is not possible: nothing.
Future<Future<void> Function()> keepPcAwake() async {
  if (Platform.isLinux) {
    try {
      final child = await Process.start('systemd-inhibit', [
        '--what=sleep:idle',
        '--who=Run My AI',
        '--why=Hosting a model',
        '--mode=block',
        'cat',
      ]);
      return () async {
        try {
          await child.stdin.close();
        } on Object {
          // It ended by itself already (the system would not hold the lock): nothing to let go.
        }
        await child.exitCode.timeout(const Duration(seconds: 2), onTimeout: () => child.kill() ? -1 : -1);
      };
    } on ProcessException {
      return () async {};
    }
  }
  if (Platform.isWindows) {
    try {
      final set = DynamicLibrary.open('kernel32.dll')
          .lookupFunction<Uint32 Function(Uint32), int Function(int)>('SetThreadExecutionState');
      const continuous = 0x80000000, systemRequired = 0x00000001;
      set(continuous | systemRequired);
      return () async => set(continuous);
    } on ArgumentError {
      return () async {};
    }
  }
  return () async {};
}
