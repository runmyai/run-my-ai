import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:window_manager/window_manager.dart';

import '../backend/backend.dart';
import '../benchmark/metrics.dart';
import '../engine/commands.dart';
import '../serve_net/gate.dart';
import '../serve_net/hosting.dart';
import '../state/library.dart';
import '../state/profiles.dart';
import '../state/providers.dart';
import '../state/serve.dart';
import '../system/chime.dart';
import '../theme.dart';
import '../window/app_window.dart';
import 'benchmark/fold.dart';
import 'buttons.dart';
import 'select_box.dart';
import 'settings/setting_name.dart';
import 'title_bar.dart';

/// The title bar's Serve button: opens the Serve page, for hosting a model for other programs.
class ServeButton extends ConsumerWidget {
  const ServeButton({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (ref.watch(backendProvider) is! ServeControl) {
      return const SizedBox.shrink();
    }
    return AppButton(
      key: const Key('serve-button'),
      label: 'Serve',
      icon: Icons.dns_outlined,
      dense: true,
      onTap: ref.read(serveProvider.notifier).openPage,
    );
  }
}

/// The whole window while it is open: first the setup (model, context length, port, keys, Host) with Back to the
/// app; while the model loads and while it is hosted, what is hosted, how other programs connect, what it is doing
/// now and the totals since hosting started, with Stop hosting. Nothing else of the app is reachable meanwhile, so
/// nothing can start, stop or swap the engine. When hosting ends, on its own or by Stop hosting, the setup comes back
/// and says why.
class ServePage extends ConsumerWidget {
  const ServePage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.colors;
    final busy = ref.watch(serveProvider.select((s) => s.busy));
    void back() => ref.read(serveProvider.notifier).closePage();
    return Scaffold(
      backgroundColor: c.page,
      body: CallbackShortcuts(
        bindings: {if (!busy) const SingleActivator(LogicalKeyboardKey.escape): back},
        child: Focus(
          autofocus: true,
          child: Column(
            children: [
              WindowDragArea(
                child: SizedBox(
                  height: titleBarHeight,
                  child: Row(
                    children: [const Spacer(), if (!isMacLook) const WindowButtons() else const SizedBox(width: 8)],
                  ),
                ),
              ),
              Expanded(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(40, 12, 40, 40),
                  child: Align(
                    alignment: Alignment.topLeft,
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 640),
                      child: busy ? const _Status() : _Setup(onBack: back),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

TextStyle _titleStyle(AppColors c) => TextStyle(fontSize: FontSizes.page, fontWeight: FontWeight.w500, color: c.text);

/// A device as the page shows it: its address; an IPv6 device is known by its block of addresses, shown without the
/// "/64" and said in words.
String deviceLabel(String address) =>
    address.endsWith('/64') ? '${address.substring(0, address.length - 3)} (and the addresses next to it)' : address;

TextStyle _bodyStyle(AppColors c) => TextStyle(fontSize: FontSizes.body, height: 1.5, color: c.textSecondary);

/// A key as dots with its last 4 signs, so keys can be told apart and New key visibly changes it (the rest is only
/// copied, never shown).
String _dots(String key) => key.length <= 8 ? '•' * 8 : '${'•' * 12}${key.substring(key.length - 4)}';

Widget _copyButton(String key, String value) => AppIconButton(
  key: Key(key),
  size: 28,
  iconSize: 15,
  radius: 6,
  muted: true,
  icon: Icons.copy_outlined,
  tooltip: 'Copy',
  onTap: () => Clipboard.setData(ClipboardData(text: value)),
);

/// A row of choices, one of them chosen.
Widget _choices<T>(String id, T chosen, Map<T, String> labels, void Function(T) onTap) => Wrap(
  spacing: 8,
  runSpacing: 8,
  children: [
    for (final MapEntry(key: value, value: label) in labels.entries)
      OptionPill(
        key: Key('$id-${value is Enum ? value.name : value}'),
        label: label,
        chosen: value == chosen,
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 7),
        onTap: () => onTap(value),
      ),
  ],
);

/// Pick a model, its context length, who can connect, a port and the keys, then Host it.
class _Setup extends ConsumerStatefulWidget {
  const _Setup({required this.onBack});

  final VoidCallback onBack;

  @override
  ConsumerState<_Setup> createState() => _SetupState();
}

class _SetupState extends ConsumerState<_Setup> {
  late final _port = TextEditingController(text: '${_portOf(ref.read(serveProvider))}');
  String? _modelId;
  int? _context;

  /// This PC's home-network addresses, for Manual's forwarding note (read once, when first shown).
  late final _home = ref.read(serveNetProvider).localAddresses();

  static int _portOf(ServeState s) => s.reach == ServeReach.internet ? s.internetPort : s.port;

  @override
  void initState() {
    super.initState();
    if (ref.read(serveProvider).reach == ServeReach.internet) ref.read(serveProvider.notifier).findInternetPort();
  }

  @override
  void dispose() {
    _port.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final error = ref.watch(serveProvider.select((s) => s.error));
    final notice = ref.watch(serveProvider.select((s) => s.notice));
    final reach = ref.watch(serveProvider.select((s) => s.reach));
    final connection = ref.watch(serveProvider.select((s) => s.connection));
    // The box follows the port of the choice (and a free outside door found for Internet).
    ref.listen(serveProvider.select(_portOf), (_, port) {
      if (int.tryParse(_port.text.trim()) != port) _port.text = '$port';
    });
    ref.watch(profilesProvider);
    final files = ref.watch(catalogFilesProvider);
    final downloaded = [for (final id in ref.watch(libraryProvider.select((l) => l.downloaded))) ?files[id]];
    final shown = ref.watch(shownModelProvider);
    final entry =
        downloaded.where((e) => e.file.id == _modelId).firstOrNull ??
        downloaded.where((e) => e.file.id == shown?.file.id).firstOrNull ??
        downloaded.firstOrNull;
    final lengths = entry == null ? const <int>[] : ref.read(profilesProvider.notifier).active(entry.file).lengths;
    final length = lengths.isEmpty
        ? null
        : closestContext(lengths, _context ?? ref.watch(libraryProvider.select((l) => l.contextLength)));
    final port = int.tryParse(_port.text.trim());
    final portProblem = !validPort(port)
        ? 'The port must be a number from 1 to 65535.'
        : reach == ServeReach.network && port! < 1024
        ? 'On your network the port must be 1024 or higher.'
        : reach == ServeReach.internet && port == 80
        ? 'Port 80 is kept for the certificate check. Pick another port.'
        : null;

    InputDecoration decoration() => InputDecoration(
      isDense: true,
      contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(8),
        borderSide: BorderSide(color: c.inputBorder),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(8),
        borderSide: BorderSide(color: c.text.withValues(alpha: 0.35)),
      ),
    );

    Widget row(String label, Widget field) => Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Row(
        children: [
          SizedBox(
            width: 130,
            child: Text(label, style: TextStyle(fontSize: FontSizes.body, color: c.textSecondary)),
          ),
          Expanded(
            child: Align(alignment: Alignment.centerLeft, child: field),
          ),
        ],
      ),
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        AppButton(
          key: const Key('serve-back'),
          label: 'Back',
          icon: Icons.arrow_back_rounded,
          dense: true,
          onTap: widget.onBack,
        ),
        const SizedBox(height: 16),
        Text('Serve a model', key: const Key('serve-title'), style: _titleStyle(c)),
        const SizedBox(height: 8),
        Text(
          'Lets other apps use a model: on this computer, on other devices at home, or over the internet. In any tool '
          'that takes a custom OpenAI-compatible provider, add the address, the model name and the API key shown once '
          'it is hosted. The rest of the app comes back when you stop hosting.',
          style: _bodyStyle(c),
        ),
        const SizedBox(height: 24),
        if (notice != null) ...[
          SelectableText(
            notice,
            key: const Key('serve-notice'),
            style: TextStyle(fontSize: FontSizes.body, height: 1.5, color: c.danger),
          ),
          const SizedBox(height: 16),
        ],
        if (error != null) ...[
          SelectableText(
            error,
            key: const Key('serve-error'),
            style: TextStyle(fontSize: FontSizes.body, height: 1.5, color: c.danger),
          ),
          const SizedBox(height: 16),
        ],
        if (entry == null)
          Text(
            'Download a model from the Store first.',
            key: const Key('serve-no-model'),
            style: TextStyle(fontSize: FontSizes.body, color: c.textMuted),
          )
        else ...[
          row(
            'Model',
            SelectBox<String>(
              id: 'serve-model',
              label: 'Model',
              value: entry.file.id,
              entries: [
                for (final e in downloaded)
                  SelectEntry(id: e.file.id, value: e.file.id, label: '${e.model.name} (${e.file.quantization})'),
              ],
              onChanged: (id) => setState(() => _modelId = id),
              width: 320,
            ),
          ),
          row(
            'Context length',
            SelectBox<int>(
              id: 'serve-context',
              label: 'Context length',
              value: length!,
              entries: [for (final n in lengths) SelectEntry(id: '$n', value: n, label: contextLabel(n))],
              onChanged: (n) => setState(() => _context = n),
              width: 320,
            ),
          ),
          row(
            'Who can connect',
            _choices(
              'serve-reach',
              reach,
              const {ServeReach.thisPc: 'This PC', ServeReach.network: 'Your network', ServeReach.internet: 'Internet'},
              ref.read(serveProvider.notifier).setReach,
            ),
          ),
          if (reach != ServeReach.thisPc)
            Padding(
              padding: const EdgeInsets.only(left: 130, bottom: 16),
              child: reach == ServeReach.network
                  ? Text(
                      networkNote,
                      key: const Key('serve-note'),
                      style: TextStyle(fontSize: FontSizes.ui, height: 1.5, color: c.textSecondary),
                    )
                  : Column(
                      key: const Key('serve-note'),
                      crossAxisAlignment: CrossAxisAlignment.start,
                      spacing: 6,
                      children: [
                        for (final line in internetNote)
                          Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text('•  ', style: TextStyle(fontSize: FontSizes.ui, height: 1.5, color: c.textSecondary)),
                              Expanded(
                                child: Text(line, style: TextStyle(fontSize: FontSizes.ui, height: 1.5, color: c.textSecondary)),
                              ),
                            ],
                          ),
                      ],
                    ),
            ),
          if (reach == ServeReach.internet)
            row(
              'Connection',
              _choices('serve-connection', connection, const {
                ServeConnection.automatic: 'Automatic',
                ServeConnection.ipv4: 'IPv4',
                ServeConnection.ipv6: 'IPv6',
                ServeConnection.manual: 'Manual',
              }, ref.read(serveProvider.notifier).setConnection),
            ),
          row(
            'Port',
            SizedBox(
              width: 120,
              child: TextField(
                key: const Key('serve-port'),
                controller: _port,
                keyboardType: TextInputType.number,
                inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                onChanged: (text) {
                  final n = int.tryParse(text.trim());
                  final serve = ref.read(serveProvider.notifier);
                  if (reach == ServeReach.internet && text.trim().isEmpty) {
                    // Emptied: the port is found by itself again, and shown once found.
                    serve.internetPortAuto().then((_) {
                      if (mounted && _port.text.trim().isEmpty) {
                        setState(() => _port.text = '${ref.read(serveProvider).internetPort}');
                      }
                    });
                  } else if (reach == ServeReach.internet) {
                    serve.internetPortEdited();
                  }
                  if (validPort(n)) reach == ServeReach.internet ? serve.setInternetPort(n!) : serve.setPort(n!);
                  setState(() {});
                },
                style: TextStyle(fontSize: FontSizes.body, color: c.text),
                cursorColor: c.text,
                decoration: decoration(),
              ),
            ),
          ),
          if (portProblem != null)
            Padding(
              padding: const EdgeInsets.only(left: 130, bottom: 12),
              child: Text(
                portProblem,
                key: const Key('serve-port-error'),
                style: TextStyle(fontSize: FontSizes.ui, color: c.danger),
              ),
            ),
          // How the chosen connection works, with this port and this PC's address in it.
          if (reach == ServeReach.internet && portProblem == null)
            Padding(
              padding: const EdgeInsets.only(left: 130, bottom: 12),
              child: FutureBuilder(
                future: _home,
                // Shown at once; Manual names this PC's home address as soon as it has been read.
                builder: (context, home) {
                  final note = connectionNote(connection, port!, home.data ?? const []);
                  final style = TextStyle(fontSize: FontSizes.ui, height: 1.5, color: c.textSecondary);
                  return Column(
                    key: Key('serve-connection-note-${connection.name}'),
                    crossAxisAlignment: CrossAxisAlignment.start,
                    spacing: 6,
                    children: [
                      Text(note.intro, key: const Key('serve-connection-intro'), style: style),
                      for (final point in note.points)
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text('•  ', style: style),
                            Expanded(child: Text(point, style: style)),
                          ],
                        ),
                    ],
                  );
                },
              ),
            ),
          const SizedBox(height: 8),
          Text('Keys', style: TextStyle(fontSize: FontSizes.body, color: c.textSecondary)),
          const SizedBox(height: 8),
          const _Keys(),
        ],
        const SizedBox(height: 16),
        MainButton(
          key: const Key('serve-host'),
          label: 'Host',
          onTap: entry == null || portProblem != null || length == null
              ? null
              : () => ref.read(serveProvider.notifier).host(entry, length),
        ),
      ],
    );
  }
}

