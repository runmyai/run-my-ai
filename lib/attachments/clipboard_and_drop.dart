import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:flutter/services.dart';

/// Data found on the system clipboard when the user presses Ctrl+V / Cmd+V in the message box.
class ClipboardAttachmentPayload {
  const ClipboardAttachmentPayload({
    this.imageBytes,
    this.imageName = 'pasted-image.png',
    this.filePaths = const [],
  });

  final Uint8List? imageBytes;
  final String imageName;
  final List<String> filePaths;

  bool get hasAttachment => (imageBytes != null && imageBytes!.isNotEmpty) || filePaths.isNotEmpty;
}

/// Native desktop clipboard reader (images + copied files) and window file-drop bridge.
class DesktopClipboardAndDrop {
  static const _dropChannel = MethodChannel('runmyai/file_drop');

  /// Subscribes to native OS file drops onto the application window.
  static void setFileDropHandler(void Function(List<String> paths)? onDrop) {
    if (onDrop == null) {
      _dropChannel.setMethodCallHandler(null);
      return;
    }
    _dropChannel.setMethodCallHandler((call) async {
      if (call.method == 'onFilesDropped' && call.arguments is List) {
        final paths = [
          for (final item in call.arguments as List)
            if (item is String && item.isNotEmpty) item,
        ];
        if (paths.isNotEmpty) onDrop(paths);
      }
    });
  }

  /// Checks whether the OS clipboard holds an image (screenshot/copied bitmap/PNG) or copied files.
  /// Returns null when the clipboard only holds plain text (so normal text paste runs untouched).
  static Future<ClipboardAttachmentPayload?> readClipboardMedia() async {
    if (Platform.isWindows) {
      return _readWindowsClipboard();
    }
    if (Platform.isMacOS) {
      return _readMacOsClipboard();
    }
    if (Platform.isLinux) {
      return _readLinuxClipboard();
    }
    return null;
  }

  // ---- Windows FFI Clipboard (PNG, CF_DIB, CF_DIBV5, CF_HDROP) ------------------------------------------------

  static const _cfDib = 8;
  static const _cfHdrop = 15;
  static const _cfDibV5 = 17;

  static ClipboardAttachmentPayload? _readWindowsClipboard() {
    try {
      final user32 = DynamicLibrary.open('user32.dll');
      final kernel32 = DynamicLibrary.open('kernel32.dll');
      final shell32 = DynamicLibrary.open('shell32.dll');

      final openClipboard = user32.lookupFunction<Int32 Function(IntPtr), int Function(int)>('OpenClipboard');
      final closeClipboard = user32.lookupFunction<Int32 Function(), int Function()>('CloseClipboard');
      final isFormatAvail =
          user32.lookupFunction<Int32 Function(Uint32), int Function(int)>('IsClipboardFormatAvailable');
      final getClipboardData =
          user32.lookupFunction<IntPtr Function(Uint32), int Function(int)>('GetClipboardData');
      final registerFormat = user32.lookupFunction<Uint32 Function(Pointer<Utf16>), int Function(Pointer<Utf16>)>(
        'RegisterClipboardFormatW',
      );
      final globalLock = kernel32.lookupFunction<Pointer<Uint8> Function(IntPtr), Pointer<Uint8> Function(int)>(
        'GlobalLock',
      );
      final globalUnlock = kernel32.lookupFunction<Int32 Function(IntPtr), int Function(int)>('GlobalUnlock');
      final globalSize = kernel32.lookupFunction<IntPtr Function(IntPtr), int Function(int)>('GlobalSize');
      final dragQueryFile = shell32.lookupFunction<
        Uint32 Function(IntPtr, Uint32, Pointer<Utf16>, Uint32),
        int Function(int, int, Pointer<Utf16>, int)
      >('DragQueryFileW');

      final pngFmtName = 'PNG'.toNativeUtf16();
      final pngFmt = registerFormat(pngFmtName);
      calloc.free(pngFmtName);

      if (openClipboard(0) == 0) return null;
      try {
        // 1. Copied files from Windows Explorer (CF_HDROP)
        if (isFormatAvail(_cfHdrop) != 0) {
          final hDrop = getClipboardData(_cfHdrop);
          if (hDrop != 0) {
            final count = dragQueryFile(hDrop, 0xFFFFFFFF, nullptr, 0);
            final paths = <String>[];
            for (var i = 0; i < count; i++) {
              final len = dragQueryFile(hDrop, i, nullptr, 0);
              if (len <= 0) continue;
              final buf = calloc<Uint16>(len + 1);
              try {
                dragQueryFile(hDrop, i, buf.cast<Utf16>(), len + 1);
                final p = buf.cast<Utf16>().toDartString(length: len);
                if (File(p).existsSync()) paths.add(p);
              } finally {
                calloc.free(buf);
              }
            }
            if (paths.isNotEmpty) return ClipboardAttachmentPayload(filePaths: paths);
          }
        }

        // 2. Native PNG format (browsers, design apps, modern Snipping Tool)
        if (pngFmt != 0 && isFormatAvail(pngFmt) != 0) {
          final h = getClipboardData(pngFmt);
          final data = _copyHGlobal(h, globalLock, globalUnlock, globalSize);
          if (data != null && data.length > 8) {
            return ClipboardAttachmentPayload(imageBytes: data, imageName: 'pasted-image.png');
          }
        }

        // 3. DIB / DIBV5 bitmap (Snipping Tool, PrintScreen, Paint) -> wrap in 14-byte BITMAPFILEHEADER
        for (final fmt in [_cfDibV5, _cfDib]) {
          if (isFormatAvail(fmt) != 0) {
            final h = getClipboardData(fmt);
            final dib = _copyHGlobal(h, globalLock, globalUnlock, globalSize);
            if (dib != null && dib.length >= 40) {
              final bmp = wrapDibAsBmp(dib);
              if (bmp != null) {
                return ClipboardAttachmentPayload(imageBytes: bmp, imageName: 'pasted-screenshot.png');
              }
            }
          }
        }
        return null;
      } finally {
        closeClipboard();
      }
    } catch (_) {
      return null;
    }
  }

