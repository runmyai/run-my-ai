import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

/// Windows' IPv4 routing table, written the way Linux prints /proc/net/route, so both are read by the same code; null
/// on other systems, and when Windows does not give it.
Future<String?> windowsRoutes() async {
  if (!Platform.isWindows) return null;
  final names = {
    for (final i in await NetworkInterface.list(includeLoopback: true, type: InternetAddressType.IPv4)) i.index: i.name,
  };
  final read = DynamicLibrary.open('iphlpapi.dll')
      .lookupFunction<Uint32 Function(Pointer<Uint32>, Pointer<Uint32>, Int32), int Function(Pointer<Uint32>, Pointer<Uint32>, int)>(
        'GetIpForwardTable',
      );
  final size = calloc<Uint32>();
  try {
    read(nullptr, size, 0); // (only says how much room it needs)
    // (some room more: a route can come in between)
    size.value += 4096;
    final table = calloc<Uint32>(size.value ~/ 4 + 1);
    try {
      if (read(table, size, 0) != 0) return null;
      String hex(int n) => n.toRadixString(16).padLeft(8, '0');
      final lines = ['Iface\tDestination\tGateway\tFlags\tRefCnt\tUse\tMetric\tMask'];
      for (var row = 0; row < table[0]; row++) {
        // MIB_IPFORWARDROW, 14 numbers: destination, mask, policy, next hop, interface, type, protocol, age, AS, metric ...
        int at(int field) => table[1 + row * 14 + field];
        final flags = switch (at(5)) { 3 => 1, 4 => 3, _ => 0 }; // 3: on this network, 4: through a router
        lines.add('${names[at(4)] ?? at(4)}\t${hex(at(0))}\t${hex(at(3))}\t$flags\t0\t0\t${at(9)}\t${hex(at(1))}');
      }
      return lines.join('\n');
    } finally {
      calloc.free(table);
    }
  } finally {
    calloc.free(size);
  }
}
