import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

final class _MemoryStatusEx extends Struct {
  @Uint32()
  external int dwLength;
  @Uint32()
  external int dwMemoryLoad;
  @Uint64()
  external int ullTotalPhys;
  @Uint64()
  external int ullAvailPhys;
  @Uint64()
  external int ullTotalPageFile;
  @Uint64()
  external int ullAvailPageFile;
  @Uint64()
  external int ullTotalVirtual;
  @Uint64()
  external int ullAvailVirtual;
  @Uint64()
  external int ullAvailExtendedVirtual;
}

final class _SystemPowerStatus extends Struct {
  @Uint8()
  external int acLineStatus;
  @Uint8()
  external int batteryFlag;
  @Uint8()
  external int batteryLifePercent;
  @Uint8()
  external int systemStatusFlag;
  @Uint32()
  external int batteryLifeTime;
  @Uint32()
  external int batteryFullLifeTime;
}

/// Native Win32 machine readings when Linux /proc and /sys are absent.
class Win32Metrics {
  Win32Metrics() : _k32 = Platform.isWindows ? DynamicLibrary.open('kernel32.dll') : null;

  final DynamicLibrary? _k32;
  int? _prevBusy;
  int? _prevTotal;

  /// Physical memory: all of it and what is available (the page files: [pageFiles]).
  ({double totalGiB, double availGiB})? memory() {
    final k32 = _k32;
    if (k32 == null) return null;
    final fn = k32.lookupFunction<Int32 Function(Pointer<_MemoryStatusEx>), int Function(Pointer<_MemoryStatusEx>)>(
      'GlobalMemoryStatusEx',
    );
    final st = calloc<_MemoryStatusEx>();
    try {
      st.ref.dwLength = sizeOf<_MemoryStatusEx>();
      if (fn(st) == 0) return null;
      const gib = 1073741824.0;
      return (totalGiB: st.ref.ullTotalPhys / gib, availGiB: st.ref.ullAvailPhys / gib);
    } finally {
      calloc.free(st);
    }
  }

  double? cpuLoad() {
    final k32 = _k32;
    if (k32 == null) return null;
    final fn = k32.lookupFunction<
      Int32 Function(Pointer<Uint64>, Pointer<Uint64>, Pointer<Uint64>),
      int Function(Pointer<Uint64>, Pointer<Uint64>, Pointer<Uint64>)
    >('GetSystemTimes');
    final idle = calloc<Uint64>();
    final kernel = calloc<Uint64>();
    final user = calloc<Uint64>();
    try {
      if (fn(idle, kernel, user) == 0) return null;
      final total = kernel.value + user.value;
      final busy = total - idle.value;
      final pTotal = _prevTotal;
      final pBusy = _prevBusy;
      _prevTotal = total;
      _prevBusy = busy;
      if (pTotal == null || pBusy == null || total <= pTotal) return null;
      return (100.0 * (busy - pBusy) / (total - pTotal)).clamp(0.0, 100.0);
    } finally {
      calloc.free(idle);
      calloc.free(kernel);
      calloc.free(user);
    }
  }

  bool onBattery() {
    final k32 = _k32;
    if (k32 == null) return false;
    final fn = k32.lookupFunction<
      Int32 Function(Pointer<_SystemPowerStatus>),
      int Function(Pointer<_SystemPowerStatus>)
    >('GetSystemPowerStatus');
    final st = calloc<_SystemPowerStatus>();
    try {
      if (fn(st) == 0) return false;
      return st.ref.batteryFlag != 128 && st.ref.acLineStatus == 0;
    } finally {
      calloc.free(st);
    }
  }

  String cpuName() {
    if (!Platform.isWindows) return '';
    try {
      final adv = DynamicLibrary.open('advapi32.dll');
      final regGetValue = adv.lookupFunction<
        Int32 Function(IntPtr, Pointer<Utf16>, Pointer<Utf16>, Uint32, Pointer<Uint32>, Pointer<Void>, Pointer<Uint32>),
        int Function(int, Pointer<Utf16>, Pointer<Utf16>, int, Pointer<Uint32>, Pointer<Void>, Pointer<Uint32>)
      >('RegGetValueW');
      final subKey = r'HARDWARE\DESCRIPTION\System\CentralProcessor\0'.toNativeUtf16();
      final valName = 'ProcessorNameString'.toNativeUtf16();
      final buf = calloc<Uint16>(128);
      final size = calloc<Uint32>()..value = 256;
      try {
        // HKEY_LOCAL_MACHINE = 0x80000002, RRF_RT_REG_SZ = 0x00000002
        if (regGetValue(0x80000002, subKey, valName, 2, nullptr, buf.cast(), size) == 0) {
          return buf.cast<Utf16>().toDartString().trim();
        }
      } finally {
        calloc.free(subKey);
        calloc.free(valName);
        calloc.free(buf);
        calloc.free(size);
      }
    } on Object {
      // Fall back to environment below.
    }
    return Platform.environment['PROCESSOR_IDENTIFIER'] ?? '';
  }

