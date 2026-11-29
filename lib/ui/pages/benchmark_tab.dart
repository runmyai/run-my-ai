part of 'engine_page.dart';

/// The parts of the benchmark, one on screen at a time.
enum _View { setup, live, history }

/// The Benchmark tab as steps: the setup, the live view of a run (which shows the run's result once it has ended), and
/// the history beside them. The stepper on top switches; the setup is the only door into a run.
class _BenchmarkTab extends ConsumerStatefulWidget {
  const _BenchmarkTab({required this.entry});

  final CatalogEntry entry;

  @override
  ConsumerState<_BenchmarkTab> createState() => _BenchmarkTabState();
}

class _BenchmarkTabState extends ConsumerState<_BenchmarkTab> {
  /// The part on screen; chosen from the state the first time it is built.
  _View? _view;

  /// The part that was on screen before History was opened; History toggles back to it.
  _View? _beforeHistory;

  /// Where a step click goes: into History remembers the way back, out of it uses and clears it.
  void _go(_View v) {
    if (v == _View.history && _view != _View.history) {
      _beforeHistory = _view;
    } else if (v != _View.history) {
      _beforeHistory = null;
    }
    setState(() => _view = v);
  }

  @override
  Widget build(BuildContext context) {
    final state = ref.watch(benchmarkProvider);
    final notifier = ref.read(benchmarkProvider.notifier);
    final result = state.result;
    // Where the tab opens: in the run while it goes on, at its result when one is here, at the setup otherwise.
    _view ??= state.running || result != null ? _View.live : _View.setup;
    // A view that its step no longer allows is left at once (a run was cleared under us).
    final canLive = state.running || result != null || state.live != null;
    if (_view == _View.live && !canLive) _view = _View.setup;

    // The run itself moves the tab: starting it shows it, and its end keeps it there with the whole run's numbers — or
    // shows the setup when it stopped or failed without a result.
    ref.listen<BenchmarkState>(benchmarkProvider, (before, after) {
      if (after.running && !(before?.running ?? false)) {
        setState(() => _view = _View.live);
      } else if ((before?.running ?? false) && !after.running) {
        setState(() => _view = after.result != null ? _View.live : _View.setup);
      }
    });

    final view = _view!;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _Steps(
          current: view,
          running: state.running,
          canSetup: !state.running,
          canLive: canLive,
          hasResult: result != null,
          onGo: _go,
          onHistory: () => _go(_view == _View.history ? (_beforeHistory ?? _View.setup) : _View.history),
        ),
        const SizedBox(height: 14),
        switch (view) {
          // (A finished run's result is no longer live.)
          _View.live => _Panel(
            title: !state.running && result != null ? 'Result' : 'Live',
            child: _LivePanel(state: state, onStop: notifier.stop),
          ),
          _View.history => _Panel(
            title: 'History',
            child: state.history.isEmpty
                ? Text('Finished runs are kept here.', style: TextStyle(fontSize: 13, color: context.colors.textMuted))
                : Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      for (final run in state.history)
                        HistoryRow(
                          key: ValueKey(run.id ?? run.at),
                          result: run,
                          onDelete: () => notifier.delete(run),
                        ),
                    ],
                  ),
          ),
          // The setup is one small panel, with no heading: the step above it is called Setup.
          _ => Align(
            alignment: Alignment.topLeft,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: _setupWidth),
              child: _Panel(key: const Key('benchmark-setup'), child: _BenchmarkSettings(entry: widget.entry, state: state)),
            ),
          ),
        },
      ],
    );
  }
}

/// The stepper at the top of the tab: the two steps and History beside them. The step on screen is lit; a step not
/// reached yet is locked, with the reason under it; a passed step keeps its check. The setup is the only way into a
/// run.
class _Steps extends StatelessWidget {
  const _Steps({
    required this.current,
    required this.running,
    required this.canSetup,
    required this.canLive,
    required this.hasResult,
    required this.onGo,
    required this.onHistory,
  });

