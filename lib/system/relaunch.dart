import 'dart:io';

import 'package:flutter/services.dart';

import '../cli/lock.dart';
import 'app_image.dart';

export 'app_image.dart' show appImageEnvironment;

/// Starts a new copy of the app (with the same environment) and ends this one: for a change that the running app
/// cannot take over, such as the chats folder moving while its files are open, or a new version of the app. Started
/// from an AppImage, the AppImage file itself is started again (it may hold a new version by now), without the paths
/// into this copy's mounted folder, which goes away when this copy ends. Started by the Windows launcher, the launcher is
/// started again (it unpacks a new version first, if it holds one).
Future<Never> relaunchApp() async {
  // Only one copy of the app runs per data folder: this one gives up that claim first, or the new copy would find it
  // still running, hand itself to it and end (linux/runner, windows/runner).
  try {
    await const MethodChannel('runmyai/instance').invokeMethod<void>('release');
  } on Object {
    // No native side for it (macOS): nothing to give up.
  }
  // The data folder's claim too, or the new copy would find it held and wait.
  DataLock.releaseApp();
  final env = Platform.environment;
  final appImage = env['APPIMAGE'], launcher = env[launcherVariable];
  if (launcher != null && Platform.isWindows) {
    await Process.start(launcher, const [], mode: ProcessStartMode.detached);
  } else if (appImage != null) {
    await Process.start(
      appImage,
      const [],
      environment: appImageEnvironment(env),
      includeParentEnvironment: false,
      mode: ProcessStartMode.detached,
    );
  } else {
    await Process.start(Platform.resolvedExecutable, Platform.executableArguments, mode: ProcessStartMode.detached);
  }
  exit(0);
}

/// Set by the Windows launcher to its own path for the app it starts, so the app can replace the launcher with a new
/// version and start it again.
const launcherVariable = 'RUNMYAI_LAUNCHER';