/// Everything another app needs to connect, under the names apps use for it (several names where apps differ),
/// each with a copy button, and Copy all for the whole set. The key shown is one of the keys, picked here when there
/// are several.
class _ConnectDetails extends ConsumerStatefulWidget {
  const _ConnectDetails({
    required this.links,
    required this.ipv6,
    required this.model,
    required this.contextLength,
    required this.thinking,
  });

  final List<String> links;
  final bool ipv6;
  final String model;
  final int contextLength;
  final String? thinking;

  @override
  ConsumerState<_ConnectDetails> createState() => _ConnectDetailsState();
}

class _ConnectDetailsState extends ConsumerState<_ConnectDetails> {
  /// The key shown, by id; null: the first one switched on.
  String? _keyId;
  var _copied = false;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final keys = ref.watch(serveProvider.select((s) => s.keys));
    final key =
        keys.where((k) => k.id == _keyId).firstOrNull ?? keys.where((k) => k.on).firstOrNull ?? keys.firstOrNull;
    const labelWidth = 170.0;
    final note = TextStyle(fontSize: FontSizes.ui, height: 1.5, color: c.textMuted);

    Widget row(String id, String label, Widget value, {String? copy}) => Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        children: [
          SizedBox(
            width: labelWidth,
            child: Text(label, style: TextStyle(fontSize: FontSizes.body, color: c.textSecondary)),
          ),
          Expanded(child: value),
          if (copy != null) _copyButton('hosting-copy-$id', copy),
        ],
      ),
    );
    Widget text(String id, String value) => SelectableText(
      value,
      key: Key('hosting-show-$id'),
      style: TextStyle(fontSize: FontSizes.body, color: c.text),
    );
    Widget under(String value, {Key? key}) => Padding(
      padding: const EdgeInsets.only(left: labelWidth, bottom: 4),
      child: Text(value, key: key, style: note),
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        row('api', 'API type', text('api', apiTypes)),
        for (final (i, link) in widget.links.indexed)
          row(
            i == 0 ? 'endpoint' : 'endpoint-$i',
            i == 0 ? 'Base URL / API Host' : '',
            text(i == 0 ? 'endpoint' : 'endpoint-$i', link),
            copy: link,
          ),
        if (widget.links.isNotEmpty) ...[
          if (widget.ipv6) under(ipv6Only),
          under('Apps that ask for the host only: leave out /v1 at the end.', key: const Key('hosting-host-only')),
        ],
        row(
          'key',
          'API key',
          key == null
              ? Text('No key: add one under Keys.', style: TextStyle(fontSize: FontSizes.body, color: c.danger))
              : Row(
                  children: [
                    if (keys.length > 1) ...[
                      SelectBox<String>(
                        id: 'hosting-key-pick',
                        label: 'Key shown',
                        value: key.id,
                        width: 160,
                        entries: [for (final k in keys) SelectEntry(id: k.id, value: k.id, label: k.shownName)],
                        onChanged: (id) => setState(() => _keyId = id),
                      ),
                      const SizedBox(width: 12),
                    ],
                    Flexible(
                      child: Text(
                        '${_dots(key.key)}${key.on ? '' : '  (switched off)'}',
                        key: const Key('hosting-show-key'),
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: FontSizes.body, color: key.on ? c.text : c.textMuted),
                      ),
                    ),
                  ],
                ),
          copy: key?.key,
        ),
        row('model', 'Model ID / Model', text('model', widget.model), copy: widget.model),
        row('context', 'Max context length', text('context', contextTokens(widget.contextLength))),
        if (widget.thinking != null) row('thinking', 'Thinking', Text(widget.thinking!, style: note)),
        const SizedBox(height: 10),
        AppButton(
          key: const Key('hosting-copy-all'),
          icon: _copied ? Icons.check : Icons.copy_outlined,
          label: _copied ? 'Copied' : 'Copy all',
          dense: true,
          onTap: widget.links.isEmpty
              ? null
              : () {
                  Clipboard.setData(
                    ClipboardData(
                      text: connectionText(
                        links: widget.links,
                        key: key?.key,
                        model: widget.model,
                        contextLength: widget.contextLength,
                      ),
                    ),
                  );
                  setState(() => _copied = true);
                  Future<void>.delayed(const Duration(seconds: 2), () {
                    if (mounted) setState(() => _copied = false);
                  });
                },
        ),
      ],
    );
  }
}