  static Uint8List? _copyHGlobal(
    int handle,
    Pointer<Uint8> Function(int) lock,
    int Function(int) unlock,
    int Function(int) sizeOf,
  ) {
    if (handle == 0) return null;
    final sz = sizeOf(handle);
    if (sz <= 0 || sz > 64 * 1024 * 1024) return null;
    final ptr = lock(handle);
    if (ptr == nullptr) return null;
    try {
      return Uint8List.fromList(ptr.asTypedList(sz));
    } finally {
      unlock(handle);
    }
  }

  /// Wraps a raw Win32 `CF_DIB` / `CF_DIBV5` buffer in a 14-byte BMP file header so Skia (`dart:ui`) decodes it.
  static Uint8List? wrapDibAsBmp(Uint8List dib) {
    if (dib.length < 40) return null;
    final view = ByteData.sublistView(dib);
    final headerSize = view.getUint32(0, Endian.little);
    if (headerSize < 40 || headerSize > dib.length) return null;
    final bitCount = view.getUint16(14, Endian.little);
    final compression = view.getUint32(16, Endian.little);
    final clrUsed = view.getUint32(32, Endian.little);

    var paletteBytes = 0;
    if (clrUsed > 0) {
      paletteBytes = clrUsed * 4;
    } else if (bitCount <= 8) {
      paletteBytes = (1 << bitCount) * 4;
    } else if (headerSize == 40 && compression == 3) {
      // BI_BITFIELDS appends 3 DWORD color masks right after BITMAPINFOHEADER.
      paletteBytes = 12;
    }

    final pixelOffset = 14 + headerSize + paletteBytes;
    final totalSize = 14 + dib.length;
    final bmp = Uint8List(totalSize);
    final hdr = ByteData.sublistView(bmp, 0, 14);
    bmp[0] = 0x42; // 'B'
    bmp[1] = 0x4D; // 'M'
    hdr.setUint32(2, totalSize, Endian.little);
    hdr.setUint32(10, pixelOffset, Endian.little);
    bmp.setRange(14, totalSize, dib);
    return bmp;
  }

  // ---- macOS Clipboard -----------------------------------------------------------------------------------------

  static Future<ClipboardAttachmentPayload?> _readMacOsClipboard() async {
    final tmpDir = await Directory.systemTemp.createTemp('runmyai-clip-');
    final pngPath = '${tmpDir.path}/clip.png';
    try {
      // Check for PNG / TIFF image on pasteboard via AppleScript.
      final r = await Process.run('osascript', [
        '-e',
        'try',
        '-e',
        'set imgData to the clipboard as «class PNGf»',
        '-e',
        'set f to open for access POSIX file "$pngPath" with write permission',
        '-e',
        'write imgData to f',
        '-e',
        'close access f',
        '-e',
        'return "ok"',
        '-e',
        'end try',
      ]);
      if (r.exitCode == 0 && File(pngPath).existsSync()) {
        final bytes = await File(pngPath).readAsBytes();
        if (bytes.isNotEmpty) return ClipboardAttachmentPayload(imageBytes: bytes);
      }
      return null;
    } catch (_) {
      return null;
    } finally {
      try {
        await tmpDir.delete(recursive: true);
      } catch (_) {}
    }
  }

  // ---- Linux Clipboard (Wayland wl-paste / X11 xclip) ---------------------------------------------------------

  static Future<ClipboardAttachmentPayload?> _readLinuxClipboard() async {
    final commands = [
      (['wl-paste', '--list-types'], ['wl-paste', '--type', 'image/png']),
      (['xclip', '-selection', 'clipboard', '-t', 'TARGETS', '-o'], ['xclip', '-selection', 'clipboard', '-t', 'image/png', '-o']),
    ];
    for (final (listCmd, readCmd) in commands) {
      try {
        final types = await Process.run(listCmd.first, listCmd.sublist(1));
        if (types.exitCode != 0) continue;
        final listed = '${types.stdout}';
        if (listed.contains('image/png')) {
          final img = await Process.run(readCmd.first, readCmd.sublist(1), stdoutEncoding: null);
          if (img.exitCode == 0 && img.stdout is List<int>) {
            final bytes = Uint8List.fromList(img.stdout as List<int>);
            if (bytes.isNotEmpty) return ClipboardAttachmentPayload(imageBytes: bytes);
          }
        }
        return null;
      } on ProcessException {
        continue;
      }
    }
    return null;
  }
}
