import 'dart:math';

// The right panel: Background tasks and Terminal tabs (always open beside
// the chat, see the design). Data comes from lib/state/jobs.dart; the
// Terminal tab is data-side only for now (spool tail as plain text — no
// VT widget exists in the app yet, so no terminal emulation is faked).

import 'package:flutter/material.dart';
import 'package:xterm/xterm.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../state/chats.dart';
import '../state/jobs.dart';
import '../state/prefs.dart';
import '../state/secrets.dart';
import '../state/today.dart';
import '../theme.dart';
import 'buttons.dart';
import 'shortcuts.dart' show TakesTyping;

/// The panel at its remembered width, with a drag handle on its left edge.
class JobsPanelFrame extends ConsumerWidget {
  const JobsPanelFrame({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // Never narrower than its two tabs need side by side, at the font and text size in use (nothing cut off).
    final width = max(ref.watch(prefsProvider.select((p) => p.jobsPanelWidth)), _tabsWidth(context));
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        // The edge to drag for its width: unseen, the pointer shows it.
        MouseRegion(
          cursor: SystemMouseCursors.resizeColumn,
          child: GestureDetector(
            key: const Key('jobs-panel-handle'),
            behavior: HitTestBehavior.opaque,
            onHorizontalDragUpdate: (d) =>
                ref.read(prefsProvider.notifier).setJobsPanelWidth(width - d.delta.dx),
            child: const SizedBox(width: 6),
          ),
        ),
        SizedBox(width: width, child: const JobsPanel()),
      ],
    );
  }
}

const _tabs = ['Background tasks', 'Terminal'];
const _tabPad = 14.0, _tabGap = 2 * _tabFlare, _panelPad = 8.0;

/// The room the tabs need side by side (each measured as the chosen one, in its heavier weight).
double _tabsWidth(BuildContext context) {
  final style = DefaultTextStyle.of(context).style.merge(
    const TextStyle(fontSize: FontSizes.ui, fontWeight: FontWeight.w600),
  );
  // (the panel's left line and padding, the gaps, and the chosen last tab's curve out into the line)
  var width = 1 + _panelPad + _tabGap * (_tabs.length - 1) + _tabFlare;
  for (final label in _tabs) {
    final painter = TextPainter(
      text: TextSpan(text: label, style: style),
      textDirection: TextDirection.ltr,
      textScaler: MediaQuery.textScalerOf(context),
      maxLines: 1,
    )..layout();
    width += painter.width + _tabPad * 2;
    painter.dispose();
  }
  return width.ceilToDouble() + 1;
}

/// The notices bar above the message box: finished background tasks are
/// waiting unreported in this chat; the button hands them to the model.
class JobsNoticeBar extends ConsumerWidget {
  const JobsNoticeBar({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.colors;
    final openId = ref.watch(chatsProvider.select((s) => s.openId));
    if (openId == null) return const SizedBox.shrink();
    final count = ref.watch(jobsProvider.select((s) => s.pendingCountFor(openId)));
    if (count == 0) return const SizedBox.shrink();
    return Padding(
      key: const Key('jobs-notice-bar'),
      padding: const EdgeInsets.only(bottom: 8),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(color: c.mainFill, borderRadius: BorderRadius.circular(8)),
        child: Row(
          children: [
            Expanded(
              child: Text(
                count == 1 ? '1 background task finished' : '$count background tasks finished',
                style: TextStyle(fontSize: FontSizes.ui, color: c.mainText),
              ),
            ),
            AppButton(
              key: const Key('jobs-bar-continue'),
              label: 'Let the model continue',
              onTap: () => ref.read(jobsProvider.notifier).deliverNotices(openId),
            ),
          ],
        ),
      ),
    );
  }
}

class JobsPanel extends ConsumerStatefulWidget {
  const JobsPanel({super.key});

  @override
  ConsumerState<JobsPanel> createState() => _JobsPanelState();
}

