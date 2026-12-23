import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../thinking_toggle.dart' show thinkingLabel;
import '../../backend/backend.dart';
import '../../state/serve.dart';
import '../watch_listenable.dart';
import '../../data/models.dart';
import '../../engine/engine_download.dart' show installedEngine;
import '../../harness/harness_chat_client.dart';
import '../../harness/skill_analysis.dart' show skillCompatibilityAllows, skillCompatibilityOf;
import '../../state/benchmark.dart';
import '../../state/chats.dart';
import '../../state/installed.dart';
import '../../state/library.dart';
import '../../state/providers.dart';
import '../../state/store.dart';
import '../../state/tuning_runs.dart';
import '../../state/updates.dart' show modelNeedsUpdate;
import '../../system/app_version.dart';
import '../../system/open_target.dart';
import '../../theme.dart';
import '../benchmark/fold.dart';
import '../buttons.dart';
import '../settings/passwords_section.dart' show showAddKeyDialog;
import '../settings/skills_section.dart';
import '../skill_text.dart';
import '../update_page.dart' show UpdatePage, formatSkillDate;

/// The line the Store shows while our website can't be reached (or what it sent isn't ours).
const storeUnreachableText = "The Store can't be reached right now. What's on this PC is under Installed.";

/// The Models tab's line while the Store can't be reached: only downloaded models show.
const modelsOfflineText = "The Store can't be reached right now, so only the models on this PC show.";

/// The marks of installed things the Store no longer offers.
const noLongerInStoreText = 'No longer in the Store';
const reportedHarmfulText = 'Reported as harmful';

/// Immutable snapshot of one Store card's in-progress or failed download.
class _CardJobState {
  const _CardJobState({
    this.step = 'Starting…',
    this.received = 0,
    this.total,
    this.bytesPerSecond,
    this.filesDone,
    this.filesTotal,
    this.error,
    this.active = true,
  });

  final String step;
  final int received;
  final int? total;
  final double? bytesPerSecond;
  final int? filesDone;
  final int? filesTotal;
  final String? error;
  final bool active;

  double? get fraction => total != null && total! > 0 ? (received / total!).clamp(0.0, 1.0) : null;

  String statusText() {
    if (step == 'Downloading…' && (received > 0 || filesTotal != null)) {
      if (total != null && total! > 0) {
        final pct = '${((received / total!).clamp(0.0, 1.0) * 100).floor()} %';
        return [
          pct,
          if (bytesPerSecond != null) _fmtRate(bytesPerSecond!),
          if (filesTotal != null) '${filesDone ?? 0} / $filesTotal files' else '${_fmtBytes(received)} / ${_fmtBytes(total!)}',
        ].join(' · ');
      }
      return [
        'Downloading',
        if (received > 0) _fmtBytes(received),
        if (bytesPerSecond != null) _fmtRate(bytesPerSecond!),
      ].join(' · ');
    }
    return step;
  }

  static String _fmtBytes(int bytes) => bytes >= 1024 * 1024
      ? '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB'
      : bytes >= 1024
      ? '${(bytes / 1024).round()} KB'
      : '$bytes B';

  static String _fmtRate(double bps) => bps >= 1e6
      ? '${(bps / 1e6).toStringAsFixed(1)} MB/s'
      : bps >= 1e3
      ? '${(bps / 1e3).round()} KB/s'
      : '${bps.round()} B/s';
}

class _CardJob {
  _CardJob() : notifier = ValueNotifier(const _CardJobState());

  final ValueNotifier<_CardJobState> notifier;
  bool cancelled = false;
  int? downloadStartMs;

  double? rateFor(int received) {
    if (received <= 0) return null;
    final now = DateTime.now().millisecondsSinceEpoch;
    final start = downloadStartMs ??= now;
    final elapsedMs = now - start;
    if (elapsedMs < 200) return null;
    return received * 1000.0 / elapsedMs;
  }
}

/// The Store: Models (from our website's list), Skills (in the list's order, loaded page by page) and
/// Installed (the skills added).
class StorePage extends ConsumerStatefulWidget {
  const StorePage({super.key});

  @override
  ConsumerState<StorePage> createState() => _StorePageState();
}

class _StorePageState extends ConsumerState<StorePage> {
  var _tab = 0; // 0 Models, 1 Skills, 2 Installed
  final _scroll = ScrollController();
  final _query = TextEditingController();
  var _search = '';
  Timer? _searchTimer;
  final _jobs = <String, _CardJob>{};
  final _lookedDetails = <String, StoreEntry>{};
  String? _error;

  @override
  void initState() {
    super.initState();
    // Pre-warm the first page of skills quietly so opening the Skills tab feels instant.
    Future.microtask(() {
      if (mounted) ref.read(storePagesProvider(''));
    });
  }

  @override
  void dispose() {
    _searchTimer?.cancel();
    _scroll.dispose();
    _query.dispose();
    for (final j in _jobs.values) {
      j.notifier.dispose();
    }
    super.dispose();
  }

  void _selectTab(int tab) {
    setState(() {
      _tab = tab;
      _error = null;
    });
    if (tab == 1 || tab == 2) {
      ref.invalidate(installedSkillsProvider);
    }
    if (_scroll.hasClients) _scroll.jumpTo(0);
  }

