import 'dart:isolate';

import 'amd_gpu.dart';
import 'hardware.dart';
import 'nvml.dart';

/// What the computer is: the processor, the graphics cards (NVIDIA's through their driver, AMD's through the system's
/// files), the memory and the system. Read on another isolate.
Future<HardwareInfo> readHardwareInfo() => Isolate.run(() {
  final nvidia = NvmlReader.open();
  final amd = AmdGpuReader.open(const DiskFiles(), firstIndex: nvidia?.names.length ?? 0);
  final cards = <GpuSource>[?nvidia, ?amd];
  final reader = SystemReader(const DiskFiles(), gpu: cards.isEmpty ? null : GpuSources(cards));
  try {
    return reader.info();
  } finally {
    reader.gpu?.close();
  }
});