  final _View current;
  final bool running;
  final bool canSetup;
  final bool canLive;
  final bool hasResult;
  final void Function(_View) onGo;
  final void Function() onHistory;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    // A step: its circle, its label and, when it is locked, why. The circle is lit for the step on screen, checked
    // for a passed one, and faint for a locked one.
    Widget step(
      String name,
      _View view, {
      required bool enabled,
      required String? sub,
      Key? key,
    }) {
      final isCurrent = current == view;
      final passed = switch (view) {
        _View.setup => !running,
        _View.live => hasResult,
        _View.history => false,
      };
      final circleColor = isCurrent ? c.text : passed ? c.textSecondary : c.textMuted;
      // A step is a button: a bordered pill that shows the hand (hover) and the press, lit while it is the one
      // on screen, quiet when locked.
      return InkWell(
        key: key,
        onTap: enabled && !isCurrent ? () => onGo(view) : null,
        borderRadius: BorderRadius.circular(9),
        hoverColor: c.rowHover,
        splashColor: c.rowHover,
        highlightColor: c.rowHover,
        child: Opacity(
          opacity: enabled ? 1 : 0.55,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            decoration: BoxDecoration(
              color: isCurrent ? c.selected : c.inputFill,
              border: Border.all(color: isCurrent ? c.textSecondary : c.inputBorder),
              borderRadius: BorderRadius.circular(9),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Container(
                  width: 24,
                  height: 24,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    border: Border.all(color: isCurrent ? c.text : c.inputBorder, width: isCurrent ? 2 : 1.2),
                  ),
                  child: passed && !isCurrent
                      ? Icon(Icons.check, size: 14, color: circleColor)
                      : Text('${_View.values.indexOf(view) + 1}', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: circleColor)),
                ),
                const SizedBox(width: 8),
                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      name,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: isCurrent ? FontWeight.w600 : FontWeight.w400,
                        color: enabled ? c.text : c.textMuted,
                      ),
                    ),
                    if (sub != null) Text(sub, style: TextStyle(fontSize: 10.5, color: c.textMuted)),
                  ],
                ),
              ],
            ),
          ),
        ),
      );
    }

    Widget link(bool done) => Expanded(child: Container(height: 1.5, color: done ? c.textMuted : c.inputBorder));

    return Row(
      children: [
        step('Setup', _View.setup, key: const Key('bench-step-1'), enabled: canSetup, sub: running ? 'stop the run to change' : null),
        link(hasResult),
        step('Live', _View.live, key: const Key('bench-step-2'), enabled: canLive, sub: canLive ? null : 'start a run first'),
        const SizedBox(width: 18),
        InkWell(
          key: const Key('bench-history'),
          onTap: onHistory,
          borderRadius: BorderRadius.circular(9),
          hoverColor: c.rowHover,
          splashColor: c.rowHover,
          highlightColor: c.rowHover,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 6),
            decoration: BoxDecoration(
              color: current == _View.history ? c.selected : c.inputFill,
              border: Border.all(color: c.inputBorder),
              borderRadius: BorderRadius.circular(9),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.history, size: 15, color: c.textSecondary),
                const SizedBox(width: 6),
                Text('History', style: TextStyle(fontSize: 12.5, color: c.textSecondary)),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

/// A part of the page: a quiet frame, with a small heading when it has a [title].
class _Panel extends StatelessWidget {
  const _Panel({super.key, this.title, required this.child});

  final String? title;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 14),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: c.inputFill,
        border: Border.all(color: c.inputBorder),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (title != null) ...[
            Text(
              title!.toUpperCase(),
              style: TextStyle(fontSize: 11.5, letterSpacing: 0.8, fontWeight: FontWeight.w600, color: c.textMuted),
            ),
            const SizedBox(height: 12),
          ],
          child,
        ],
      ),
    );
  }
}

/// How wide the setup panel is at most.
const _setupWidth = 700.0;

/// The setup: three choices, the tests as buttons, a line on what the tests do, and Start.
class _BenchmarkSettings extends ConsumerWidget {
  const _BenchmarkSettings({required this.entry, required this.state});

  final CatalogEntry entry;
  final BenchmarkState state;

  /// The width of the labels' column, so that every label starts at one edge and every box at another.
  static const _labelWidth = 130.0;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.colors;
    final notifier = ref.read(benchmarkProvider.notifier);
    final setup = state.setup;
    final replying = ref.watch(chatsProvider.select((s) => s.replyingId != null));
    ref.watch(profilesProvider);
    // A run always uses the model's automatic preset, at the chosen context length.
    final presets = ref.read(profilesProvider.notifier).auto(entry.file).lengths;
    final length = contextChoice(presets, setup.contextLength);
    final problem = notifier.problem(contextLength: length);
    final busy = state.running;
    final library = ref.watch(libraryProvider);
    final files = ref.watch(catalogFilesProvider);
    final downloaded = [for (final id in library.downloaded) ?files[id]];
    final modelEntries = [
      for (final e in downloaded)
        SelectEntry(id: e.file.id, value: e.file.id, label: '${e.model.name}  ${e.file.quantization}'),
    ];
    if (!modelEntries.any((e) => e.value == entry.file.id)) {
      modelEntries.insert(
        0,
        SelectEntry(id: entry.file.id, value: entry.file.id, label: '${entry.model.name}  ${entry.file.quantization}'),
      );
    }