  void _refresh() {
    setState(() => _error = null);
    if (_tab == 0) {
      ref.invalidate(catalogProvider);
    } else if (_tab == 1) {
      ref.invalidate(installedSkillsProvider);
      ref.invalidate(storePagesProvider(_search));
    } else {
      ref.invalidate(installedSkillsProvider);
      ref.invalidate(installedThingsProvider);
      ref.invalidate(installedStandingProvider);
    }
  }

  void _resetScroll() {
    if (_scroll.hasClients) _scroll.jumpTo(0);
  }

  /// Installs the skill [entry] with per-card step, progress, cancel, and duplicate check.
  Future<void> _install(StoreEntry entry) async {
    final ours = oursSkillsDir(ref.read(storageProvider).dir);
    final existingName = entry.skill ?? entry.name;
    final existingThings = ref.read(installedThingsProvider).value ?? const <InstalledThing>[];
    final sameOrigin = existingThings.any((t) => t.storeId == entry.id);
    var replaceExisting = sameOrigin;
    var keepBoth = false;
    if (!sameOrigin && existingName.isNotEmpty && Directory('${ours.path}${Platform.pathSeparator}$existingName').existsSync()) {
      final choice = await promptDuplicateSkillChoice(context, existingName);
      if (choice == DuplicateSkillChoice.cancel || !mounted) return;
      replaceExisting = choice == DuplicateSkillChoice.replace;
      keepBoth = choice == DuplicateSkillChoice.keepBoth;
    }

    _jobs[entry.id]?.notifier.dispose();
    final job = _CardJob();
    final effective = (entry.fingerprint == null || entry.fingerprint!.isEmpty)
        ? (_lookedDetails[entry.id] ?? entry)
        : entry;
    setState(() {
      _jobs[entry.id] = job;
      _error = null;
    });
    try {
      final added = await ref.read(storeActionsProvider).install(
        effective,
        replaceExisting: replaceExisting,
        keepBoth: keepBoth,
        onStep: (s) {
          if (!mounted || !job.notifier.value.active) return;
          if (s == 'Downloading…') {
            job.downloadStartMs ??= DateTime.now().millisecondsSinceEpoch;
            final prev = job.notifier.value;
            job.notifier.value = _CardJobState(
              step: s,
              received: prev.received,
              total: prev.total,
              bytesPerSecond: prev.bytesPerSecond,
              filesDone: prev.filesDone,
              filesTotal: prev.filesTotal,
            );
          } else {
            job.downloadStartMs = null;
            job.notifier.value = _CardJobState(step: s);
          }
        },
        onProgress: (received, total) {
          if (!mounted || !job.notifier.value.active) return;
          final prev = job.notifier.value;
          job.notifier.value = _CardJobState(
            step: prev.step,
            received: received,
            total: total,
            bytesPerSecond: job.rateFor(received),
            filesDone: prev.filesDone,
            filesTotal: prev.filesTotal,
          );
        },
        onFiles: (done, totalFiles) {
          if (!mounted || !job.notifier.value.active) return;
          final prev = job.notifier.value;
          job.notifier.value = _CardJobState(
            step: prev.step,
            received: prev.received,
            total: prev.total,
            bytesPerSecond: prev.bytesPerSecond,
            filesDone: done,
            filesTotal: totalFiles,
          );
        },
        isCancelled: () => job.cancelled,
      );
      if (!mounted) return;
      setState(() => _jobs.remove(entry.id)?.notifier.dispose());
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Installed "$added".')));
    } on DownloadCancelled {
      if (mounted) {
        job.notifier.value = const _CardJobState(step: '', error: 'Cancelled.', active: false);
      }
    } catch (e) {
      if (mounted) {
        job.notifier.value = _CardJobState(step: '', error: "Couldn't install: $e", active: false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    // Keep page 1 warm while browsing Store tabs without pinning stale search queries.
    ref.watch(storePagesProvider(''));
    final pages = _tab == 1 ? ref.watch(storePagesProvider(_search)) : null;
    return NotificationListener<ScrollNotification>(
      onNotification: (n) {
        if (_tab == 1 && n.metrics.extentAfter < 1200) {
          ref.read(storePagesProvider(_search).notifier).more();
        }
        return false;
      },
      child: CustomScrollView(
        controller: _scroll,
        slivers: [
          SliverPadding(
            // The window's top row is above, so little room is needed here.
            padding: const EdgeInsets.fromLTRB(40, 4, 40, 0),
            sliver: SliverToBoxAdapter(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('Store', style: TextStyle(fontSize: FontSizes.page, fontWeight: FontWeight.w500, color: c.text)),
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      Expanded(
                        child: Wrap(
                          spacing: 8,
                          runSpacing: 6,
                          children: [
                            for (final (i, label) in const [(0, 'Models'), (1, 'Skills'), (2, 'Installed')])
                              OptionPill(
                                key: Key('store-tab-${label.toLowerCase()}'),
                                label: label,
                                chosen: _tab == i,
                                onTap: () => _selectTab(i),
                              ),
                          ],
                        ),
                      ),
                      AppButton(
                        key: const Key('store-refresh'),
                        label: 'Refresh',
                        dense: true,
                        onTap: _refresh,
                      ),
                    ],
                  ),
                  if (_error != null) ...[
                    const SizedBox(height: 10),
                    Text(_error!, key: const Key('store-error'), style: TextStyle(fontSize: FontSizes.ui, color: c.danger)),
                  ],
                  const SizedBox(height: 16),
                  if (_tab == 0) _modelsView(context),
                  if (_tab == 1) _toolsHeader(context, pages!),
                  if (_tab == 2) _installedView(context),
                ],
              ),
            ),
          ),
          if (pages != null) ..._toolsSlivers(context, pages),
          const SliverToBoxAdapter(child: SizedBox(height: 40)),
        ],
      ),
    );
  }

  Widget _modelsView(BuildContext context) {
    final c = context.colors;
    final catalogState = ref.watch(catalogProvider);
    final catalog = catalogState.value ?? const <CatalogModel>[];
    final offline = catalogState.hasError;
    final labs = <String, List<CatalogModel>>{};
    for (final m in catalog) {
      labs.putIfAbsent(m.lab, () => []).add(m);
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          offline
              ? modelsOfflineText
              : catalog.isEmpty
              ? 'The model catalog is empty for now.'
              : 'Selected models, ready to run on your computer.',
          style: TextStyle(fontSize: FontSizes.body, color: c.textSecondary),
        ),
        if (offline) ...[
          const SizedBox(height: 8),
          AppButton(
            key: const Key('models-retry'),
            label: 'Try again',
            dense: true,
            onTap: () => ref.invalidate(catalogProvider),
          ),
        ],
        for (final lab in labs.entries) ...[
          Padding(
            padding: const EdgeInsets.fromLTRB(2, 28, 0, 10),
            child: Text(lab.key, style: TextStyle(fontSize: FontSizes.ui, color: c.textMuted)),
          ),
          Wrap(
            spacing: 14,
            runSpacing: 14,
            children: [for (final m in lab.value) _ModelCard(key: Key('model-card-${m.id}'), model: m)],
          ),
        ],
      ],
    );
  }

  Widget _toolsHeader(BuildContext context, StorePages pages) {
    final c = context.colors;
    final countLabel = pages.total != null && _search.isNotEmpty
        ? '${pages.total} ${pages.total == 1 ? 'skill' : 'skills'}'
        : null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Wrap(
          spacing: 12,
          runSpacing: 10,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            SizedBox(
              width: 380,
              child: TextField(
                key: const Key('store-search'),
                controller: _query,
                decoration: InputDecoration(
                  labelText: 'Search skills',
                  isDense: true,
                  suffixIcon: pages.loading && pages.items.isNotEmpty
                      ? const Padding(
                          padding: EdgeInsets.all(10),
                          child: SizedBox.square(dimension: 14, child: CircularProgressIndicator(strokeWidth: 2)),
                        )
                      : _query.text.isNotEmpty
                      ? IconButton(
                          icon: const Icon(Icons.close, size: 16),
                          tooltip: 'Clear search',
                          onPressed: () {
                            _searchTimer?.cancel();
                            _query.clear();
                            setState(() => _search = '');
                            _resetScroll();
                          },
                        )
                      : null,
                ),
                onChanged: (v) {
                  setState(() {});
                  _searchTimer?.cancel();
                  _searchTimer = Timer(const Duration(milliseconds: 250), () {
                    if (!mounted) return;
                    setState(() => _search = v.trim());
                    _resetScroll();
                  });
                },
              ),
            ),
            if (countLabel != null && pages.error == null)
              Text(
                countLabel,
                key: const Key('store-result-count'),
                style: TextStyle(fontSize: FontSizes.ui, color: c.textMuted),
              ),
          ],
        ),
        const SizedBox(height: 16),
      ],
    );
  }

  List<Widget> _toolsSlivers(BuildContext context, StorePages pages) {
    final c = context.colors;
    final things = ref.watch(installedThingsProvider).value ?? const <InstalledThing>[];
    final standing = ref.watch(installedStandingProvider).value ?? const {};
    final installedById = {for (final t in things) if (t.storeId != null) t.storeId!: t};
    Widget line(Widget child) => SliverPadding(
      padding: const EdgeInsets.symmetric(horizontal: 40),
      sliver: SliverToBoxAdapter(child: child),
    );
    if (pages.items.isEmpty) {
      if (pages.error != null) {
        return [
          line(
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(storeUnreachableText, key: const Key('store-unreachable'), style: TextStyle(fontSize: FontSizes.body, color: c.textSecondary)),
                const SizedBox(height: 8),
                AppButton(
                  key: const Key('store-retry'),
                  label: 'Try again',
                  dense: true,
                  onTap: () => ref.invalidate(storePagesProvider(_search)),
                ),
              ],
            ),
          ),
        ];
      }
      if (pages.loading) {
        return [
          SliverPadding(
            padding: const EdgeInsets.symmetric(horizontal: 40),
            sliver: SliverToBoxAdapter(
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final cols = (constraints.maxWidth / 340).floor().clamp(1, 3);
                  final width = (constraints.maxWidth - (cols - 1) * 14) / cols;
                  return Wrap(
                    spacing: 14,
                    runSpacing: 14,
                    children: [for (var i = 0; i < cols * 2; i++) _SkeletonCard(width: width)],
                  );
                },
              ),
            ),
          ),
        ];
      }
      return [
        line(
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                _search.isNotEmpty ? 'No skills match "$_search".' : 'Nothing here yet.',
                style: TextStyle(fontSize: FontSizes.body, color: c.textSecondary),
              ),
              if (_search.isNotEmpty) ...[
                const SizedBox(height: 8),
                AppButton(
                  label: 'Clear search',
                  dense: true,
                  onTap: () {
                    _searchTimer?.cancel();
                    _query.clear();
                    setState(() => _search = '');
                  },
                ),
              ],
            ],
          ),
        ),
      ];
    }

    return [
      SliverPadding(
        padding: const EdgeInsets.symmetric(horizontal: 40),
        sliver: SliverLayoutBuilder(
          builder: (context, constraints) {
            final cols = (constraints.crossAxisExtent / 340).floor().clamp(1, 3);
            final rows = (pages.items.length + cols - 1) ~/ cols;
            return SliverList.builder(
              itemCount: rows,
              itemBuilder: (context, row) {
                final start = row * cols;
                return Padding(
                  padding: EdgeInsets.only(bottom: row == rows - 1 ? 0 : 14),
                  child: IntrinsicHeight(
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        for (var col = 0; col < cols; col++) ...[
                          if (col > 0) const SizedBox(width: 14),
                          if (start + col < pages.items.length)
                            Expanded(
                              child: _cardFor(pages.items[start + col], installedById, standing),
                            )
                          else
                            const Expanded(child: SizedBox()),
                        ],
                      ],
                    ),
                  ),
                );
              },
            );
          },
        ),
      ),
      if (pages.error != null)
        line(
          Padding(
            padding: const EdgeInsets.only(top: 16),
            child: Row(
              children: [
                Text('Could not load more skills.', style: TextStyle(fontSize: FontSizes.ui, color: c.danger)),
                const SizedBox(width: 8),
                AppButton(
                  key: const Key('store-more-retry'),
                  label: 'Try again',
                  dense: true,
                  onTap: () => ref.read(storePagesProvider(_search).notifier).more(),
                ),
              ],
            ),
          ),
        )
      else if (pages.loading)
        SliverPadding(
          padding: const EdgeInsets.fromLTRB(40, 14, 40, 0),
          sliver: SliverToBoxAdapter(
            child: LayoutBuilder(
              builder: (context, constraints) {
                final cols = (constraints.maxWidth / 340).floor().clamp(1, 3);
                final width = (constraints.maxWidth - (cols - 1) * 14) / cols;
                return Wrap(
                  spacing: 14,
                  runSpacing: 14,
                  children: [for (var i = 0; i < cols; i++) _SkeletonCard(width: width)],
                );
              },
            ),
          ),
        ),
    ];
  }

  Future<void> _showDetails(StoreEntry e, {InstalledThing? installed, StoreStanding? standing, StoreEntry? standingEntry}) async {
    SkillCommand? command;
    String? preview;
    String? compatibility;
    if (installed != null) {
      final skills = ref.read(installedSkillsProvider).value ?? const <SkillCommand>[];
      command = skills.where((s) => File(s.skillPath).parent.path == installed.key).firstOrNull;
      try {
        final md = File('${installed.key}${Platform.pathSeparator}SKILL.md');
        if (md.existsSync()) {
          final lines = md.readAsLinesSync();
          final head = lines.take(40).join('\n');
          compatibility = skillCompatibilityOf(head);
          preview = head;
          if (lines.length > 40) preview = '$preview\n…';
        }
      } on Object {
        preview = null;
      }
    }
    if (!mounted) return;
    final cached = _lookedDetails[e.id];
    var looked = cached;
    String resolveDate() => formatSkillDate(
      e.version.isNotEmpty
          ? e.version
          : (installed != null && installed.date.isNotEmpty)
          ? installed.date
          : (standingEntry != null && standingEntry.version.isNotEmpty)
          ? standingEntry.version
          : looked?.version,
    );
    var lookingUp = resolveDate().isEmpty && e.id.startsWith('skills.sh:');
    var startedLookup = false;
    final repoUrl = e.repo.isNotEmpty ? e.repo : e.source;
    final canOpenRepo = repoUrl.startsWith('https://') || repoUrl.startsWith('http://');

    await showDialog<void>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setDialog) {
          if (lookingUp && !startedLookup) {
            startedLookup = true;
            unawaited(
              lookUpStore(ref.read(storeUrlProvider), [e.id], fast: true).then(
                (result) {
                  final found = result.entries[e.id];
                  if (found != null) _lookedDetails[e.id] = found;
                  if (context.mounted) {
                    setDialog(() {
                      looked = found;
                      lookingUp = false;
                    });
                  }
                },
                onError: (_) {
                  if (context.mounted) setDialog(() => lookingUp = false);
                },
              ),
            );
          }
          final c = context.colors;
          final dateText = resolveDate();
          Future<void> addKeyFor(String keyName) async {
            final saved = await showAddKeyDialog(context, ref, suggestedName: keyName);
            if (!saved || !context.mounted) return;
            ref.invalidate(installedSkillsProvider);
            try {
              final skills = await ref.read(installedSkillsProvider.future);
              final folder = installed?.key;
              final updated = folder == null
                  ? null
                  : skills.where((s) => File(s.skillPath).parent.path == folder).firstOrNull;
              if (context.mounted) setDialog(() => command = updated ?? command);
            } catch (_) {
              if (context.mounted) setDialog(() {});
            }
          }
          final platform = Platform.isWindows ? 'windows' : Platform.isMacOS ? 'macos' : 'linux';
          final cmd = command;
          return AlertDialog(
            constraints: const BoxConstraints(maxWidth: 520),
            title: Text(e.name),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    e.description.isNotEmpty ? cleanSkillDescription(e.description) : 'No description',
                    style: TextStyle(
                      fontSize: FontSizes.body,
                      height: 1.4,
                      color: e.description.isNotEmpty ? c.text : c.textMuted,
                    ),
                  ),
                  const SizedBox(height: 12),
                  if (e.author.isNotEmpty) _detailLine('Made by', e.author),
                  if (dateText.isNotEmpty)
                    _detailLine('Last updated', dateText)
                  else if (lookingUp)
                    _detailLine('Last updated', 'Checking…'),
                  if (e.license.isNotEmpty) _detailLine('Licence', e.license),
                  if (canOpenRepo)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 4),
                      child: InkWell(
                        onTap: () => openTargetForTap(repoUrl),
                        child: Text.rich(
                          TextSpan(
                            children: [
                              TextSpan(text: 'Source: ', style: TextStyle(fontSize: FontSizes.ui, color: c.textMuted)),
                              TextSpan(
                                text: repoUrl,
                                style: TextStyle(
                                  height: 1.4,
                                  color: c.text,
                                  decoration: TextDecoration.underline,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    )
                  else
                    _detailLine('Source', repoUrl),
                  if (standing == StoreStanding.edited) _detailLine('Updates', skillsEditedText),
                  if (compatibility != null && compatibility.trim().isNotEmpty)
                    _detailLine(
                      'Compatibility',
                      skillCompatibilityAllows(compatibility, platform)
                          ? compatibility
                          : '$compatibility — not for this system',
                    ),
                  if (cmd != null) ...[
                    if (cmd.disableModelInvocation) ...[
                      const SizedBox(height: 6),
                      _Fact(skillsTypeOnlyText),
                    ],
                    Consumer(
                      builder: (context, watchRef, _) {
                        final folder = installed!.key;
                        final live = watchRef.watch(installedSkillsProvider).value;
                        final liveCmd = live
                                ?.where((s) => File(s.skillPath).parent.path == folder)
                                .firstOrNull ??
                            cmd;
                        final installing = watchRef.watch(skillInstallingProvider).contains(skillFolderKey(folder));
                        final needs = skillNeedsDisplay(liveCmd, installing: installing);
                        if (needs.isEmpty) return const SizedBox.shrink();
                        return Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const SizedBox(height: 6),
                            _detailLine('Needs', skillsNeedsValue(liveCmd, installing: installing)),
                            for (final keyName in liveCmd.needsMissingKeys)
                              Padding(
                                padding: const EdgeInsets.only(top: 4),
                                child: AppButton(
                                  key: Key('store-add-key-$keyName'),
                                  label: 'Add key',
                                  dense: true,
                                  onTap: () => addKeyFor(keyName),
                                ),
                              ),
                          ],
                        );
                      },
                    ),
                    const SizedBox(height: 6),
                    _detailLine('Installed at', installed!.key),
                  ],
                  if (preview != null && preview.isNotEmpty) ...[
                    const SizedBox(height: 12),
                    Text('SKILL.md preview', style: TextStyle(fontSize: FontSizes.ui, fontWeight: FontWeight.w500, color: c.text)),
                    const SizedBox(height: 4),
                    Container(
                      width: double.infinity,
                      constraints: const BoxConstraints(maxHeight: 200),
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        border: Border.all(color: c.border),
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: SingleChildScrollView(
                        child: SelectableText(
                          preview,
                          style: TextStyle(fontSize: FontSizes.small, fontFamily: 'monospace', height: 1.35, color: c.textSecondary),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
            actions: [
              if (installed != null)
                AppButton(
                  label: skillsOpenFolderLabel,
                  dense: true,
                  onTap: () => openTargetForTap(installed.key),
                ),
              AppButton(key: const Key('store-details-close'), label: 'Close', dense: true, onTap: () => Navigator.pop(context)),
            ],
          );
        },
      ),
    );
  }

  Widget _cardFor(
    StoreEntry e,
    Map<String, InstalledThing> installedById,
    Map<String, ({StoreStanding standing, StoreEntry? entry})> standing,
  ) {
    final st = standing[e.id];
    return _StoreCard(
      entry: e,
      installed: installedById[e.id],
      standing: st?.standing,
      standingVersion: st?.entry?.version ?? '',
      jobNotifier: _jobs[e.id]?.notifier,
      onInstall: () => _install(e),
      onCancel: () {
        final job = _jobs[e.id];
        if (job != null) job.cancelled = true;
      },
      onDetails: () => _showDetails(e, installed: installedById[e.id], standing: st?.standing, standingEntry: st?.entry),
    );
  }

  Widget _detailLine(String label, String value) {
    final c = context.colors;
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Text.rich(
        TextSpan(
          children: [
            TextSpan(text: '$label: ', style: TextStyle(fontSize: FontSizes.ui, color: c.textMuted)),
            TextSpan(text: value, style: TextStyle(height: 1.4, color: c.textSecondary)),
          ],
        ),
      ),
    );
  }

  // ---- Installed ------------------------------------------------------------------------------------------------

  Widget _installedView(BuildContext context) {
    return SkillsSection(
      storeMode: true,
      onBrowseStore: () => _selectTab(1),
    );
  }
}