  /// The page files: bytes in use and their size, from the system's own count of their pages. (The commit charge above
  /// the physical memory, the reading before, counted memory a program reserved and never used as swap: the engine's
  /// pools made the bar show swap that was not there.) Null when it cannot be read.
  ({double usedGiB, double totalGiB})? pageFiles() {
    if (!Platform.isWindows) return null;
    final buf = calloc<Uint8>(4096);
    final returned = calloc<Uint32>();
    try {
      final ntdll = DynamicLibrary.open('ntdll.dll');
      final query = ntdll.lookupFunction<
        Int32 Function(Int32, Pointer<Void>, Uint32, Pointer<Uint32>),
        int Function(int, Pointer<Void>, int, Pointer<Uint32>)
      >('NtQuerySystemInformation');
      // SystemPageFileInformation: one entry per page file - next entry's offset, its size and pages in use, ...
      if (query(18, buf.cast(), 4096, returned) != 0) return null;
      var total = 0, used = 0, off = 0;
      for (var i = 0; i < 26 && off + 16 <= returned.value; i++) {
        final entry = (buf + off).cast<Uint32>();
        total += entry[1];
        used += entry[2];
        if (entry[0] == 0) break;
        off += entry[0];
      }
      const pageGiB = 4096 / 1073741824.0;
      return (usedGiB: used * pageGiB, totalGiB: total * pageGiB);
    } on ArgumentError {
      return null;
    } finally {
      calloc.free(buf);
      calloc.free(returned);
    }
  }

  /// The engine's processes (llama-server.exe): their CPU time (100 ns units, summed over the processors) and the
  /// memory they hold in RAM, in bytes. Null when the processes cannot be listed.
  ({int cpu, int ram})? engineUsage() {
    final k32 = _k32;
    if (k32 == null) return null;
    // PROCESSENTRY32W: 568 bytes; the process id at byte 8, the program's name (260 UTF-16 units) at byte 44
    final entry = calloc<Uint8>(568);
    final times = calloc<Uint64>(4);
    final mem = calloc<Uint64>(10);   // PROCESS_MEMORY_COUNTERS: 72 bytes, its WorkingSetSize at byte 16
    var snap = -1;
    try {
      final snapshot = k32.lookupFunction<IntPtr Function(Uint32, Uint32), int Function(int, int)>('CreateToolhelp32Snapshot');
      final first = k32.lookupFunction<Int32 Function(IntPtr, Pointer<Uint8>), int Function(int, Pointer<Uint8>)>('Process32FirstW');
      final next = k32.lookupFunction<Int32 Function(IntPtr, Pointer<Uint8>), int Function(int, Pointer<Uint8>)>('Process32NextW');
      final openProcess = k32.lookupFunction<IntPtr Function(Uint32, Int32, Uint32), int Function(int, int, int)>('OpenProcess');
      final processTimes = k32.lookupFunction<
        Int32 Function(IntPtr, Pointer<Uint64>, Pointer<Uint64>, Pointer<Uint64>, Pointer<Uint64>),
        int Function(int, Pointer<Uint64>, Pointer<Uint64>, Pointer<Uint64>, Pointer<Uint64>)
      >('GetProcessTimes');
      final memoryInfo = k32.lookupFunction<Int32 Function(IntPtr, Pointer<Uint64>, Uint32), int Function(int, Pointer<Uint64>, int)>(
        'K32GetProcessMemoryInfo',
      );
      final closeHandle = k32.lookupFunction<Int32 Function(IntPtr), int Function(int)>('CloseHandle');
      snap = snapshot(2, 0);   // TH32CS_SNAPPROCESS
      if (snap == -1) return null;
      entry.cast<Uint32>()[0] = 568;
      var cpu = 0, ram = 0;
      for (var ok = first(snap, entry); ok != 0; ok = next(snap, entry)) {
        if ((entry + 44).cast<Utf16>().toDartString().toLowerCase() != 'llama-server.exe') continue;
        final process = openProcess(0x1000, 0, entry.cast<Uint32>()[2]);   // PROCESS_QUERY_LIMITED_INFORMATION
        if (process == 0) continue;
        try {
          if (processTimes(process, times, times + 1, times + 2, times + 3) != 0) cpu += times[2] + times[3];
          if (memoryInfo(process, mem, 72) != 0) ram += mem[2];
        } finally {
          closeHandle(process);
        }
      }
      return (cpu: cpu, ram: ram);
    } on ArgumentError {
      return null;
    } finally {
      if (snap != -1) {
        try {
          k32.lookupFunction<Int32 Function(IntPtr), int Function(int)>('CloseHandle')(snap);
        } on ArgumentError {
          // nothing to close with
        }
      }
      calloc.free(entry);
      calloc.free(times);
      calloc.free(mem);
    }
  }