class _JobsPanelState extends ConsumerState<JobsPanel> {
  late final JobsNotifier _jobs;

  @override
  void initState() {
    super.initState();
    _jobs = ref.read(jobsProvider.notifier);
    WidgetsBinding.instance.addPostFrameCallback((_) => _jobs.startPolling());
  }

  @override
  void dispose() {
    _jobs.stopPolling();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final shown = ref.watch(panelTabProvider);
    final openId = ref.watch(chatsProvider.select((s) => s.openId));
    Widget tab(Key key, String label, int index) => _PanelTab(
      key: key,
      label: label,
      on: shown == index,
      onTap: () => ref.read(panelTabProvider.notifier).select(index),
    );

    // A straight line down its left edge, meeting the line under the top row.
    return DecoratedBox(
      decoration: BoxDecoration(border: Border(left: BorderSide(color: c.border))),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Tabs as in a browser: a line runs under them; the chosen tab is outlined, rounded at the top, and
          // curves out into that line at its foot, the line open under it (it flows into the panel below).
          Padding(
            padding: const EdgeInsets.fromLTRB(_panelPad, _panelPad, 0, 0),
            child: CustomPaint(
              painter: _TabLine(color: c.border),
              child: Row(
                children: [
                  tab(const Key('jobs-tab-tasks'), _tabs[0], 0),
                  const SizedBox(width: _tabGap),
                  tab(const Key('jobs-tab-terminal'), _tabs[1], 1),
                ],
              ),
            ),
          ),
          Expanded(
            // (a new chat's terminal is ready before its first message, under the id the chat will get)
            child: shown == 0
                ? const _TasksTab()
                : Builder(builder: (context) {
                    final terminalId = openId ?? ref.read(chatsProvider.notifier).upcomingChatId;
                    return _TerminalTab(key: ValueKey('terminal-$terminalId'), sessionId: terminalId);
                  }),
          ),
        ],
      ),
    );
  }
}

/// One tab of the right panel: the chosen one filled grey, the other plain text that lights up under the pointer.
class _PanelTab extends StatefulWidget {
  const _PanelTab({super.key, required this.label, required this.on, required this.onTap});

  final String label;
  final bool on;
  final VoidCallback onTap;

  @override
  State<_PanelTab> createState() => _PanelTabState();
}