class _SkeletonCard extends StatelessWidget {
  const _SkeletonCard({required this.width});

  final double width;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Container(
      width: width,
      height: 148,
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        border: Border.all(color: c.border),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(width: 140, height: 14, decoration: BoxDecoration(color: c.border, borderRadius: BorderRadius.circular(4))),
          const SizedBox(height: 12),
          Container(width: double.infinity, height: 10, decoration: BoxDecoration(color: c.border.withValues(alpha: 0.6), borderRadius: BorderRadius.circular(4))),
          const SizedBox(height: 6),
          Container(width: 180, height: 10, decoration: BoxDecoration(color: c.border.withValues(alpha: 0.6), borderRadius: BorderRadius.circular(4))),
          const Spacer(),
          Container(width: 72, height: 24, decoration: BoxDecoration(color: c.border.withValues(alpha: 0.5), borderRadius: BorderRadius.circular(6))),
        ],
      ),
    );
  }
}

class _StoreCard extends StatelessWidget {
  const _StoreCard({
    required this.entry,
    required this.installed,
    required this.standing,
    this.standingVersion = '',
    required this.jobNotifier,
    required this.onInstall,
    required this.onCancel,
    required this.onDetails,
  });

  final StoreEntry entry;
  final InstalledThing? installed;
  final StoreStanding? standing;
  final String standingVersion;
  final ValueNotifier<_CardJobState>? jobNotifier;
  final VoidCallback onInstall;
  final VoidCallback onCancel;
  final VoidCallback onDetails;

