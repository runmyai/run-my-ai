import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'run_tool.dart';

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

/// Native desktop clipboard reader: copied images and copied files. (Files dropped on the window come through the
/// desktop_drop package.)
class DesktopClipboardAndDrop {
  /// Whether pasted [text] may stand for copied files (every line a file URI or an absolute path, as file managers put
  /// on the clipboard next to the files): only then, or with no text at all, is the clipboard asked for images and
  /// files, which on Linux starts a program.
  static bool namesFiles(String text) {
    final lines = [for (final l in const LineSplitter().convert(text)) if (l.trim().isNotEmpty) l.trim()];
    return lines.isNotEmpty &&
        lines.every((l) => l.startsWith('file://') || l.startsWith('/') || RegExp(r'^[A-Za-z]:\\').hasMatch(l));
  }

  /// The local files in a `text/uri-list` (one URI per line, `#` lines are comments).
  static List<String> parseUriList(String text) => [
    for (final line in const LineSplitter().convert(text))
      if (line.startsWith('#') ? null : Uri.tryParse(line.trim()) case final uri? when uri.isScheme('file')) uri.toFilePath(),
  ];

  /// Checks whether the OS clipboard holds an image (screenshot/copied bitmap/PNG) or copied files; null when it holds
  /// neither. A [FormatException] when a clipboard program did not finish in time.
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
      // The PNG on the pasteboard, written to the file named by the script's argument.
      final r = await runTool('osascript', [
        '-e', 'on run argv',
        '-e', 'try',
        '-e', 'set imgData to the clipboard as «class PNGf»',
        '-e', 'set f to open for access POSIX file (item 1 of argv) with write permission',
        '-e', 'write imgData to f',
        '-e', 'close access f',
        '-e', 'end try',
        '-e', 'end run',
        pngPath,
      ]);
      if (r != null && r.exitCode == 0 && await File(pngPath).exists()) {
        final bytes = await File(pngPath).readAsBytes();
        if (bytes.isNotEmpty) return ClipboardAttachmentPayload(imageBytes: bytes);
      }
      return null;
    } finally {
      try {
        await tmpDir.delete(recursive: true);
      } catch (_) {}
    }
  }

  // ---- Linux Clipboard (Wayland wl-paste / X11 xclip) ---------------------------------------------------------

  /// Copied files (`text/uri-list`) first, then a copied image. Each program runs with a time limit.
  static Future<ClipboardAttachmentPayload?> _readLinuxClipboard() async {
    final tools = [
      if (Platform.environment['WAYLAND_DISPLAY'] != null)
        (['wl-paste', '--list-types'], (String type) => ['wl-paste', '--no-newline', '--type', type]),
      (['xclip', '-selection', 'clipboard', '-t', 'TARGETS', '-o'], (String type) => ['xclip', '-selection', 'clipboard', '-t', type, '-o']),
    ];
    for (final (list, read) in tools) {
      final types = await runTool(list.first, list.sublist(1));
      if (types == null) continue; // not installed: the next one
      final listed = toolText(types)?.split('\n').map((t) => t.trim()).toSet() ?? const <String>{};
      Future<ToolResult?> get(String type) {
        final cmd = read(type);
        return runTool(cmd.first, cmd.sublist(1));
      }

      if (listed.contains('text/uri-list')) {
        final paths = parseUriList(toolText(await get('text/uri-list')) ?? '');
        if (paths.isNotEmpty) return ClipboardAttachmentPayload(filePaths: paths);
      }
      for (final type in const ['image/png', 'image/jpeg']) {
        if (!listed.contains(type)) continue;
        final image = await get(type);
        if (image != null && image.exitCode == 0 && image.stdout.isNotEmpty) {
          return ClipboardAttachmentPayload(imageBytes: image.stdout, imageName: type == 'image/png' ? 'pasted-image.png' : 'pasted-image.jpg');
        }
      }
      return null;
    }
    return null;
  }
}