class _PanelTabState extends State<_PanelTab> {
  var _hover = false;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final on = widget.on;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTap,
        child: CustomPaint(
          painter: on ? _ChosenTab(fill: c.page, line: c.border) : null,
          child: Container(
            height: _tabHeight,
            padding: const EdgeInsets.symmetric(horizontal: _tabPad),
            alignment: Alignment.center,
            decoration: !on && _hover
                ? BoxDecoration(color: c.rowHover, borderRadius: const BorderRadius.vertical(top: Radius.circular(7)))
                : null,
            child: Text(
              widget.label,
              maxLines: 1,
              style: TextStyle(
                fontSize: FontSizes.ui,
                fontWeight: on ? FontWeight.w600 : FontWeight.normal,
                color: on ? c.text : c.sideMuted,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

const _tabHeight = 32.0, _tabTop = 7.0, _tabFlare = 6.0;

/// The line under the tabs, across the panel.
class _TabLine extends CustomPainter {
  _TabLine({required this.color});
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final y = size.height - 0.5;
    canvas.drawLine(Offset(-_panelPad, y), Offset(size.width, y), Paint()..color = color);
  }

  @override
  bool shouldRepaint(_TabLine old) => old.color != color;
}

/// The chosen tab: filled like the panel (covering the line under it), outlined with rounded top corners, its sides
/// curving out into the line at the foot.
class _ChosenTab extends CustomPainter {
  _ChosenTab({required this.fill, required this.line});
  final Color fill;
  final Color line;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width, h = size.height - 0.5;
    final path = Path()
      ..moveTo(-_tabFlare, h)
      ..quadraticBezierTo(0, h, 0, h - _tabFlare)
      ..lineTo(0, _tabTop)
      ..quadraticBezierTo(0, 0, _tabTop, 0)
      ..lineTo(w - _tabTop, 0)
      ..quadraticBezierTo(w, 0, w, _tabTop)
      ..lineTo(w, h - _tabFlare)
      ..quadraticBezierTo(w, h, w + _tabFlare, h);
    canvas.drawPath(Path.from(path)..lineTo(-_tabFlare, h)..close(), Paint()..color = fill);
    // (the line under the tab, covered: the tab opens into the panel)
    canvas.drawRect(Rect.fromLTRB(-_tabFlare + 0.5, h - 0.5, w + _tabFlare - 0.5, size.height + 0.5), Paint()..color = fill);
    canvas.drawPath(path, Paint()
      ..color = line
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1);
  }

  @override
  bool shouldRepaint(_ChosenTab old) => old.fill != fill || old.line != line;
}

class _TasksTab extends ConsumerStatefulWidget {
  const _TasksTab();

  @override
  ConsumerState<_TasksTab> createState() => _TasksTabState();
}

class _TasksTabState extends ConsumerState<_TasksTab> {
  // The finished tasks fold out under their count (folded at first).
  var _finishedOpen = false;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final state = ref.watch(jobsProvider);
    // The open chat's own tasks (a new chat's too, under the id it will get): running first, then the finished ones.
    final chatId = ref.watch(chatsProvider.select((s) => s.openId)) ?? ref.read(chatsProvider.notifier).upcomingChatId;
    final rows = [for (final j in state.rows) if (j.sessionId == chatId) j];
    final today = ref.watch(todayProvider);
    final firstFinished = rows.indexWhere((j) => !j.running);
    if (rows.isEmpty) {
      return Center(
        child: Text('No background tasks', key: const Key('jobs-empty'), style: TextStyle(fontSize: FontSizes.ui, color: c.sideMuted)),
      );
    }
    final selected = state.selectedJobId;
    final output = selected == null ? '' : state.outputFor(selected);
    // A password ask waiting on a job surfaces on its row even when the
    // ask could not be attributed to a chat (no box anywhere then).
    final passwordAsks = ref.watch(secretsProvider.select((s) => s.asksByJob.keys.toSet()));
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          child: ListView(
            children: [
              for (final (i, job) in rows.indexed) ...[
                if (i == firstFinished)
                  InkWell(
                    key: const Key('jobs-finished-heading'),
                    onTap: () => setState(() => _finishedOpen = !_finishedOpen),
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(12, 10, 12, 6),
                      child: Row(children: [
                        Text('Finished (${rows.length - firstFinished})',
                            style: TextStyle(fontSize: FontSizes.small, color: c.sideMuted)),
                        const SizedBox(width: 2),
                        AnimatedRotation(
                          turns: _finishedOpen ? 0 : -0.25,
                          duration: const Duration(milliseconds: 150),
                          child: Icon(Icons.keyboard_arrow_down, size: 14, color: c.sideMuted),
                        ),
                      ]),
                    ),
                  ),
                if (job.running || _finishedOpen) InkWell(
                  key: Key('job-row-${job.jobId}'),
                  onTap: () => ref.read(jobsProvider.notifier).selectJob(job.jobId),
                  child: Container(
                    color: job.jobId == selected ? c.rowSelected : Colors.transparent,
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                job.command,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(fontSize: FontSizes.ui, color: c.text),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                job.running
                                    ? (passwordAsks.contains(job.jobId)
                                        ? 'A command is waiting for a password.'
                                        : (job.waiting ? 'waiting for input' : (job.newestLine ?? 'running')))
                                    : '${job.signal != null ? 'killed by ${job.signal}' : 'exit code ${job.exitCode ?? "?"}'}'
                                        ' · ${_span(job, today)}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(fontSize: FontSizes.small, color: c.sideMuted),
                              ),
                            ],
                          ),
                        ),
                        if (job.running)
                          AppIconButton(
                            key: Key('stop-${job.jobId}'),
                            icon: Icons.stop,
                            tooltip: 'Stop',
                            size: 28,
                            onTap: () => ref.read(jobsProvider.notifier).stopJob(job.jobId),
                          ),
                      ],
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
        Divider(height: 1, color: c.inputBorder),
        SizedBox(
          height: 180,
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(12),
            child: Text(
              output.isEmpty ? 'Select a task to see its output.' : output,
              key: const Key('jobs-output'),
              style: TextStyle(fontSize: FontSizes.small, fontFamily: codeFont, color: c.sideText),
            ),
          ),
        ),
      ],
    );
  }
}

