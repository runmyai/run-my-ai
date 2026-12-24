import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

/// The programs running on a Windows PC now: each one's process id with the id of the process that started it. Empty
/// when Windows can't say. (The starter may have ended, and its id may be another program's by now.)
Map<int, int> win32Processes() {
  if (!Platform.isWindows) return const {};
  final k32 = DynamicLibrary.open('kernel32.dll');
  final snapshot = k32.lookupFunction<IntPtr Function(Uint32, Uint32), int Function(int, int)>('CreateToolhelp32Snapshot');
  final first = k32.lookupFunction<Int32 Function(IntPtr, Pointer<Uint8>), int Function(int, Pointer<Uint8>)>('Process32FirstW');
  final next = k32.lookupFunction<Int32 Function(IntPtr, Pointer<Uint8>), int Function(int, Pointer<Uint8>)>('Process32NextW');
  final close = k32.lookupFunction<Int32 Function(IntPtr), int Function(int)>('CloseHandle');
  final list = snapshot(2, 0); // TH32CS_SNAPPROCESS
  if (list == -1) return const {};
  // PROCESSENTRY32W on 64-bit Windows: its size at 0, the process id at 8, the starter's at 32.
  const size = 568;
  final entry = calloc<Uint8>(size);
  try {
    entry.cast<Uint32>().value = size;
    final out = <int, int>{};
    for (var more = first(list, entry); more != 0; more = next(list, entry)) {
      out[(entry + 8).cast<Uint32>().value] = (entry + 32).cast<Uint32>().value;
    }
    return out;
  } finally {
    calloc.free(entry);
    close(list);
  }
}

/// Whether [other] is [self] or was started by it, directly or through others, in [processes] ([win32Processes]).
bool startedBy(int other, int self, Map<int, int> processes) {
  for (int? at = other, steps = 0; at != null && at != 0 && steps! < 64; steps = steps + 1) {
    if (at == self) return true;
    at = processes[at];
  }
  return false;
}