/// What is hosted (or loading), how other programs connect, what it does now, the totals, and Stop hosting.
class _Status extends ConsumerWidget {
  const _Status();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.colors;
    final serve = ref.watch(serveProvider);
    final hosted = serve.hosted;
    if (hosted == null) return const SizedBox.shrink();
    final loading = !serve.hosting;
    final stats = ref.watch(hostStatsProvider);
    // A new device asks while the window is behind another one or minimized: the sound, and the window comes up.
    ref.listen(guestsProvider.select((g) => g.approvals.length), (before, now) {
      if (now > (before ?? 0) && !ref.read(windowFocusedProvider)) {
        ref.read(chimeProvider).play();
        () async {
          if (await windowManager.isMinimized()) await windowManager.restore();
          await windowManager.show();
          await windowManager.focus();
        }();
      }
    });
    final model = ref.watch(catalogFilesProvider)[hosted.modelId]?.model;
    final name = model?.name ?? hosted.alias;
    final thinking = model == null ? null : thinkingNote((kind: model.thinking, levels: model.thinkingLevels));

    Widget card(String title, Widget child) => Container(
      width: double.infinity,
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: c.text.withValues(alpha: 0.035),
        border: Border.all(color: c.text.withValues(alpha: 0.08)),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            title,
            style: TextStyle(fontSize: FontSizes.ui, fontWeight: FontWeight.w600, color: c.textSecondary),
          ),
          const SizedBox(height: 12),
          child,
        ],
      ),
    );

    Widget total(String id, String label, int value) => Expanded(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            formatNumber(value.toDouble(), 0),
            key: Key('hosting-total-$id'),
            style: TextStyle(fontSize: FontSizes.page, fontWeight: FontWeight.w600, color: c.text),
          ),
          const SizedBox(height: 2),
          Text(label, style: TextStyle(fontSize: FontSizes.ui, color: c.textMuted)),
        ],
      ),
    );

    final (status, speedLabel) = switch (stats.activity) {
      HostActivity.idle => ('Idle', 'Waiting for a request'),
      HostActivity.reading => ('Reading prompt…', 'prompt speed'),
      HostActivity.writing => ('Writing…', 'writing speed'),
    };
    final active = stats.activity != HostActivity.idle;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          serve.step != null
              ? 'Getting ready to host $name…'
              : loading
              ? 'Loading $name…'
              : '$name is hosted',
          key: const Key('hosting-title'),
          style: _titleStyle(c),
        ),
        const SizedBox(height: 8),
        Text(
          serve.step ??
              (loading
                  ? 'Other apps can connect with the details below once it is loaded.'
                  : '${switch (hosted.reach) {
                          ServeReach.thisPc => 'Other apps on this computer',
                          ServeReach.network => 'Devices on your network',
                          ServeReach.internet => 'Anyone you give the link and the key to',
                        }} can use it as a custom OpenAI-compatible provider with the details below. The rest of the app comes back '
                        'when you stop hosting.'),
          key: const Key('hosting-body'),
          style: _bodyStyle(c),
        ),
        const SizedBox(height: 24),
        // A new device may ask while the model still loads: the front door is open from the start.
        const _Approvals(),
        if (!loading) ...[
          card(
            'Now',
            Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Container(
                  width: 8,
                  height: 8,
                  margin: const EdgeInsets.only(right: 8, bottom: 7),
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: active ? c.text : c.textMuted.withValues(alpha: 0.6),
                  ),
                ),
                Text(
                  status,
                  key: const Key('hosting-status'),
                  style: TextStyle(fontSize: FontSizes.heading, fontWeight: FontWeight.w500, color: c.text),
                ),
                const Spacer(),
                if (active)
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      Text(
                        stats.speed == null ? '–' : '${formatNumber(stats.speed!, 1)} tokens/s',
                        key: const Key('hosting-speed'),
                        style: TextStyle(fontSize: FontSizes.page, fontWeight: FontWeight.w600, color: c.text),
                      ),
                      Text(speedLabel, style: TextStyle(fontSize: FontSizes.ui, color: c.textMuted)),
                    ],
                  )
                else
                  Padding(
                    padding: const EdgeInsets.only(bottom: 2),
                    child: Text(speedLabel, style: TextStyle(fontSize: FontSizes.ui, color: c.textMuted)),
                  ),
              ],
            ),
          ),
          const SizedBox(height: 12),
        ],
        if (serve.step == null)
          card(
            'Connection',
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _ConnectDetails(
                  links: serve.links,
                  ipv6: serve.ipv6Link,
                  model: hosted.alias,
                  contextLength: hosted.contextLength,
                  thinking: thinking,
                ),
                if (serve.netStatus != null) ...[
                  const SizedBox(height: 8),
                  SelectableText(
                    serve.netStatus!.text,
                    key: const Key('hosting-net-status'),
                    style: TextStyle(
                      fontSize: FontSizes.body,
                      height: 1.5,
                      color: serve.netStatus!.fine ? c.textSecondary : c.danger,
                    ),
                  ),
                ],
              ],
            ),
          ),
        const SizedBox(height: 12),
        if (!serve.keys.any((k) => k.on)) ...[
          Text(
            'Every key is switched off, so nobody can connect.',
            key: const Key('hosting-no-key'),
            style: TextStyle(fontSize: FontSizes.body, color: c.danger),
          ),
          const SizedBox(height: 12),
        ],
        card("Who's using it", const _Guests()),
        const SizedBox(height: 12),
        card('Keys', const _Keys()),
        if (!loading) ...[
          const SizedBox(height: 12),
          card(
            'Since hosting started',
            Row(
              children: [
                total('requests', 'Requests served', stats.requests),
                total('generated', 'Tokens generated', stats.generated),
                total('prompt', 'Prompt tokens read', stats.promptRead),
              ],
            ),
          ),
        ],
        const SizedBox(height: 28),
        MainButton(
          key: const Key('hosting-stop'),
          label: 'Stop hosting',
          danger: true,
          onTap: ref.read(serveProvider.notifier).stop,
        ),
      ],
    );
  }
}

