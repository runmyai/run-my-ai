import 'dart:async';
import 'dart:math';
import 'dart:ui' show FlutterView;

import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';
import 'package:screen_retriever/screen_retriever.dart';
import 'package:window_manager/window_manager.dart';

import '../dev/event_note.dart';
import 'app_window.dart';

/// The window's smallest width, from what it holds: rows that must show whole ([NeedsFullWidth]) each say how much
/// wider the window must be for them, and the smallest width is the most any of them needs (never under
/// [minWindowSize], never over the screen). A row's need is kept when its page closes, so the minimum does not change
/// with the page shown. [extra] is room the layout gives back later (the hidden sidebar's width).
class WindowMinWidth {
  WindowMinWidth._();

  static final _needs = <String, double>{};
  static double extra = 0;
  static var _scheduled = false;
  static double? _set;

  /// [window]: the window's width now; [shortfall]: how much more the row needs than it was given.
  static void report(String id, double window, double shortfall) {
    _needs[id] = window + shortfall + extra;
    if (_scheduled) return;
    _scheduled = true;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      _scheduled = false;
      unawaited(_apply());
    });
  }

  /// The smallest width the rows reported so far need (before the floor and the screen).
  @visibleForTesting
  static double get needed => _needs.values.fold(0.0, max);

  static Future<void> _apply() async {
    var width = max(minWindowSize.width, _needs.values.fold(0.0, max)).ceilToDouble();
    try {
      final screen = await screenRetriever.getPrimaryDisplay();
      width = min(width, (screen.visibleSize ?? screen.size).width);
      if (width == _set) return;
      _set = width;
      eventNote('window: smallest width ${width.round()} (rows: ${_needs.map((k, v) => MapEntry(k, v.round()))})');
      await setWindowMinimumSize(Size(width, minWindowSize.height));
      // A new smallest width does not widen a window that is narrower already (Linux keeps its size): it is widened
      // here, unless it fills the screen.
      if (await windowManager.isMaximized() || await windowManager.isFullScreen()) return;
      final size = await windowManager.getSize();
      if (size.width < width) {
        eventNote('window: widened from ${size.width.round()} to ${width.round()}');
        await windowManager.setSize(Size(width, size.height));
      }
    } on Object {
      // No window to size (tests, the command line): nothing to do.
    }
  }
}

/// Lays [child] out as usual and tells [WindowMinWidth] how much wider than given it needs to be to show at its full
/// natural width (a row of buttons that must not be cut off or wrap).
class NeedsFullWidth extends SingleChildRenderObjectWidget {
  const NeedsFullWidth({super.key, required this.id, required Widget super.child});

  final String id;

  @override
  RenderObject createRenderObject(BuildContext context) => RenderNeedsFullWidth(id, View.of(context));

  @override
  void updateRenderObject(BuildContext context, RenderNeedsFullWidth renderObject) => renderObject
    ..id = id
    ..view = View.of(context);
}

class RenderNeedsFullWidth extends RenderProxyBox {
  RenderNeedsFullWidth(this.id, this.view);

  String id;
  FlutterView view;

  @override
  void performLayout() {
    super.performLayout();
    final box = child;
    if (box == null || !constraints.hasBoundedWidth) return;
    WindowMinWidth.report(
      id,
      view.physicalSize.width / view.devicePixelRatio,
      box.getMaxIntrinsicWidth(double.infinity) - constraints.maxWidth,
    );
  }
}
