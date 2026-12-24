import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../engine/engine_download.dart';
import '../harness/setup_progress.dart';
import '../state/engine_setup.dart';
import '../state/first_run.dart';
import '../state/prefs.dart';
import '../state/providers.dart';
import '../system/downloads.dart';
import '../theme.dart';
import 'buttons.dart';
import 'select_box.dart';
import 'settings/folders_section.dart';

/// Whether the app still has to get its engine: the real engine is used, the user has not chosen their own engine
/// folder, and there is no engine in the app's engine folder or next to the app.
bool engineMissing(WidgetRef ref) =>
    engineMissingFor(ref.read(backendProvider), ref.read(prefsProvider).engineFolder, () => ref.read(foldersProvider));

/// The engine step as a dialog; done when it closes (the engine installed, or put off for later). At the first start
/// ([firstStart]) the app needs its engine: the step cannot be closed until one is installed or chosen.
Future<void> showEngineSetup(BuildContext context, {bool firstStart = false}) => showDialog<void>(
  context: context,
  barrierDismissible: false,
  builder: (_) => EngineSetup(firstStart: firstStart),
);

/// "Download the TokenWing engine": the build picked for this PC chosen (with a list to change it) and its size; one
/// click on Download starts it. Then its progress with Pause / Resume / Cancel and "Checking...", after which the
/// dialog closes by itself. At the first start it has no way to close it before the engine is there, and a Folders
/// list where the app's folders can be changed first, or a folder with the user's own engine chosen.
class EngineSetup extends ConsumerStatefulWidget {
  const EngineSetup({super.key, this.releases, this.firstStart = false});

  /// Where the releases are listed (tests give their own); GitHub's by default.
  final Uri? releases;

  /// The first start's step, which cannot be closed or skipped.
  final bool firstStart;

  @override
  ConsumerState<EngineSetup> createState() => _EngineSetupState();
}

class _EngineSetupState extends ConsumerState<EngineSetup> {
  /// The engine's part: its download outlives this window ([EngineSetupNotifier]).
  late final EngineSetupNotifier _engine;

  /// The Folders list is open.
  var _folders = false;

  /// At the first start (and whenever something the app needs is missing), what the harness needs besides the
  /// engine: listed below it, and the step closes only when the engine and all of it are there. Null elsewhere.
  SetupProgress? _setup;

  /// The setup was finished before and something is gone since: only that is listed, not what was there when the step
  /// opened ([_there]).
  var _repair = false;
  late final ({bool engine, bool tools, bool python, bool git}) _there;

  /// The window closes now, or the setup goes on in the background without it.
  var _closed = false, _left = false;