const _priorities = {KeyPriority.high: 'High', KeyPriority.normal: 'Normal', KeyPriority.low: 'Low'};

/// The keys other programs connect with, one card each, and Add key. Every change takes effect at once, also while
/// hosting.
class _Keys extends ConsumerWidget {
  const _Keys();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.colors;
    final ids = ref.watch(serveProvider.select((s) => [for (final k in s.keys) k.id].join(' '))).split(' ');
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          'Give each person their own key: you can then switch one off, limit it or replace it without bothering the '
          'others. New key makes the old one stop working at once.',
          style: TextStyle(fontSize: FontSizes.ui, height: 1.5, color: c.textSecondary),
        ),
        const SizedBox(height: 12),
        for (final id in ids)
          Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: _KeyCard(key: ValueKey(id), id: id, last: ids.length == 1),
          ),
        AppButton(
          key: const Key('serve-add-key'),
          label: 'Add key',
          icon: Icons.add,
          dense: true,
          onTap: ref.read(serveProvider.notifier).addKey,
        ),
      ],
    );
  }
}

/// One key: its name, the key (Copy, New key), on or off, Delete, and folded under them whose turn it gets, what
/// happens with new devices, and its limits.
class _KeyCard extends ConsumerStatefulWidget {
  const _KeyCard({super.key, required this.id, required this.last});