/// The open chat's own terminal (a new chat's too, under the id it will get). Keyed by session id from the panel, so
/// switching chats shows that chat's shell, never another's.
class _TerminalTab extends ConsumerStatefulWidget {
  const _TerminalTab({super.key, required this.sessionId});

  final String? sessionId;

  @override
  ConsumerState<_TerminalTab> createState() => _TerminalTabState();
}

class _TerminalTabState extends ConsumerState<_TerminalTab> {
  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final sessionId = widget.sessionId;
    final terminal = sessionId == null ? null : ref.watch(jobsProvider.select((s) => s.terminals[sessionId]?.terminal));
    if (terminal == null) {
      // (opened once per chat: at first, and again after its shell ended)
      if (sessionId != null) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) ref.read(jobsProvider.notifier).openTerminalForChat(sessionId);
        });
      }
      return Padding(
        padding: const EdgeInsets.all(12),
        child: Text(
          sessionId == null ? 'Open a chat to use its terminal.' : 'Starting the terminal…',
          style: TextStyle(fontSize: FontSizes.small, color: c.textMuted),
        ),
      );
    }
    // A real terminal: typing goes straight to the shell at its prompt; it follows the panel's size.
    return TakesTyping(
      child: TerminalView(
        terminal,
        key: const Key('terminal-view'),
        autofocus: true,
        padding: const EdgeInsets.all(8),
        theme: terminalThemeFor(c),
        textStyle: const TerminalStyle(fontSize: FontSizes.small, fontFamily: codeFont),
      ),
    );
  }
}

/// The terminal's colours on the app's surface: its text, background, cursor and selection from the theme; the
/// sixteen program colours as terminals usually have them.
TerminalTheme terminalThemeFor(AppColors c) {
  const d = TerminalThemes.defaultTheme;
  return TerminalTheme(
    cursor: c.text,
    selection: c.text.withValues(alpha: 0.25),
    foreground: c.text,
    background: c.page,
    black: d.black,
    white: d.white,
    red: d.red,
    green: d.green,
    yellow: d.yellow,
    blue: d.blue,
    magenta: d.magenta,
    cyan: d.cyan,
    brightBlack: d.brightBlack,
    brightRed: d.brightRed,
    brightGreen: d.brightGreen,
    brightYellow: d.brightYellow,
    brightBlue: d.brightBlue,
    brightMagenta: d.brightMagenta,
    brightCyan: d.brightCyan,
    brightWhite: d.brightWhite,
    searchHitBackground: d.searchHitBackground,
    searchHitBackgroundCurrent: d.searchHitBackgroundCurrent,
    searchHitForeground: d.searchHitForeground,
  );
}

/// When a finished task ran: "started – ended" (each a short stamp; the end is unknown when its length is).
String _span(JobRow job, DateTime today) {
  final start = DateTime.fromMillisecondsSinceEpoch(job.startedAt);
  final took = job.durationMs;
  final end = took == null ? null : start.add(Duration(milliseconds: took));
  return end == null ? stampLabel(start, today) : '${stampLabel(start, today)} – ${stampLabel(end, today)}';
}
