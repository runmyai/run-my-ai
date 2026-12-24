import 'dart:convert';
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';
import 'package:runmyai/engine/engine_download.dart' show thisArch;

import 'signing.dart';

/// Each made once: an archive holds the time it was packed, and another one would be another version.
final _archives = <String, List<int>>{};

/// A tool's official archive: one top folder with its program (and Node's headers).
List<int> _archive(String tool, String version) {
  final program = {'node': 'bin/node', 'uv': 'uv', 'ripgrep': 'rg', 'python': 'bin/python3.14', 'git': 'bin/bash.exe'}[tool]!;
  final a = Archive()..add(ArchiveFile.string('$tool-$version/$program', '$tool $version')..mode = 0x1ed);
  if (tool == 'node') a.add(ArchiveFile.string('$tool-$version/include/node.h', 'x'));
  return GZipEncoder().encodeBytes(TarEncoder().encodeBytes(a));
}

/// Serves a signed list of tools and their archives.
class ToolsServer {
  late HttpServer http;
  final blobs = <String, List<int>>{};
  final asked = <String>[];
  var signed = true;
  late String list;

  Uri get listUrl => Uri.parse('http://127.0.0.1:${http.port}/our/files/resolve/main/tools.json');

  Future<void> start() async {
    http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    http.listen((request) async {
      final name = request.uri.path.split('/').last, response = request.response;
      if (name == 'tools.json') {
        response.write(list);
      } else if (name == 'tools.json.sig') {
        response.write(signed ? testSign(utf8.encode(list)) : base64.encode(List.filled(64, 1)));
      } else if (blobs[name] case final bytes?) {
        asked.add(name);
        response.add(bytes);
      } else {
        response.statusCode = 404;
      }
      await response.close();
    });
  }

  Map<String, Object?> set(Map<String, String> versions, {String needsApp = '0.4.0', String? git}) => {
    'needsApp': needsApp,
    'notes': '',
    'gitAtLeast': ?git,
    'tools': {
      for (final MapEntry(key: tool, value: version) in versions.entries)
        tool: () {
          final bytes = _archives['$tool $version'] ??= _archive(tool, version), sha = '${sha256.convert(bytes)}';
          blobs[sha] = bytes;
          return {
            'version': version,
            'files': {
              for (final os in ['linux', 'windows'])
                '$os-$thisArch': {'name': '$tool-$version.tar.gz', 'sha256': sha, 'size': bytes.length},
            },
          };
        }(),
    },
  };

  void put(List<Map<String, Object?>> sets) => list = jsonEncode({
    'format': 1,
    'store': 'http://127.0.0.1:${http.port}/our/files/resolve/main/',
    'sets': sets,
  });
}

/// The versions the tests start with.
const firstTools = {'node': '24.1.0', 'uv': '0.1.0', 'ripgrep': '16.0.0', 'python': '3.14.1'};