    Widget row(String label, Widget box) => Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Row(
        children: [
          SizedBox(
            width: _labelWidth,
            child: Text(label, style: TextStyle(fontSize: 13, color: c.textSecondary)),
          ),
          Expanded(child: Align(alignment: Alignment.centerLeft, child: box)),
        ],
      ),
    );

    final String status;
    final Color statusColor;
    if (busy) {
      (status, statusColor) = (_phaseText(state), c.textMuted);
    } else if (replying) {
      (status, statusColor) = ('A chat is replying. Wait for it to finish, or stop it.', c.danger);
    } else if (problem != null) {
      (status, statusColor) = (problem, c.danger);
    } else {
      (status, statusColor) = ('Close other apps for accurate results.', c.textMuted);
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        row(
          'Model',
          SelectBox<String>(
            id: 'benchmark-model',
            label: 'Model',
            value: entry.file.id,
            entries: modelEntries,
            onChanged: busy ? null : (id) => ref.read(chatsProvider.notifier).pickModel(id),
          ),
        ),
        row(
          'Context length',
          SelectBox<int>(
            id: 'benchmark-context',
            label: 'Context length',
            value: length,
            entries: [
              for (final n in presets) SelectEntry(id: '$n', value: n, label: contextLabel(n)),
            ],
            onChanged: busy ? null : (n) => notifier.setSetup(setup.copyWith(contextLength: n)),
          ),
        ),
        row(
          'KV cache',
          // A placeholder for now: the choice is kept and shown, and the run does not use it (every preset runs q8_0).
          SelectBox<KvCache>(
            id: 'benchmark-kv',
            label: 'KV cache',
            value: setup.kvCache,
            entries: [for (final k in KvCache.all) SelectEntry(id: k.id, value: k, label: k.label)],
            onChanged: busy ? null : (k) => notifier.setSetup(setup.copyWith(kvCache: k)),
          ),
        ),
        row(
          'Tests',
          // Each test is a button that turns on and off; one that does not fit the context length is greyed, with why.
          Wrap(
            key: const Key('benchmark-test'),
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final t in BenchmarkTest.all)
                Tooltip(
                  message: t.fits(length) ? '' : 'Needs a longer context',
                  child: OptionPill(
                    key: Key('benchmark-test-${t.id}'),
                    label: t.label,
                    chosen: t.fits(length) && setup.tests.contains(t),
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                    onTap: busy || !t.fits(length) ? null : () => notifier.setSetup(setup.toggled(t)),
                  ),
                ),
            ],
          ),
        ),
        if (setup.runnable(length) case final tests when tests.isNotEmpty)
          Text(
            'Two warm-up messages, then ${[for (final t in tests) t.description].join('; ')}. '
            '${tests.length > 1 ? 'Each test starts from right after the warm-ups.' : ''}'.trim(),
            key: const Key('benchmark-test-line'),
            style: TextStyle(fontSize: 12.5, color: c.textMuted),
          ),
        Container(margin: const EdgeInsets.symmetric(vertical: 16), height: 1, color: c.inputBorder),
        Row(
          children: [
            Expanded(
              child: Text(status, key: const Key('benchmark-status'), style: TextStyle(fontSize: 13, color: statusColor)),
            ),
            const SizedBox(width: 16),
            if (busy)
              AppButton(key: const Key('benchmark-stop'), label: 'Stop', onTap: notifier.stop)
            else
              MainButton(
                key: const Key('benchmark-start'),
                label: 'Start',
                onTap: replying || problem != null
                    ? null
                    : () => notifier.start(entry.file, entry.model.name, length, thinking: entry.model.thinking),
              ),
          ],
        ),
        if (state.error != null)
          Padding(
            padding: const EdgeInsets.only(top: 10),
            child: SelectableText(state.error!, style: TextStyle(fontSize: 13, color: c.danger)),
          ),
      ],
    );
  }

  /// Which test is going on, before the rest of the line: only when the run takes several.
  static String _testOf(BenchmarkState state) =>
      state.test == null || state.tests.length < 2 ? '' : '${state.test!.label} (${state.testIndex + 1} of ${state.tests.length}): ';

  static String _phaseText(BenchmarkState state) {
    final progress = state.promptProgress;
    final read = progress == null ? '' : ' (${formatNumber(progress.$1.toDouble(), 0)} of ${formatNumber(progress.$2.toDouble(), 0)} tokens)';
    return switch (state.phase) {
      BenchmarkPhase.loading => 'Starting the engine and loading the model…',
      BenchmarkPhase.warmingUp => 'Warm-up ${state.warmup + 1} of ${state.setup.warmups.length}$read…',
      BenchmarkPhase.measuring =>
        '${_testOf(state)}${state.replyTokens == 0 ? 'Reading the prompt$read…' : 'Writing the reply: ${state.replyTokens} tokens of at most ${state.test?.replyCap ?? 0}…'}',
      BenchmarkPhase.idle => '',
    };
  }
}

