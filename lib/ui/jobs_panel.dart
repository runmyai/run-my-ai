// The right panel: Background tasks and Terminal tabs (always open beside
// the chat, see the design). Data comes from lib/state/jobs.dart; the
// Terminal tab is data-side only for now (spool tail as plain text — no
// VT widget exists in the app yet, so no terminal emulation is faked).

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../state/chats.dart';
import '../state/jobs.dart';
import '../state/prefs.dart';
import '../theme.dart';
import 'buttons.dart';

/// The panel at its remembered width, with a drag handle on its left edge.
class JobsPanelFrame extends ConsumerWidget {
  const JobsPanelFrame({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.colors;
    final width = ref.watch(prefsProvider.select((p) => p.jobsPanelWidth));
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        GestureDetector(
          key: const Key('jobs-panel-handle'),
          behavior: HitTestBehavior.opaque,
          onHorizontalDragUpdate: (d) =>
              ref.read(prefsProvider.notifier).setJobsPanelWidth(width - d.delta.dx),
          child: SizedBox(width: 6, child: ColoredBox(color: c.inputFill)),
        ),
        SizedBox(width: width, child: const JobsPanel()),
      ],
    );
  }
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
                style: TextStyle(fontSize: 13, color: c.mainText),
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
  int _tab = 0;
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

  void _selectTab(int tab) {
    setState(() => _tab = tab);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    Widget tabButton(Key key, String label, int tab) {
      final on = _tab == tab;
      return InkWell(
        key: key,
        borderRadius: BorderRadius.circular(6),
        onTap: () => _selectTab(tab),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 13,
              fontWeight: on ? FontWeight.w600 : FontWeight.normal,
              color: on ? c.text : c.sideMuted,
            ),
          ),
        ),
      );
    }

    return ColoredBox(
      color: c.page,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(8, 8, 8, 4),
            child: Row(
              children: [
                Expanded(child: tabButton(const Key('jobs-tab-tasks'), 'Background tasks', 0)),
                Expanded(child: tabButton(const Key('jobs-tab-terminal'), 'Terminal', 1)),
              ],
            ),
          ),
          Divider(height: 1, color: c.inputBorder),
          Expanded(
            child: _tab == 0
                ? const _TasksTab()
                : _TerminalTab(
                    key: ValueKey('terminal-${ref.watch(chatsProvider.select((s) => s.openId))}'),
                    sessionId: ref.watch(chatsProvider.select((s) => s.openId)),
                  ),
          ),
        ],
      ),
    );
  }
}

class _TasksTab extends ConsumerWidget {
  const _TasksTab();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.colors;
    final state = ref.watch(jobsProvider);
    final rows = state.rows;
    if (rows.isEmpty) {
      return Center(
        child: Text('No background tasks', key: const Key('jobs-empty'), style: TextStyle(fontSize: 13, color: c.sideMuted)),
      );
    }
    final selected = state.selectedJobId;
    final output = selected == null ? '' : state.outputFor(selected);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          child: ListView(
            children: [
              for (final job in rows)
                InkWell(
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
                                style: TextStyle(fontSize: 13, color: c.text),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                job.running
                                    ? (job.waiting ? 'waiting for input' : (job.newestLine ?? 'running'))
                                    : (job.signal != null ? 'killed by ${job.signal}' : 'exit code ${job.exitCode ?? "?"}'),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(fontSize: 12, color: c.sideMuted),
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
              style: TextStyle(fontSize: 12, fontFamily: 'monospace', color: c.sideText),
            ),
          ),
        ),
      ],
    );
  }
}

/// The open chat's own terminal (data side: spool tail as plain text —
/// no VT widget exists in the app yet). Keyed by session id from the
/// panel, so switching chats re-opens that chat's shell, never another's.
class _TerminalTab extends ConsumerStatefulWidget {
  const _TerminalTab({super.key, required this.sessionId});

  final String? sessionId;

  @override
  ConsumerState<_TerminalTab> createState() => _TerminalTabState();
}

class _TerminalTabState extends ConsumerState<_TerminalTab> {
  final _input = TextEditingController();

  @override
  void initState() {
    super.initState();
    final sessionId = widget.sessionId;
    if (sessionId != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) ref.read(jobsProvider.notifier).openTerminalForChat(sessionId);
      });
    }
  }

  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  void _send() {
    final line = _input.text;
    final sessionId = widget.sessionId;
    if (line.isEmpty || sessionId == null) return;
    ref.read(jobsProvider.notifier).writeTerminal(sessionId, line);
    _input.clear();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final sessionId = widget.sessionId;
    final tail = sessionId == null
        ? ''
        : ref.watch(jobsProvider.select((s) => s.terminals[sessionId]?.tail ?? ''));
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(12),
            child: Text(
              tail.isEmpty ? 'Terminal output appears here.' : tail,
              key: const Key('terminal-output'),
              style: TextStyle(fontSize: 12, fontFamily: 'monospace', color: c.sideText),
            ),
          ),
        ),
        Divider(height: 1, color: c.inputBorder),
        Padding(
          padding: const EdgeInsets.all(8),
          child: Row(
            children: [
              Expanded(
                child: TextField(
                  key: const Key('terminal-input'),
                  controller: _input,
                  onSubmitted: (_) => _send(),
                  style: TextStyle(fontSize: 13, color: c.text, fontFamily: 'monospace'),
                  decoration: InputDecoration(
                    hintText: 'Type a command',
                    hintStyle: TextStyle(color: c.textMuted),
                    isDense: true,
                    border: const OutlineInputBorder(),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              AppButton(key: const Key('terminal-send'), label: 'Run', onTap: _send),
            ],
          ),
        ),
      ],
    );
  }
}
