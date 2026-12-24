import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:window_manager/window_manager.dart';

import 'event_note.dart';

/// The test-copy event log: the window's state, where the keys are, keys and clicks, as lines on stderr (see
/// [eventNote]). Only with RUNMYAI_EVENT_LOG=1.
void startEventLog() {
  if (!eventLogOn) return;
  WidgetsBinding.instance.addObserver(_Lifecycle());
  windowManager.addListener(_Window());
  String where() {
    final f = FocusManager.instance.primaryFocus;
    final widget = f?.context?.widget.runtimeType;
    return '${f?.toStringShort() ?? 'nothing'} in $widget (window ${WidgetsBinding.instance.lifecycleState?.name})';
  }

  FocusManager.instance.addListener(() => eventNote('keys now: ${where()}'));
  HardwareKeyboard.instance.addHandler((e) {
    if (e is KeyDownEvent) eventNote('key down ${e.logicalKey.keyLabel} (keys: ${where()})');
    return false;
  });
  GestureBinding.instance.pointerRouter.addGlobalRoute((e) {
    if (e is PointerDownEvent) eventNote('click at ${e.position.dx.round()},${e.position.dy.round()} (keys: ${where()})');
  });
  eventNote('event log on; keys: ${where()}');
}

class _Lifecycle extends WidgetsBindingObserver {
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) => eventNote('app state: ${state.name}');
}

class _Window with WindowListener {
  @override
  void onWindowEvent(String eventName) {
    if (eventName != 'move' && eventName != 'resize') eventNote('window: $eventName');
  }
}