  static String _count(int n) => n >= 1000000
      ? '${(n / 1000000).toStringAsFixed(1)}M'
      : n >= 1000
      ? '${(n / 1000).toStringAsFixed(1)}K'
      : '$n';

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final popularity = entry.popularity;
    final inst = installed;
    final isInstalled = inst != null;
    final updateAvailable = isInstalled && standing == StoreStanding.newer;
    final rawDate = (inst != null && inst.date.isNotEmpty) ? inst.date : standingVersion;
    final installedDate = formatSkillDate(rawDate);

    Widget buildBody(_CardJobState? job) {
      final isBusy = job?.active == true;
      return Container(
        constraints: const BoxConstraints(minHeight: 162),
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          border: Border.all(color: c.border),
          borderRadius: BorderRadius.circular(12),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Tooltip(
              message: entry.name,
              child: InkWell(
                onTap: onDetails,
                child: Text(
                  entry.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: FontSizes.title, fontWeight: FontWeight.w500, color: c.text),
                ),
              ),
            ),
            const SizedBox(height: 6),
            Tooltip(
              message: cleanSkillDescription(entry.description),
              child: Text(
                entry.description.isNotEmpty ? cleanSkillDescription(entry.description) : 'No description',
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: FontSizes.ui,
                  height: 1.4,
                  color: entry.description.isNotEmpty ? c.textSecondary : c.textMuted,
                ),
              ),
            ),
            if (popularity != null || (isInstalled && (standing == StoreStanding.edited || updateAvailable || installedDate.isNotEmpty))) ...[
              const SizedBox(height: 10),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  if (popularity != null) _Fact('${_count(popularity)} installs'),
                  if (isInstalled && standing == StoreStanding.edited) const _Fact('Edited'),
                  if (updateAvailable) const _Fact('Update available'),
                  if (isInstalled && installedDate.isNotEmpty) _Fact(installedDate),
                ],
              ),
            ],
            if (isBusy) ...[
              const SizedBox(height: 10),
              LinearProgressIndicator(
                value: job!.fraction,
                minHeight: 4,
                borderRadius: BorderRadius.circular(2),
                color: c.text,
                backgroundColor: c.switchTrack,
              ),
              const SizedBox(height: 4),
              Text(job.statusText(), style: TextStyle(fontSize: FontSizes.small, color: c.textSecondary)),
            ] else if (job?.error != null) ...[
              const SizedBox(height: 8),
              Text(job!.error!, style: TextStyle(fontSize: FontSizes.small, color: c.danger)),
            ],
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                if (isBusy)
                  AppButton(label: 'Cancel', dense: true, onTap: onCancel)
                else if (isInstalled)
                  Text('Installed', key: Key('store-installed-${entry.id}'), style: TextStyle(fontSize: FontSizes.ui, color: c.textMuted))
                else
                  AppButton(
                    key: Key('store-install-${entry.id}'),
                    label: job?.error != null ? 'Retry' : 'Install',
                    dense: true,
                    onTap: onInstall,
                  ),
                AppButton(key: Key('store-details-${entry.id}'), label: 'Details', dense: true, onTap: onDetails),
              ],
            ),
          ],
        ),
      );
    }

    if (jobNotifier == null) return buildBody(null);
    return ValueListenableBuilder<_CardJobState>(
      valueListenable: jobNotifier!,
      builder: (_, job, _) => buildBody(job),
    );
  }
}