  @override
  void initState() {
    super.initState();
    _engine = ref.read(engineSetupProvider.notifier);
    _setup = widget.firstStart ? ref.read(harnessManagerProvider)?.setup : null;
    _repair = _setup != null && ref.read(firstRunProvider).setupFinished;
    final now = _setup?.value;
    final engine = _setup != null && !engineMissing(ref);
    _there = (
      engine: _repair && engine,
      tools: _repair && now!.tools.done,
      python: _repair && now!.python.done,
      git: _repair && now!.git == GitPhase.present,
    );
    _setup?.addListener(_setupChanged);
    // (after this frame: a provider does not change while the window is built)
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _engine.open(
        first: widget.firstStart,
        installed: engine,
        needsTools: now != null && !(now.tools.done && now.python.done),
        releases: widget.releases,
      );
      _closeWhenDone();
    });
  }

  @override
  void dispose() {
    _setup?.removeListener(_setupChanged);
    if (!_left) Future.microtask(_engine.close);
    super.dispose();
  }

  void _setupChanged() {
    if (!mounted) return;
    setState(() {});
    _closeWhenDone();
  }

  /// The step closes once the engine and everything else are there.
  void _closeWhenDone() {
    if (!mounted || _closed || !ref.read(engineSetupProvider).complete(_setup?.value)) return;
    _closed = true;
    Navigator.pop(context);
  }

  void _continueInBackground() {
    if (_closed) return;
    _closed = _left = true;
    _engine.toBackground();
    Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    ref.listen(engineSetupProvider.select((s) => s.phase), (_, _) => _closeWhenDone());
    final engine = ref.watch(engineSetupProvider);
    final phase = engine.phase;
    final release = engine.release;
    final progress = engine.progress;
    final own = ref.watch(prefsProvider.select((p) => p.engineFolder));
    final small = TextStyle(fontSize: FontSizes.ui, height: 1.4, color: c.textSecondary);
    final first = widget.firstStart;

    String size(String build) {
      final bytes = release?.assets[engineAsset(thisOs, thisArch, build)]?.size;
      return bytes == null ? '' : '${(bytes / 1e9).toStringAsFixed(1)} GB';
    }

    final setup = _setup?.value;
    final body = <Widget>[
      if (setup != null && !_there.engine) _partTitle('TokenWing engine', c),
      if (_there.engine)
        const SizedBox.shrink()
      else if (phase == EngineSetupPhase.installed)
        Text('Installed', key: const Key('engine-installed'), style: small)
      else if (phase == EngineSetupPhase.looking)
        Text('Looking for the engine for this PC...', style: small)
      else if (phase == EngineSetupPhase.unavailable) ...[
        Text(
          engine.message ?? "The engine download isn't available yet.",
          key: const Key('engine-unavailable'),
          style: small,
        ),
        const SizedBox(height: 6),
        Text(
          'Run My AI ${first ? 'also' : 'still'} works with an engine you already have: choose its folder '
          '${first ? 'under Folders below' : 'in Settings > Folders > Engine'}.',
          style: small,
        ),
      ] else ...[
        SelectBox<String>(
          id: 'engine-build',
          label: 'Engine build',
          value: engine.build,
          width: 420,
          entries: [
            for (final b in engineBuilds(thisOs, thisArch))
              SelectEntry(
                id: b,
                value: b,
                label: [
                  engineBuildLabel(b),
                  size(b),
                  if (b == engine.picked) 'for this PC',
                ].where((s) => s.isNotEmpty).join(' · '),
                enabled: release?.assets.containsKey(engineAsset(thisOs, thisArch, b)) ?? false,
                reason: 'Not in this release',
              ),
          ],
          onChanged: phase == EngineSetupPhase.choose || phase == EngineSetupPhase.failed ? _engine.choose : null,
        ),
        if (engine.mixed) ...[
          const SizedBox(height: 6),
          Text('Using several GPU brands together comes in an update.', key: const Key('engine-mixed'), style: small),
        ],
        if (own != null && phase == EngineSetupPhase.choose) ...[
          const SizedBox(height: 6),
          Text('Run My AI then uses the downloaded engine instead of your own engine folder.', style: small),
        ],
        if (setup != null) ...[
          const SizedBox(height: 10),
          if (phase case EngineSetupPhase.choose || EngineSetupPhase.failed)
            Text('Not installed', key: const Key('engine-status'), style: small)
          else
            ..._download(
              'engine-status',
              progress,
              c,
              small,
              paused: phase == EngineSetupPhase.paused,
              checking: phase == EngineSetupPhase.checking,
            ),
        ] else if (phase case EngineSetupPhase.downloading || EngineSetupPhase.paused || EngineSetupPhase.checking) ...[
          const SizedBox(height: 14),
          LinearProgressIndicator(
            value: phase == EngineSetupPhase.checking
                ? null
                : (progress != null && progress.total > 0 ? progress.done / progress.total : null),
            minHeight: 5,
            borderRadius: BorderRadius.circular(3),
            color: c.text,
            backgroundColor: c.switchTrack,
          ),
          const SizedBox(height: 6),
          Text(_statusLine(phase, progress), key: const Key('engine-status'), style: small),
        ],
        if (phase == EngineSetupPhase.failed && engine.message != null) ...[
          const SizedBox(height: 8),
          Text(
            engine.message!,
            key: const Key('engine-failure'),
            style: TextStyle(fontSize: FontSizes.ui, color: c.danger),
          ),
        ],
      ],
    ];

    if (setup != null) body.addAll(_setupParts(setup, c, small));

    final buttons = setup != null
        ? _setupButtons(engine, setup)
        : switch (phase) {
            EngineSetupPhase.looking || EngineSetupPhase.checking || EngineSetupPhase.installed => <Widget>[],
            EngineSetupPhase.unavailable => [
              if (!first)
                AppButton(key: const Key('engine-later'), label: 'Close', onTap: () => Navigator.pop(context)),
              MainButton(key: const Key('engine-retry'), label: 'Try again', onTap: _engine.look),
            ],
            EngineSetupPhase.choose || EngineSetupPhase.failed => [
              if (!first)
                AppButton(key: const Key('engine-later'), label: 'Not now', onTap: () => Navigator.pop(context)),
              MainButton(
                key: const Key('engine-download'),
                label: phase == EngineSetupPhase.failed ? 'Try again' : 'Download',
                autofocus: true,
                onTap: _engine.start,
              ),
            ],
            EngineSetupPhase.downloading || EngineSetupPhase.paused => [
              AppButton(key: const Key('engine-cancel'), label: 'Cancel', onTap: _engine.cancel),
              phase == EngineSetupPhase.paused
                  ? MainButton(key: const Key('engine-resume'), label: 'Resume', onTap: _engine.start)
                  : AppButton(key: const Key('engine-pause'), label: 'Pause', onTap: _engine.pause),
            ],
          };

    // While all that is missing is on its way, the app can be looked at meanwhile.
    if (first && engine.underWay(setup)) {
      buttons.add(
        MainButton(
          key: const Key('setup-background'),
          label: 'Continue in the background',
          onTap: _continueInBackground,
        ),
      );
    }

    final dialog = Dialog(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 480),
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(20),
          child: Column(
            key: const Key('engine-setup'),
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                _repair
                    ? 'Something is missing'
                    : setup != null
                    ? 'Set up Run My AI'
                    : 'Download the TokenWing engine',
                style: TextStyle(fontSize: FontSizes.heading, fontWeight: FontWeight.w600, color: c.text),
              ),
              const SizedBox(height: 6),
              Text(
                _repair
                    ? 'Run My AI needs this before it can open.'
                    : setup != null
                    ? 'The engine runs the models on your PC; the assistant\'s tools let it work with your files and '
                          'commands. They are downloaded once; updates replace them.'
                    : 'The engine runs the models on your PC. It is downloaded once; updates replace it.',
                style: small,
              ),
              const SizedBox(height: 14),
              ...body,
              // Before anything is downloaded, the folders it goes to can still be changed.
              if (phase
                  case EngineSetupPhase.looking ||
                      EngineSetupPhase.unavailable ||
                      EngineSetupPhase.choose ||
                      EngineSetupPhase.failed
                  when first) ...[
                const SizedBox(height: 14),
                InkWell(
                  key: const Key('engine-folders'),
                  borderRadius: BorderRadius.circular(6),
                  onTap: () => setState(() => _folders = !_folders),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          'Folders',
                          style: TextStyle(fontSize: FontSizes.body, fontWeight: FontWeight.w500, color: c.text),
                        ),
                        Icon(_folders ? Icons.expand_less : Icons.expand_more, size: 18, color: c.textSecondary),
                      ],
                    ),
                  ),
                ),
                if (_folders) const FoldersSection(firstStart: true),
              ],
              if (buttons.isNotEmpty) ...[
                const SizedBox(height: 18),
                Align(
                  alignment: Alignment.centerRight,
                  child: Wrap(spacing: 8, runSpacing: 8, alignment: WrapAlignment.end, children: buttons),
                ),
              ],
            ],
          ),
        ),
      ),
    );
    // Escape cannot close the first start's step either.
    return PopScope(canPop: !first, child: dialog);
  }

  Widget _partTitle(String title, AppColors c, {double top = 0}) => Padding(
    padding: EdgeInsets.only(top: top, bottom: 6),
    child: Text(
      title,
      style: TextStyle(fontSize: FontSizes.body, fontWeight: FontWeight.w500, color: c.text),
    ),
  );

  /// The user's click on Download (Resume, Try again): everything that is missing is fetched, and nothing before it.
  void _startAll() {
    final engine = ref.read(engineSetupProvider).phase, setup = _setup!;
    if (engine case EngineSetupPhase.choose || EngineSetupPhase.paused || EngineSetupPhase.failed) {
      unawaited(_engine.start());
    }
    setup.start?.call();
    if (_canGetGit(setup.value)) unawaited(setup.installGit?.call());
  }

  bool _canGetGit(SetupStatus s) => s.canInstallGit && (s.git == GitPhase.missing || s.git == GitPhase.failed);

  void _pauseAll() {
    if (ref.read(engineSetupProvider).phase == EngineSetupPhase.downloading) _engine.pause();
    _setup!.pause?.call();
  }

  /// The setup step's buttons, for everything together.
  List<Widget> _setupButtons(EngineSetupState engine, SetupStatus s) {
    final phase = engine.phase;
    if (phase == EngineSetupPhase.looking) return [];
    if (phase == EngineSetupPhase.unavailable) {
      return [MainButton(key: const Key('engine-retry'), label: 'Try again', onTap: _engine.look)];
    }
    final git = _canGetGit(s);
    final files =
        phase == EngineSetupPhase.choose ||
        phase == EngineSetupPhase.paused ||
        phase == EngineSetupPhase.failed ||
        s.tools.phase == PartPhase.missing ||
        s.tools.phase == PartPhase.failed ||
        s.python.phase == PartPhase.missing ||
        s.python.phase == PartPhase.failed;
    final failed =
        phase == EngineSetupPhase.failed ||
        s.tools.phase == PartPhase.failed ||
        s.python.phase == PartPhase.failed ||
        s.git == GitPhase.failed;
    final paused = phase == EngineSetupPhase.paused || s.paused;
    return [
      if (phase == EngineSetupPhase.downloading || phase == EngineSetupPhase.paused)
        // (back to choosing the engine's version)
        AppButton(
          key: const Key('engine-cancel'),
          label: 'Cancel',
          onTap: () {
            _setup!.pause?.call();
            _setup!.update(
              (s) => s.tools.done
                  ? s
                  : s.copyWith(
                      tools: const SetupPart(PartPhase.missing),
                      python: s.python.done ? null : const SetupPart(PartPhase.missing),
                    ),
            );
            _engine.cancel();
          },
        ),
      if (files || git)
        MainButton(
          key: Key(paused && !failed ? 'engine-resume' : 'engine-download'),
          label: failed
              ? 'Try again'
              : paused
              ? 'Resume'
              : files
              ? 'Download'
              : 'Install Git',
          autofocus: true,
          onTap: _startAll,
        )
      else if (phase == EngineSetupPhase.downloading || s.downloading)
        AppButton(key: const Key('engine-pause'), label: 'Pause', onTap: _pauseAll),
    ];
  }

  /// The bar of one download with its percentage, speed and time left.
  List<Widget> _download(
    String key,
    DownloadProgress? p,
    AppColors c,
    TextStyle small, {
    required bool paused,
    bool checking = false,
  }) {
    final known = p != null && p.total > 0;
    final (double? fraction, String line) = checking
        ? (null, 'Checking...')
        : !known
        ? (paused ? 0 : null, paused ? 'Paused' : 'Downloading...')
        : p.done >= p.total
        ? (1, 'Downloaded')
        : (p.done / p.total, _statusLine(paused ? EngineSetupPhase.paused : EngineSetupPhase.downloading, p));
    return [_bar(fraction, c), Text(line, key: Key(key), style: small)];
  }

  Widget _bar(double? fraction, AppColors c) => Padding(
    padding: const EdgeInsets.only(bottom: 6),
    child: LinearProgressIndicator(
      value: fraction,
      minHeight: 5,
      borderRadius: BorderRadius.circular(3),
      color: c.text,
      backgroundColor: c.switchTrack,
    ),
  );

  /// The assistant's tools, Python and Git below the engine, each with how far it is and what can be done.
  List<Widget> _setupParts(SetupStatus s, AppColors c, TextStyle small) {
    final setup = _setup!;
    final danger = TextStyle(fontSize: FontSizes.ui, height: 1.4, color: c.danger);
    return [
      if (!_there.tools) ...[
        _partTitle('Assistant\'s tools (Node, ripgrep, uv)', c, top: 18),
        ...switch (s.tools.phase) {
          PartPhase.missing when s.tools.progress == null => [
            Text('Not installed', key: const Key('setup-tools'), style: small),
          ],
          PartPhase.missing => _download('setup-tools', s.tools.progress, c, small, paused: true),
          PartPhase.waiting => [Text('Waiting...', key: const Key('setup-tools'), style: small)],
          PartPhase.working => _download('setup-tools', s.tools.progress, c, small, paused: false),
          PartPhase.done => [Text('Installed', key: const Key('setup-tools'), style: small)],
          PartPhase.failed => [
            Text(s.tools.message ?? 'The download failed.', key: const Key('setup-tools'), style: danger),
          ],
        },
      ],
      if (!_there.python) ...[
        _partTitle('Python 3.14', c, top: 14),
        ...switch (s.python.phase) {
          PartPhase.missing when s.python.progress == null => [
            Text('Not installed', key: const Key('setup-python'), style: small),
          ],
          PartPhase.missing => _download('setup-python', s.python.progress, c, small, paused: true),
          PartPhase.waiting when s.python.progress == null && !s.tools.done => [
            Text('Waiting for the tools...', key: const Key('setup-python'), style: small),
          ],
          PartPhase.waiting => _download('setup-python', s.python.progress, c, small, paused: false),
          PartPhase.working => [_bar(null, c), Text('Setting up...', key: const Key('setup-python'), style: small)],
          PartPhase.done => [Text('Installed', key: const Key('setup-python'), style: small)],
          PartPhase.failed => [
            Text(s.python.message ?? 'Python could not be set up.', key: const Key('setup-python'), style: danger),
          ],
        },
      ],
      if (!_there.git) ...[
        _partTitle('Git', c, top: 14),
        ...switch (s.git) {
          GitPhase.checking => [Text('Checking...', key: const Key('setup-git'), style: small)],
          GitPhase.present => [
            Text(
              s.gitProgress == null ? 'Found on this PC' : 'Installed',
              key: const Key('setup-git'),
              style: small,
            ),
          ],
          GitPhase.installing when !s.gitFetched => _download('setup-git', s.gitProgress, c, small, paused: false),
          GitPhase.missing when s.gitProgress != null => _download('setup-git', s.gitProgress, c, small, paused: true),
          GitPhase.installing => [
            _bar(null, c),
            Text(
              s.gitProgress != null
                  ? 'Setting up...'
                  : 'Installing... If your system asks for your password, enter it in its window.',
              key: const Key('setup-git'),
              style: small,
            ),
          ],
          GitPhase.missing || GitPhase.failed => [
            Text(
              s.git == GitPhase.failed && s.gitMessage != null
                  ? s.gitMessage!
                  : s.canInstallGit
                  ? 'Not installed. Git keeps track of changes to your files.'
                  : 'Not installed. Install Git with your system\'s software installer, then check again.',
              key: const Key('setup-git'),
              style: s.git == GitPhase.failed ? danger : small,
            ),
            // (on Windows the app brings its own with the download: nothing to do or to check)
            if (!Platform.isWindows || !s.canInstallGit)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: AppButton(
                  key: const Key('setup-git-check'),
                  label: 'Check again',
                  onTap: () => setup.checkGit?.call(),
                ),
              ),
          ],
        },
      ],
    ];
  }
}

