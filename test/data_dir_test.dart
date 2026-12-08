import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/data/storage.dart';

void main() {
  test("the data folder on Linux is the one the app's system library has always used, so the app and the "
      'command-line program share it', () {
    final home = Directory.systemTemp.createTempSync('runmyai-home-');
    addTearDown(() => home.deleteSync(recursive: true));
    final env = {'HOME': home.path};
    final byId = '${home.path}/.local/share/com.runmyai.runmyai';
    expect(Storage.linuxDataDir(env).path, byId, reason: 'nothing yet: the folder named by the app id');
    Directory('${home.path}/.local/share/runmyai').createSync(recursive: true);
    expect(Storage.linuxDataDir(env).path, '${home.path}/.local/share/runmyai', reason: "an early version's folder");
    Directory(byId).createSync(recursive: true);
    expect(Storage.linuxDataDir(env).path, byId, reason: 'the app id one wins when both are there');
    expect(
      Storage.linuxDataDir({...env, 'XDG_DATA_HOME': '${home.path}/x'}).path,
      '${home.path}/x/com.runmyai.runmyai',
    );
    expect(Storage.linuxDataDir({...env, 'XDG_DATA_HOME': ''}).path, byId, reason: 'an empty XDG_DATA_HOME is unset');
    expect(Storage.customDir({'RUNMYAI_DATA_DIR': '/a/b'})?.path, '/a/b');
    expect(Storage.customDir({'RUNMYAI_DATA_DIR': ''}), isNull);
  });
}