class _ModelCard extends StatelessWidget {
  const _ModelCard({super.key, required this.model});

  final CatalogModel model;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Container(
      // (wide enough for Downloaded, Tune and Delete on one line)
      width: 420,
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        border: Border.all(color: c.border),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(model.name, style: TextStyle(fontSize: FontSizes.title, fontWeight: FontWeight.w500, color: c.text)),
          const SizedBox(height: 10),
          Wrap(spacing: 6, runSpacing: 6, children: [
            _Fact('${model.parameters} parameters'),
            _Fact('${model.activeParameters} active'),
          ]),
          const SizedBox(height: 12),
          for (final f in model.files) _FileRow(file: f, model: model),
          Fold(title: 'Details', child: _Details(model: model)),
        ],
      ),
    );
  }
}

/// The labelled lines under a card's drop-down, in the order the Store lists them.
class _Details extends StatelessWidget {
  const _Details({required this.model});

  final CatalogModel model;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final lines = [
      ('Made by', model.madeBy),
      ('Country', model.country),
      ('Released', model.released),
      ('Type', model.type),
      ('Thinking', _thinkingLine(model)),
      ('Input', model.input),
      ('Output', model.output),
      ('Max context', model.maxContext),
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (final (label, value) in lines)
          Padding(
            padding: const EdgeInsets.only(bottom: 4),
            child: Text.rich(
              TextSpan(
                children: [
                  TextSpan(text: '$label: ', style: TextStyle(fontSize: FontSizes.ui, color: c.textMuted)),
                  TextSpan(text: value, style: TextStyle(fontSize: FontSizes.ui, color: c.textSecondary)),
                ],
              ),
            ),
          ),
      ],
    );
  }
}