/// The run as it goes on and after it: while it goes on, what it is doing (with Stop) and the live cards; once it has
/// ended, its result (the same page the history opens).
class _LivePanel extends StatelessWidget {
  const _LivePanel({required this.state, required this.onStop});

  final BenchmarkState state;
  final VoidCallback onStop;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final series = state.live;
    final result = state.result;
    final hint = state.note ?? (!state.running && result == null ? 'Press Start. The numbers fill in while the run goes on.' : null);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (hint != null) ...[
          Text(hint, style: TextStyle(fontSize: 12.5, color: c.textMuted)),
          const SizedBox(height: 12),
        ],

        // While the run goes on: what it is doing, and the cards at the latest reading.
        if (state.running) ...[
          Row(
            children: [
              Container(width: 8, height: 8, decoration: const BoxDecoration(color: Colors.greenAccent, shape: BoxShape.circle)),
              const SizedBox(width: 8),
              Text(_liveTitle(state), key: const Key('live-title'), style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: c.text)),
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.only(left: 12, right: 12),
                  child: Text(_liveLine(state) ?? '', style: TextStyle(fontSize: 12.5, color: c.textMuted)),
                ),
              ),
              AppButton(key: const Key('benchmark-live-stop'), label: 'Stop', dense: true, onTap: onStop),
            ],
          ),
          const SizedBox(height: 12),
          if (series == null || series.isEmpty)
            Text('Starting…', style: TextStyle(fontSize: 13, color: c.textMuted))
          else
            MetricCards(
              series: series,
              rows: metricRows(
                series,
                gpuNames: state.hardware.gpus,
                speed: state.phase == BenchmarkPhase.measuring && state.replyTokens > 0 ? 'speed.tokens' : null,
              ),
              speedFields: _speedFields(state),
              speedNote: switch (state.phase) {
                BenchmarkPhase.loading => 'loading the model',
                BenchmarkPhase.warmingUp => 'warming up',
                _ => null,
              },
            ),
        ],

        if (!state.running && result != null) ResultView(result: result),
      ],
    );
  }

  /// What the run is doing, in the live heading.
  static String _liveTitle(BenchmarkState state) {
    final n = state.tests.length;
    return switch (state.phase) {
      BenchmarkPhase.warmingUp => 'Warm-up ${state.warmup + 1} of ${state.setup.warmups.length}',
      BenchmarkPhase.measuring when state.test != null => n > 1 ? '${state.test!.label} (${state.testIndex + 1} of $n)' : state.test!.label,
      _ => 'Loading the model',
    };
  }

  /// The Speed card's fields besides the reply speed: each finished test's speed and time, then the test going on's
  /// tokens written (or, while it reads its prompt layer by layer, how far it is) and its time so far.
  static List<SpeedField> _speedFields(BenchmarkState state) {
    if (state.phase != BenchmarkPhase.measuring) return const [];
    final measured = [for (final t in state.turns) if (!t.warmup) t];
    final start = state.turnStartSeconds;
    final pass = state.promptPass;
    return [
      for (var i = 0; i < state.testIndex && i < measured.length && i < state.tests.length; i++)
        SpeedField(
          'done-${state.tests[i].id}',
          state.tests[i].label,
          state.tests[i].isReplySpeed
              ? '${measured[i].tokensPerSecond.toStringAsFixed(1)} tokens/s'
              : '${formatNumber(measured[i].promptTokensPerSecond, 0)} tokens/s',
          note: _duration(measured[i].totalMillis / 1000),
        ),
      if (state.replyTokens > 0)
        SpeedField('speed.written', 'Tokens written', '${state.replyTokens}')
      else if (pass != null)
        SpeedField('speed.pass', 'Reading the prompt', '${100 * pass.$1 ~/ pass.$2} %', share: pass.$1 / pass.$2),
      if (start != null && state.live != null)
        SpeedField('speed.time', 'Time', _duration((state.live!.end - start).clamp(0, double.infinity).toDouble())),
    ];
  }

  /// [seconds] as a time: "12.3 s", "4 min 05 s".
  static String _duration(double seconds) =>
      seconds < 60 ? '${seconds.toStringAsFixed(1)} s' : '${seconds ~/ 60} min ${(seconds % 60).floor().toString().padLeft(2, '0')} s';

  /// How far the test going on is; null at other times.
  static String? _liveLine(BenchmarkState state) {
    if (state.phase != BenchmarkPhase.measuring) return null;
    if (state.replyTokens > 0) return 'Writing the reply: ${state.replyTokens} tokens…';
    // (A prompt read layer by layer has its progress in the Speed card; the token count only moves at its end.)
    final p = state.promptPass != null ? null : state.promptProgress;
    return p == null
        ? 'Reading the prompt…'
        : 'Reading the prompt: ${formatNumber(p.$1.toDouble(), 0)} of ${formatNumber(p.$2.toDouble(), 0)} tokens…';
  }
}