  final String id;

  /// The only key left: it cannot be deleted.
  final bool last;

  @override
  ConsumerState<_KeyCard> createState() => _KeyCardState();
}

class _KeyCardState extends ConsumerState<_KeyCard> {
  late final ServeKey _start = _key!;
  late final _name = TextEditingController(text: _start.name);
  late final _perHour = TextEditingController(text: _start.perHour?.toString() ?? '');
  late final _tokens = TextEditingController(text: _start.tokensPerDay?.toString() ?? '');
  late final _waiting = TextEditingController(text: _start.waiting?.toString() ?? '');
  late final _longest = TextEditingController(text: _start.longestReply?.toString() ?? '');

  ServeKey? get _key => ref.read(serveProvider).keys.where((k) => k.id == widget.id).firstOrNull;

  @override
  void dispose() {
    for (final t in [_name, _perHour, _tokens, _waiting, _longest]) {
      t.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final key = ref.watch(serveProvider.select((s) => s.keys.where((k) => k.id == widget.id).firstOrNull));
    if (key == null) return const SizedBox.shrink();
    final serve = ref.read(serveProvider.notifier);
    final id = key.id;
    void edit(ServeKey Function(ServeKey k) change) => serve.editKey(id, change);

    InputDecoration decoration([String? hint]) => InputDecoration(
      isDense: true,
      hintText: hint,
      hintStyle: TextStyle(fontSize: FontSizes.body, color: c.textMuted),
      contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(8),
        borderSide: BorderSide(color: c.inputBorder),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(8),
        borderSide: BorderSide(color: c.text.withValues(alpha: 0.35)),
      ),
    );

    Widget row(String label, Widget field, {String? tip}) {
      final name = Text(label, style: TextStyle(fontSize: FontSizes.ui, color: c.textSecondary));
      return Padding(
        padding: const EdgeInsets.only(bottom: 10),
        child: Row(
          children: [
            SizedBox(
              width: 170,
              child: Align(
                alignment: Alignment.centerLeft,
                child: tip == null ? name : Tooltip(message: tip, waitDuration: descriptionTooltipWait, child: name),
              ),
            ),
            Expanded(
              child: Align(alignment: Alignment.centerLeft, child: field),
            ),
          ],
        ),
      );
    }

    // A limit: a whole number from 1, or empty for none.
    Widget limit(String name, TextEditingController text, ServeKey Function(ServeKey k, int? value) change) => SizedBox(
      width: 140,
      child: TextField(
        key: Key('serve-key-$name-$id'),
        controller: text,
        keyboardType: TextInputType.number,
        inputFormatters: [
          FilteringTextInputFormatter.digitsOnly,
          LengthLimitingTextInputFormatter(9),
          TextInputFormatter.withFunction((before, after) => after.text.startsWith('0') ? before : after),
        ],
        onChanged: (value) => edit((k) => change(k, int.tryParse(value))),
        style: TextStyle(fontSize: FontSizes.body, color: c.text),
        cursorColor: c.text,
        decoration: decoration('No limit'),
      ),
    );

    final summary = [
      '${_priorities[key.priority]} priority',
      key.newDevices == NewDevices.ask ? 'asks about new devices' : 'new devices allowed',
      key.hasLimits ? 'limits set' : 'no limits',
    ].join(' · ');

    return Container(
      key: Key('serve-key-card-$id'),
      padding: const EdgeInsets.fromLTRB(12, 10, 8, 6),
      decoration: BoxDecoration(
        border: Border.all(color: c.text.withValues(alpha: 0.1)),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            spacing: 8,
            children: [
              SizedBox(
                width: 220,
                child: TextField(
                  key: Key('serve-key-name-$id'),
                  controller: _name,
                  onChanged: (name) => edit((k) => k.copyWith(name: name)),
                  style: TextStyle(fontSize: FontSizes.body, color: c.text),
                  cursorColor: c.text,
                  decoration: decoration('Name'),
                ),
              ),
              const Spacer(),
              _choices('serve-key-on-$id', key.on, const {true: 'On', false: 'Off'}, (on) {
                edit((k) => k.copyWith(on: on));
              }),
              AppIconButton(
                key: Key('serve-key-delete-$id'),
                icon: Icons.delete_outline,
                tooltip: widget.last ? 'The last key cannot be deleted' : 'Delete key',
                size: 30,
                iconSize: 17,
                muted: true,
                onTap: widget.last ? null : () => serve.deleteKey(id),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Row(
            spacing: 8,
            children: [
              // Never shown: copied with the button.
              Expanded(
                child: Text(
                  _dots(key.key),
                  key: Key('serve-key-dots-$id'),
                  style: TextStyle(fontSize: FontSizes.body, color: key.on ? c.text : c.textMuted),
                ),
              ),
              _copyButton('serve-copy-key-$id', key.key),
              AppButton(key: Key('serve-new-key-$id'), label: 'New key', dense: true, onTap: () => serve.newKey(id)),
            ],
          ),
          if (!key.on)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                'Switched off: programs using this key are turned away.',
                style: TextStyle(fontSize: FontSizes.ui, color: c.textMuted),
              ),
            ),
          Fold(
            key: Key('serve-key-more-$id'),
            title: 'Priority, new devices and limits',
            hint: summary,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                row(
                  'Priority',
                  _choices('serve-key-priority-$id', key.priority, _priorities, (p) {
                    edit((k) => k.copyWith(priority: p));
                  }),
                ),
                Padding(
                  padding: const EdgeInsets.only(left: 170, bottom: 12),
                  child: Text(
                    'The model answers one request at a time. Waiting requests of a High key go first, then Normal, '
                    'then Low; keys of the same priority take turns.',
                    style: TextStyle(fontSize: FontSizes.ui, height: 1.5, color: c.textMuted),
                  ),
                ),
                row(
                  'New devices',
                  _choices('serve-key-devices-$id', key.newDevices, const {
                    NewDevices.allow: 'Allow',
                    NewDevices.ask: 'Ask me',
                  }, (d) => edit((k) => k.copyWith(newDevices: d))),
                ),
                Padding(
                  padding: const EdgeInsets.only(left: 170, bottom: 12),
                  child: Text(
                    'A device is told by its address (devices sharing one home or office connection count as one). '
                    'With Ask me, the first request from a new device waits up to 2 minutes for your answer here.',
                    style: TextStyle(fontSize: FontSizes.ui, height: 1.5, color: c.textMuted),
                  ),
                ),
                if (key.allowed.isNotEmpty)
                  row(
                    'Always allowed',
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        for (final address in key.allowed)
                          AppButton(
                            key: Key('serve-key-forget-$id-$address'),
                            label: deviceLabel(address),
                            trailingIcon: Icons.close,
                            dense: true,
                            onTap: () => serve.forgetDevice(id, address),
                          ),
                      ],
                    ),
                  ),
                row('Requests per hour', limit('per-hour', _perHour, (k, v) => k.copyWith(perHour: () => v))),
                row('Tokens per day', limit('tokens', _tokens, (k, v) => k.copyWith(tokensPerDay: () => v))),
                row('Waiting at once', limit('waiting', _waiting, (k, v) => k.copyWith(waiting: () => v))),
                row(
                  'Max output tokens',
                  limit('longest', _longest, (k, v) => k.copyWith(longestReply: () => v)),
                  tip: "Per reply, and the model's thinking counts too.",
                ),
                Padding(
                  padding: const EdgeInsets.only(left: 170, bottom: 4),
                  child: Text(
                    'Empty means no limit. Tokens per day counts prompt and reply tokens. A request over a limit is '
                    'turned away with a note saying when to try again. Max output tokens is per reply and counts the '
                    "model's thinking too: a request that asks for more, or for no limit, gets this many.",
                    style: TextStyle(fontSize: FontSizes.ui, height: 1.5, color: c.textMuted),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// A card for each new device waiting for the host's answer.
class _Approvals extends ConsumerWidget {
  const _Approvals();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.colors;
    final waiting = ref.watch(guestsProvider.select((g) => g.approvals));
    final keys = ref.watch(serveProvider.select((s) => s.keys));
    final serve = ref.read(serveProvider.notifier);
    return Column(
      children: [
        for (final device in waiting)
          Container(
            key: Key('serve-approval-${device.keyId}-${device.address}'),
            width: double.infinity,
            margin: const EdgeInsets.only(bottom: 12),
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: c.text.withValues(alpha: 0.06),
              border: Border.all(color: c.text.withValues(alpha: 0.3)),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'A new device wants to use your model',
                  style: TextStyle(fontSize: FontSizes.title, fontWeight: FontWeight.w500, color: c.text),
                ),
                const SizedBox(height: 6),
                Text(
                  'Address ${deviceLabel(device.address)}, with the key "${keys.where((k) => k.id == device.keyId).firstOrNull?.shownName ?? ''}". '
                  "It waits up to 2 minutes for your answer, then it's turned away.",
                  style: TextStyle(fontSize: FontSizes.body, height: 1.5, color: c.textSecondary),
                ),
                const SizedBox(height: 12),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    MainButton(
                      key: Key('serve-allow-${device.keyId}-${device.address}'),
                      label: 'Allow',
                      dense: true,
                      onTap: () => serve.decide(device, ApprovalChoice.allow),
                    ),
                    AppButton(
                      key: Key('serve-refuse-${device.keyId}-${device.address}'),
                      label: "Don't allow",
                      danger: true,
                      dense: true,
                      onTap: () => serve.decide(device, ApprovalChoice.refuse),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Text(
                  "Allow remembers it for this key; you can remove it again in the key's settings.",
                  style: TextStyle(fontSize: FontSizes.ui, color: c.textMuted),
                ),
              ],
            ),
          ),
      ],
    );
  }
}

/// Who is using the model now: each address with its key, when it was last seen, its requests today and whether a
/// request of it is running or waiting.
class _Guests extends ConsumerWidget {
  const _Guests();

  static String _time(DateTime t) => '${t.hour}:${t.minute.toString().padLeft(2, '0')}';

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.colors;
    final guests = ref.watch(guestsProvider);
    final keys = ref.watch(serveProvider.select((s) => s.keys));
    if (guests.callers.isEmpty) {
      return Text(
        'No one has connected yet.',
        key: const Key('serve-guests-none'),
        style: TextStyle(fontSize: FontSizes.body, color: c.textMuted),
      );
    }
    final asking = {for (final a in guests.approvals) '${a.keyId}|${a.address}'};
    // [action]: a button after the row's last cell.
    Widget line(List<String> cells, {Key? key, bool head = false, Widget? action}) => Padding(
      key: key,
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        children: [
          for (final (i, text) in cells.indexed)
            Expanded(
              flex: const [5, 3, 2, 2, 4][i],
              child: Row(
                children: [
                  Flexible(
                    child: Text(
                      text,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: head ? FontSizes.small : FontSizes.body, color: head ? c.textMuted : c.text),
                    ),
                  ),
                  if (action != null && i == cells.length - 1) ...[const SizedBox(width: 8), action],
                ],
              ),
            ),
        ],
      ),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        line(['Device', 'Key', 'Last seen', 'Today', 'Now'], head: true),
        for (final g in guests.callers)
          line(
            key: Key('serve-guest-${g.address}-${g.keyId}'),
            action: guests.blocked.containsKey('${g.keyId}|${g.address}')
                ? AppButton(
                    key: Key('serve-unblock-${g.keyId}-${g.address}'),
                    label: 'Unblock',
                    dense: true,
                    onTap: () => ref.read(serveProvider.notifier).unblock(g.keyId, g.address),
                  )
                : null,
            [
              deviceLabel(g.address),
              keys.where((k) => k.id == g.keyId).firstOrNull?.shownName ?? 'Deleted key',
              _time(g.lastSeen),
              '${g.requestsToday}',
              switch (guests.blocked['${g.keyId}|${g.address}']) {
                final until? => 'Blocked until ${_time(until)}',
                _ when g.running => 'Running',
                _ when g.waiting > 0 => 'Waiting${g.waiting > 1 ? ' (${g.waiting})' : ''}',
                _ when asking.contains('${g.keyId}|${g.address}') => 'Asking you',
                _ => '–',
              },
            ],
          ),
        const SizedBox(height: 6),
        Text(
          'Today counts the requests that asked for the model since hosting started today. A device is shown by its '
          'address; devices sharing one home or office connection show as one.',
          style: TextStyle(fontSize: FontSizes.small, height: 1.5, color: c.textMuted),
        ),
      ],
    );
  }
}