String _thinkingLine(CatalogModel model) => switch (model.thinking) {
  ModelThinking.optional when model.thinkingLevels.isNotEmpty =>
    'Off, ${model.thinkingLevels.map(thinkingLabel).join(', ')}',
  ModelThinking.optional => 'Can be toggled on or off',
  ModelThinking.always => 'Always on',
  ModelThinking.none => 'None',
};

class _Fact extends StatelessWidget {
  const _Fact(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(color: c.switchTrack, borderRadius: BorderRadius.circular(6)),
      child: Text(text, style: TextStyle(fontSize: FontSizes.small, color: c.textSecondary)),
    );
  }
}

/// One downloadable file: quantization, size, and Download / its download's progress, speed and time left, with
/// Pause / Resume / Cancel / Checking / Tuning for your PC / Downloaded + Tune + Delete.
class _FileRow extends ConsumerWidget {
  const _FileRow({required this.file, required this.model});

  final ModelFile file;
  final CatalogModel model;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.colors;
    final downloaded = ref.watch(libraryProvider.select((l) => l.downloaded.contains(file.id)));
    final status = ref.watch(libraryProvider.select((l) => l.downloads[file.id]));
    final removing = ref.watch(libraryProvider.select((l) => l.removing.contains(file.id)));
    final removeFailed = ref.watch(libraryProvider.select((l) => l.removeFailed[file.id]));
    final folders = ref.watch(foldersProvider);
    final notifier = ref.read(libraryProvider.notifier);
    // Delete only removes what is in the models folder; a model read from another folder stays the user's.
    final deletable = file.repo == null || folders.folderWith(file.parts) == folders.models;
    final tune = ref.watch(
      tuningRunsProvider.select(
        (t) => (
          now: t.tuning == file.id,
          waiting: t.waiting.contains(file.id),
          preparing: t.preparing == file.id,
          busy: t.busy.contains(file.id),
        ),
      ),
    );
    final tunable = ref.watch(backendProvider) is TuneControl;
    // (Tune waits while the engine reads a prompt or writes a reply.)
    final engineBusy =
        ref.watch(chatsProvider.select((s) => s.replyingId != null)) ||
        ref.watch(benchmarkProvider.select((s) => s.running));
    final tuning = downloaded && (tune.now || tune.waiting || tune.preparing);

