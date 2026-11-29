import 'dart:ffi';

import 'package:ffi/ffi.dart';

/// Windows' drives through the system's own functions. These answers came from PowerShell before
/// (Get-CimInstance / Get-PhysicalDisk), and starting it alone took seconds: on a first start the welcome screen waited
/// for it, and every free-space check before a download or an update paid it again. Here each answer takes
/// milliseconds. Every function returns null or an empty list where the system cannot say (never throws).
final class Win32Drives {
  Win32Drives._(this._k32);

  /// The system's functions; null when they cannot be loaded (not Windows).
  static Win32Drives? open() {
    try {
      return Win32Drives._(DynamicLibrary.open('kernel32.dll'));
    } on ArgumentError {
      return null;
    }
  }

  final DynamicLibrary _k32;

  static const _driveFixed = 3;                      // GetDriveTypeW: a hard disk or an SSD, not removable or network
  static const _ioctlStorageQueryProperty = 0x002D1400;
  static const _storageDeviceProperty = 0;           // STORAGE_DEVICE_DESCRIPTOR: its BusType at byte 28
  static const _storageDeviceSeekPenaltyProperty = 7; // DEVICE_SEEK_PENALTY_DESCRIPTOR: IncursSeekPenalty at byte 8
  static const _invalidHandle = -1;

  late final _getLogicalDrives = _k32.lookupFunction<Uint32 Function(), int Function()>('GetLogicalDrives');
  late final _getDriveType = _k32.lookupFunction<Uint32 Function(Pointer<Utf16>), int Function(Pointer<Utf16>)>(
    'GetDriveTypeW',
  );
  late final _getVolumeInformation = _k32.lookupFunction<
    Int32 Function(Pointer<Utf16>, Pointer<Utf16>, Uint32, Pointer<Uint32>, Pointer<Uint32>, Pointer<Uint32>, Pointer<Utf16>, Uint32),
    int Function(Pointer<Utf16>, Pointer<Utf16>, int, Pointer<Uint32>, Pointer<Uint32>, Pointer<Uint32>, Pointer<Utf16>, int)
  >('GetVolumeInformationW');
  late final _getDiskFreeSpaceEx = _k32.lookupFunction<
    Int32 Function(Pointer<Utf16>, Pointer<Uint64>, Pointer<Uint64>, Pointer<Uint64>),
    int Function(Pointer<Utf16>, Pointer<Uint64>, Pointer<Uint64>, Pointer<Uint64>)
  >('GetDiskFreeSpaceExW');
  late final _createFile = _k32.lookupFunction<
    IntPtr Function(Pointer<Utf16>, Uint32, Uint32, Pointer<Void>, Uint32, Uint32, IntPtr),
    int Function(Pointer<Utf16>, int, int, Pointer<Void>, int, int, int)
  >('CreateFileW');
  late final _deviceIoControl = _k32.lookupFunction<
    Int32 Function(IntPtr, Uint32, Pointer<Void>, Uint32, Pointer<Void>, Uint32, Pointer<Uint32>, Pointer<Void>),
    int Function(int, int, Pointer<Void>, int, Pointer<Void>, int, Pointer<Uint32>, Pointer<Void>)
  >('DeviceIoControl');
  late final _closeHandle = _k32.lookupFunction<Int32 Function(IntPtr), int Function(int)>('CloseHandle');

  /// The fixed drives ("C:") with their filesystem ("NTFS") and the bytes free for this user.
  List<({String letter, String fileSystem, int free})> fixedDrives() {
    final out = <({String letter, String fileSystem, int free})>[];
    try {
      final mask = _getLogicalDrives();
      for (var i = 0; i < 26; i++) {
        if (mask & (1 << i) == 0) continue;
        final letter = '${String.fromCharCode(0x41 + i)}:';
        final root = '$letter\\'.toNativeUtf16();
        final fs = calloc<Uint16>(64);
        try {
          if (_getDriveType(root) != _driveFixed) continue;
          final fileSystem = _getVolumeInformation(root, nullptr, 0, nullptr, nullptr, nullptr, fs.cast(), 64) != 0
              ? fs.cast<Utf16>().toDartString()
              : '';
          final free = freeBytes('$letter\\');
          if (free != null) out.add((letter: letter, fileSystem: fileSystem, free: free));
        } finally {
          calloc.free(root);
          calloc.free(fs);
        }
      }
    } on ArgumentError {
      // a function missing: what was read so far
    }
    return out;
  }

  /// The bytes free for this user on the drive that holds [folder] (an existing folder, or a drive's root "C:\").
  int? freeBytes(String folder) {
    final path = folder.toNativeUtf16();
    final avail = calloc<Uint64>();
    try {
      return _getDiskFreeSpaceEx(path, avail, nullptr, nullptr) != 0 ? avail.value : null;
    } on ArgumentError {
      return null;
    } finally {
      calloc.free(path);
      calloc.free(avail);
    }
  }

  /// What the disk behind the drive [letter] ("C") says of itself: its bus (the STORAGE_BUS_TYPE number: 7 USB,
  /// 17 NVMe, ...) and whether it incurs a seek penalty (a spinning disk). Either is null when the disk does not say.
  /// The volume is opened without any access right, so no administrator rights are needed.
  ({int? busType, bool? seekPenalty}) diskFacts(String letter) {
    final name = '\\\\.\\$letter:'.toNativeUtf16();
    final query = calloc<Uint32>(3);   // STORAGE_PROPERTY_QUERY: PropertyId, QueryType (0: standard), AdditionalParameters
    final out = calloc<Uint8>(512);
    final returned = calloc<Uint32>();
    var handle = _invalidHandle;
    try {
      // no access asked for, shared for reading and writing, an existing object
      handle = _createFile(name, 0, 3, nullptr, 3, 0, 0);
      if (handle == _invalidHandle) return (busType: null, seekPenalty: null);
      bool ask(int property, int needed) {
        query[0] = property;
        query[1] = 0;
        return _deviceIoControl(handle, _ioctlStorageQueryProperty, query.cast(), 12, out.cast(), 512, returned, nullptr) != 0 &&
            returned.value >= needed;
      }

      final busType = ask(_storageDeviceProperty, 32) ? out.cast<Uint32>()[7] : null;
      final seekPenalty = ask(_storageDeviceSeekPenaltyProperty, 9) ? out[8] != 0 : null;
      return (busType: busType, seekPenalty: seekPenalty);
    } on ArgumentError {
      return (busType: null, seekPenalty: null);
    } finally {
      if (handle != _invalidHandle) _closeHandle(handle);
      calloc.free(name);
      calloc.free(query);
      calloc.free(out);
      calloc.free(returned);
    }
  }
}