  /// The system's CPU times now (100 ns units, summed over the processors): busy and all.
  ({int busy, int total})? systemTimes() {
    final k32 = _k32;
    if (k32 == null) return null;
    final t = calloc<Uint64>(3);
    try {
      final fn = k32.lookupFunction<
        Int32 Function(Pointer<Uint64>, Pointer<Uint64>, Pointer<Uint64>),
        int Function(Pointer<Uint64>, Pointer<Uint64>, Pointer<Uint64>)
      >('GetSystemTimes');
      if (fn(t, t + 1, t + 2) == 0) return null;
      final total = t[1] + t[2];   // the kernel time includes the idle time
      return (busy: total - t[0], total: total);
    } on ArgumentError {
      return null;
    } finally {
      calloc.free(t);
    }
  }

  /// The physical disks' counters summed (\\.\PhysicalDrive0..15, each opened without any access right): bytes and
  /// reads so far, the time spent on transfers and idle, and when they were read (100 ns units). Null when no disk answers.
  ({int bytesRead, int reads, int ioTime, int idleTime, int queryTime, int disks})? diskTotals() {
    final k32 = _k32;
    if (k32 == null) return null;
    final perf = calloc<Uint8>(88);   // DISK_PERFORMANCE: 88 bytes
    final returned = calloc<Uint32>();
    try {
      final createFile = k32.lookupFunction<
        IntPtr Function(Pointer<Utf16>, Uint32, Uint32, Pointer<Void>, Uint32, Uint32, IntPtr),
        int Function(Pointer<Utf16>, int, int, Pointer<Void>, int, int, int)
      >('CreateFileW');
      final ioctl = k32.lookupFunction<
        Int32 Function(IntPtr, Uint32, Pointer<Void>, Uint32, Pointer<Void>, Uint32, Pointer<Uint32>, Pointer<Void>),
        int Function(int, int, Pointer<Void>, int, Pointer<Void>, int, Pointer<Uint32>, Pointer<Void>)
      >('DeviceIoControl');
      final closeHandle = k32.lookupFunction<Int32 Function(IntPtr), int Function(int)>('CloseHandle');
      var bytes = 0, reads = 0, io = 0, idle = 0, query = 0, disks = 0;
      for (var n = 0; n < 16; n++) {
        final name = '\\\\.\\PhysicalDrive$n'.toNativeUtf16();
        final h = createFile(name, 0, 3, nullptr, 3, 0, 0);
        calloc.free(name);
        if (h == -1) continue;
        try {
          // IOCTL_DISK_PERFORMANCE: bytes read and written, read / write / idle time, read and write counts, ...
          if (ioctl(h, 0x00070020, nullptr, 0, perf.cast(), 88, returned, nullptr) == 0) continue;
          final q = perf.cast<Uint64>(), d = perf.cast<Uint32>();
          bytes += q[0];
          io += q[2] + q[3];
          idle += q[4];
          reads += d[10];
          query = q[7] > query ? q[7] : query;
          disks++;
        } finally {
          closeHandle(h);
        }
      }
      return disks == 0 ? null : (bytesRead: bytes, reads: reads, ioTime: io, idleTime: idle, queryTime: query, disks: disks);
    } on ArgumentError {
      return null;
    } finally {
      calloc.free(perf);
      calloc.free(returned);
    }
  }
}