    final List<Widget> actions;
    if (removing) {
      actions = [
        Text('Removing...', key: Key('removing-${file.id}'), style: TextStyle(fontSize: FontSizes.ui, color: c.textMuted)),
      ];
    } else if (tuning) {
      actions = const [];
    } else if (downloaded) {
      actions = [
        const Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.check, size: 16, color: Color(0xFF1D9E75)),
            SizedBox(width: 4),
            Text('Downloaded', style: TextStyle(fontSize: FontSizes.ui, color: Color(0xFF1D9E75))),
          ],
        ),
        if (tunable)
          _TextAction(
            key: Key('tune-again-${file.id}'),
            label: 'Tune',
            onTap: engineBusy ? null : () => ref.read(tuningRunsProvider.notifier).tuneAgain(file),
          ),
        if (deletable)
          _DeleteAction(
            file: file,
            onTap: () async {
              if (await _confirmDelete(context, model.name, file.sizeBytes) == true) await notifier.delete(file);
            },
          ),
      ];
    } else if (status == null &&
        modelNeedsUpdate(model, app: appVersion, engine: installedEngine(folders.engine)?.version)) {
      // a model this app or its engine can't run yet: the update comes first
      actions = [
        Text('Needs an update', key: Key('needs-update-${file.id}'), style: TextStyle(fontSize: FontSizes.ui, color: c.textMuted)),
        const SizedBox(width: 8),
        AppButton(
          key: Key('update-for-${file.id}'),
          label: 'Update',
          dense: true,
          onTap: () => showDialog<void>(context: context, barrierDismissible: false, builder: (_) => const UpdatePage()),
        ),
      ];
    } else if (status == null) {
      actions = [AppButton(label: 'Download', icon: Icons.download, dense: true, onTap: () => notifier.download(file))];
    } else {
      actions = [
        switch (status.phase) {
          DownloadPhase.downloading => _TextAction(label: 'Pause', onTap: () => notifier.pause(file.id)),
          DownloadPhase.paused => _TextAction(label: 'Resume', onTap: () => notifier.download(file)),
          DownloadPhase.failed => _TextAction(
            label: status.broken ? 'Download again' : 'Resume',
            onTap: () => notifier.download(file),
          ),
          DownloadPhase.queued || DownloadPhase.checking => const SizedBox.shrink(),
        },
        if (status.phase != DownloadPhase.checking) ...[
          const SizedBox(width: 6),
          _TextAction(label: 'Cancel', onTap: () => notifier.cancel(file.id)),
        ],
      ];
    }

    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text(
                file.quantization,
                style: TextStyle(fontSize: FontSizes.body, fontWeight: FontWeight.w500, color: c.text),
              ),
              const SizedBox(width: 8),
              Text('${(file.sizeBytes / 1e9).round()} GB', style: TextStyle(fontSize: FontSizes.ui, color: c.textMuted)),
              const SizedBox(width: 8),
              // (The buttons go on a second line when a long quantization name leaves no room.)
              Expanded(
                child: Wrap(
                  alignment: WrapAlignment.end,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  spacing: downloaded ? 8 : 0,
                  runSpacing: 4,
                  children: actions,
                ),
              ),
            ],
          ),
          if (tuning) ...[
            const SizedBox(height: 8),
            if (tune.now || tune.preparing)
              LinearProgressIndicator(
                minHeight: 5,
                borderRadius: BorderRadius.circular(3),
                color: c.text,
                backgroundColor: c.switchTrack,
              ),
            const SizedBox(height: 4),
            Text(
              tune.preparing
                  ? 'Preparing...'
                  : tune.now
                  ? 'Tuning for your PC...'
                  : 'Tuning for your PC when the engine is free...',
              key: Key('tune-status-${file.id}'),
              style: TextStyle(fontSize: FontSizes.small, color: c.textSecondary),
            ),
          ] else if (downloaded && tune.busy) ...[
            const SizedBox(height: 4),
            Text(
              'Tuned while the PC was busy. Tune again when it\'s free for the best speed.',
              key: Key('tune-status-${file.id}'),
              style: TextStyle(fontSize: FontSizes.small, color: c.danger),
            ),
          ],
          if (removeFailed != null && downloaded) ...[
            const SizedBox(height: 4),
            Text(
              'Could not delete it: $removeFailed',
              key: Key('remove-failed-${file.id}'),
              style: TextStyle(fontSize: FontSizes.small, color: c.danger),
            ),
          ],
          if (status != null && !downloaded && !removing) ...[
            const SizedBox(height: 8),
            if (status.phase != DownloadPhase.failed && status.phase != DownloadPhase.queued)
              LinearProgressIndicator(
                value: status.phase == DownloadPhase.checking ? null : status.fraction,
                minHeight: 5,
                borderRadius: BorderRadius.circular(3),
                color: c.text,
                backgroundColor: c.switchTrack,
              ),
            const SizedBox(height: 4),
            Text(
              _statusLine(status),
              key: Key('download-status-${file.id}'),
              style: TextStyle(fontSize: FontSizes.small, color: c.textSecondary),
            ),
          ],
        ],
      ),
    );
  }
}