/// In the top row while the setup goes on in the background: how far its downloads are. A click opens the step again.
class SetupButton extends ConsumerWidget {
  const SetupButton({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final engine = ref.watch(engineSetupProvider);
    if (!engine.background) return const SizedBox.shrink();
    final setup = ref.watch(harnessManagerProvider)?.setup;
    return ListenableBuilder(
      listenable: Listenable.merge([setup]),
      builder: (context, _) {
        final percent = engine.percent(setup?.value);
        return Padding(
          padding: const EdgeInsets.only(right: 8),
          child: AppButton(
            key: const Key('setup-button'),
            icon: Icons.download_rounded,
            label: percent == null ? 'Setting up' : '$percent %',
            dense: true,
            onTap: ref.read(engineSetupProvider.notifier).foreground,
          ),
        );
      },
    );
  }
}

/// What the line under the progress bar says.
String _statusLine(EngineSetupPhase phase, DownloadProgress? p) {
  final percent = p == null || p.total == 0 ? '0 %' : '${(p.done * 100 / p.total).floor()} %';
  switch (phase) {
    case EngineSetupPhase.paused:
      return 'Paused · $percent';
    case EngineSetupPhase.checking:
      return 'Checking...';
    default:
      final speed = p?.bytesPerSecond;
      final left = speed == null || speed <= 0 ? null : Duration(seconds: ((p!.total - p.done) / speed).ceil());
      return [
        percent,
        if (speed != null) '${(speed / 1e6).toStringAsFixed(1)} MB/s',
        if (left != null) '${_duration(left)} left',
      ].join(' · ');
  }
}

String _duration(Duration d) => d.inHours > 0
    ? '${d.inHours} h ${d.inMinutes % 60} min'
    : d.inMinutes > 0
    ? '${d.inMinutes} min'
    : '${d.inSeconds} s';
