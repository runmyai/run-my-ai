import 'dart:async';
import 'dart:io';
import 'dart:ui' show PlatformDispatcher;

import 'package:flutter/material.dart';

import '../cli/channel.dart';
import '../cli/lock.dart';
import '../data/storage.dart';
import '../theme.dart';
import 'buttons.dart';

/// Shown instead of the app while Run My AI runs in the terminal (the command line holds the data folder: only one of
/// the two runs at a time). Stop ends it there and opens the app ([onFree] gets the data folder's claim).
class CliRunning extends StatelessWidget {
  const CliRunning({super.key, required this.storage, required this.onFree});

  final Storage storage;
  final void Function(DataLock lock) onFree;

  @override
  Widget build(BuildContext context) {
    final light = PlatformDispatcher.instance.platformBrightness == Brightness.light;
    return MaterialApp(
      title: 'Run My AI',
      debugShowCheckedModeBanner: false,
      theme: buildTheme(light ? Brightness.light : Brightness.dark),
      home: _Page(storage: storage, onFree: onFree),
    );
  }
}

class _Page extends StatefulWidget {
  const _Page({required this.storage, required this.onFree});

  final Storage storage;
  final void Function(DataLock lock) onFree;

  @override
  State<_Page> createState() => _PageState();
}

class _PageState extends State<_Page> {
  String? _doing;
  String? _problem;
  var _stopping = false;
  var _freed = false;
  Timer? _watch;

  String get _socket => socketPath(widget.storage.dir, Platform.environment);

  @override
  void initState() {
    super.initState();
    unawaited(_readStatus());
    // A short command's background part ends by itself: the app opens as soon as the data folder is free.
    _watch = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!_stopping) _take();
    });
  }

  @override
  void dispose() {
    _watch?.cancel();
    super.dispose();
  }

  /// Takes the data folder's claim when the command line has let it go; true once the app has it.
  bool _take() {
    if (_freed) return true;
    final lock = DataLock.take(widget.storage.dir, Holder.app);
    if (lock == null) return false;
    _freed = true;
    _watch?.cancel();
    widget.onFree(lock);
    return true;
  }

  /// What the command line is doing, in its own first line.
  Future<void> _readStatus() async {
    final channel = await Channel.connect(_socket);
    if (channel == null) return;
    try {
      channel.send({'t': 'do', 'cmd': 'status'});
      final first = await channel.messages
          .firstWhere((m) => m['t'] == 'line' || m['t'] == 'end')
          .timeout(const Duration(seconds: 3));
      if (first['t'] == 'line' && mounted) setState(() => _doing = '${first['text']}');
    } on Object {
      // it says nothing: the general words stay
    } finally {
      await channel.close();
    }
  }

  Future<void> _stop() async {
    setState(() {
      _stopping = true;
      _problem = null;
    });
    final channel = await Channel.connect(_socket);
    channel?.send({'t': 'do', 'cmd': 'quit'});
    // Stopping hosting closes ports and the router's forwards first: it can take a while.
    for (var i = 0; i < 200; i++) {
      if (_take()) {
        await channel?.close();
        return;
      }
      await Future<void>.delayed(const Duration(milliseconds: 300));
    }
    await channel?.close();
    if (mounted) {
      setState(() {
        _stopping = false;
        _problem = "It didn't stop. Stop it in the terminal with: runmyai stop";
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Scaffold(
      backgroundColor: c.page,
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 480),
          child: Padding(
            padding: const EdgeInsets.all(32),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Run My AI is running in the terminal',
                  style: TextStyle(fontSize: FontSizes.page, fontWeight: FontWeight.w500, color: c.text),
                ),
                const SizedBox(height: 12),
                if (_doing != null) ...[
                  Text(_doing!, style: TextStyle(fontSize: FontSizes.body, height: 1.5, color: c.text)),
                  const SizedBox(height: 8),
                ],
                Text(
                  'Only one of the two runs at a time. Stop it here to open the app, or in the terminal with: '
                  'runmyai stop',
                  style: TextStyle(fontSize: FontSizes.body, height: 1.5, color: c.textSecondary),
                ),
                if (_problem != null) ...[
                  const SizedBox(height: 12),
                  Text(_problem!, style: TextStyle(fontSize: FontSizes.body, height: 1.5, color: c.danger)),
                ],
                const SizedBox(height: 24),
                Row(
                  children: [
                    AppButton(label: _stopping ? 'Stopping…' : 'Stop it and open', onTap: _stopping ? null : _stop),
                    const SizedBox(width: 12),
                    AppButton(label: 'Close', onTap: () => exit(0)),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