/// What a download's line says under its row.
String _statusLine(DownloadStatus s) {
  final percent = '${(s.fraction * 100).floor()} %';
  switch (s.phase) {
    case DownloadPhase.queued:
      return 'Queued';
    case DownloadPhase.checking:
      return 'Checking...';
    case DownloadPhase.paused:
      return 'Paused · $percent';
    case DownloadPhase.failed:
      return s.message ?? 'The download stopped.';
    case DownloadPhase.downloading:
      final speed = s.bytesPerSecond, left = s.timeLeft;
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

/// "Delete (the model)?" with Cancel (chosen when it opens) and Delete.
Future<bool?> _confirmDelete(BuildContext context, String name, int bytes) => showDialog<bool>(
  context: context,
  builder: (context) {
    final c = context.colors;
    return AlertDialog(
      constraints: const BoxConstraints(maxWidth: 400),
      content: Text(
        'Delete $name? Its ${(bytes / 1e9).round()} GB will have to be downloaded again to use it.',
        style: TextStyle(fontSize: FontSizes.title, height: 1.5, color: c.text),
      ),
      actionsPadding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
      actions: [
        AppButton(label: 'Cancel', autofocus: true, ringAlways: true, onTap: () => Navigator.pop(context, false)),
        AppButton(
          key: const Key('delete-model-confirm'),
          label: 'Delete',
          danger: true,
          onTap: () => Navigator.pop(context, true),
        ),
      ],
    );
  },
);

/// Delete, greyed while the engine has the model loaded; its tooltip then says what to stop first.
class _DeleteAction extends ConsumerWidget {
  const _DeleteAction({required this.file, required this.onTap});

  final ModelFile file;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final backend = ref.watch(backendProvider);
    if (backend is! EngineControl) return _TextAction(label: 'Delete', onTap: onTap);
    final hosting = ref.watch(serveProvider.select((s) => s.busy));
    final benchmarking = ref.watch(benchmarkProvider.select((s) => s.running));
    final replying = ref.watch(chatsProvider.select((s) => s.replyingId != null));
    return ValueListenableBuilder<EngineState>(
      valueListenable: listenableOf((backend as EngineControl).engineState),
      builder: (context, engine, _) {
        if (engine.phase == EnginePhase.stopped || engine.modelId != file.id) return _TextAction(label: 'Delete', onTap: onTap);
        return Tooltip(
          message: hosting
              ? 'The model is hosted. Stop hosting first.'
              : benchmarking
              ? 'The model is being benchmarked. Stop the benchmark first.'
              : replying
              ? 'The model is replying. Stop the reply first.'
              : 'The model is loaded. Unload it in a chat first.',
          child: const _TextAction(label: 'Delete', onTap: null),
        );
      },
    );
  }
}

class _TextAction extends StatelessWidget {
  const _TextAction({super.key, required this.label, required this.onTap});

  final String label;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) => AppButton(label: label, dense: true, onTap: onTap);
}
