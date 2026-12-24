import 'dart:math' as math;

import 'package:flutter/foundation.dart' show LicenseRegistry;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../state/about.dart';
import '../../system/open_url.dart';
import '../../theme.dart';
import '../benchmark/fold.dart';
import '../buttons.dart';
import '../clicky.dart';
import '../community_links.dart';

/// The licence texts that ship with the app, as (name, asset) pairs: the app's own, the engine's (which carries the
/// ggml authors' notice), ik_llama.cpp's, whose code the engine uses, and PDFium's, the library that reads attached PDFs.
const bundledLicenses = [
  ('Run My AI', 'assets/licenses/LICENSE-run-my-ai'),
  ('TokenWing, the engine (with llama.cpp and ggml)', 'assets/licenses/LICENSE-tokenwing'),
  ('ik_llama.cpp', 'assets/licenses/LICENSE-ik_llama.cpp'),
  ('The harness: Pi and the packages it carries', 'assets/licenses/LICENSE-harness'),
  ('Node.js, which runs the harness', 'assets/licenses/LICENSE-nodejs'),
  ('Python, for skills', 'assets/licenses/LICENSE-python'),
  ('uv, which installs Python and its libraries', 'assets/licenses/LICENSE-uv'),
  ('ripgrep, for searching files', 'assets/licenses/LICENSE-ripgrep'),
  ('PDFium', 'assets/licenses/LICENSE-pdfium'),
  ('Noto Sans and Noto Sans Mono, the fonts', 'assets/licenses/LICENSE-noto-fonts'),
  ('aes', 'assets/licenses/LICENSE-aes'),
  ('anyhow', 'assets/licenses/LICENSE-anyhow'),
  ('bitflags', 'assets/licenses/LICENSE-bitflags'),
  ('block-buffer', 'assets/licenses/LICENSE-block-buffer'),
  ('block-padding', 'assets/licenses/LICENSE-block-padding'),
  ('cbc', 'assets/licenses/LICENSE-cbc'),
  ('cfg-if', 'assets/licenses/LICENSE-cfg-if'),
  ('cipher', 'assets/licenses/LICENSE-cipher'),
  ('cpufeatures', 'assets/licenses/LICENSE-cpufeatures'),
  ('crc32fast', 'assets/licenses/LICENSE-crc32fast'),
  ('crypto-common', 'assets/licenses/LICENSE-crypto-common'),
  ('digest', 'assets/licenses/LICENSE-digest'),
  ('downcast-rs', 'assets/licenses/LICENSE-downcast-rs'),
  ('endi', 'assets/licenses/LICENSE-endi'),
  ('filedescriptor', 'assets/licenses/LICENSE-filedescriptor'),
  ('generic-array', 'assets/licenses/LICENSE-generic-array'),
  ('hex', 'assets/licenses/LICENSE-hex'),
  ('inout', 'assets/licenses/LICENSE-inout'),
  ('lazy_static', 'assets/licenses/LICENSE-lazy_static'),
  ('libc', 'assets/licenses/LICENSE-libc'),
  ('linux-raw-sys', 'assets/licenses/LICENSE-linux-raw-sys'),
  ('log', 'assets/licenses/LICENSE-log'),
  ('lzma-rust2', 'assets/licenses/LICENSE-lzma-rust2'),
  ('nix', 'assets/licenses/LICENSE-nix'),
  ('num-bigint', 'assets/licenses/LICENSE-num-bigint'),
  ('num-integer', 'assets/licenses/LICENSE-num-integer'),
  ('num-traits', 'assets/licenses/LICENSE-num-traits'),
  ('pipreqs (mapping)', 'assets/licenses/LICENSE-pipreqs'),
  ('portable-pty', 'assets/licenses/LICENSE-portable-pty'),
  ('proc-macro2', 'assets/licenses/LICENSE-proc-macro2'),
  ('quote', 'assets/licenses/LICENSE-quote'),
  ('rustix', 'assets/licenses/LICENSE-rustix'),
  ('serde_core', 'assets/licenses/LICENSE-serde_core'),
  ('serde_derive', 'assets/licenses/LICENSE-serde_derive'),
  ('serde_repr', 'assets/licenses/LICENSE-serde_repr'),
  ('serde', 'assets/licenses/LICENSE-serde'),
  ('serial2', 'assets/licenses/LICENSE-serial2'),
  ('sevenz-rust2', 'assets/licenses/LICENSE-sevenz-rust2'),
  ('sha2', 'assets/licenses/LICENSE-sha2'),
  ('shared_library', 'assets/licenses/LICENSE-shared_library'),
  ('shell-words', 'assets/licenses/LICENSE-shell-words'),
  ('syn', 'assets/licenses/LICENSE-syn'),
  ('thiserror-impl', 'assets/licenses/LICENSE-thiserror-impl'),
  ('thiserror', 'assets/licenses/LICENSE-thiserror'),
  ('typenum', 'assets/licenses/LICENSE-typenum'),
  ('unicode-ident', 'assets/licenses/LICENSE-unicode-ident'),
  ('uuid', 'assets/licenses/LICENSE-uuid'),
  ('winapi', 'assets/licenses/LICENSE-winapi'),
  ('windows-link', 'assets/licenses/LICENSE-windows-link'),
  ('windows-sys', 'assets/licenses/LICENSE-windows-sys'),
  ('winnow', 'assets/licenses/LICENSE-winnow'),
  ('winreg', 'assets/licenses/LICENSE-winreg'),
  ('zbus_macros', 'assets/licenses/LICENSE-zbus_macros'),
  ('zbus_utils', 'assets/licenses/LICENSE-zbus_utils'),
  ('zbus', 'assets/licenses/LICENSE-zbus'),
  ('zcheapstr', 'assets/licenses/LICENSE-zcheapstr'),
];

/// The projects and papers the engine draws on, and the people behind its first designs of expert streaming. Kept the
/// same as the engine's "Thanks" section.
const thanksProjects = [
  'llama.cpp', 'ik_llama.cpp', 'ktransformers', 'BELLS', 'Strata', 'AI-der', 'Colibri', 'Pulsar', 'FATE', //
  'Pre-gated MoE', 'ProMoE', 'MoE-Infinity', 'PreScope', 'BigMoeOnEdge', 'apus', 'slotstream', 'MoE-Direct',
  'Fiddler', 'nvmoe', 'qwen-fieldfare', 'vllm-expert-cache', 'PowerInfer',
];
const thanksPeople = ['freedomljc', 'leloch', 'hikarioyama', 'grawnchtoader'];

/// Grawnch has his own card on the page, so the thanks sentence leaves his user name out.
final _thanksSentencePeople = [for (final name in thanksPeople) if (name != 'grawnchtoader') name];

/// The models the app offers: who made each model, who made the quantized file the app downloads, and the model's
/// licence, as the models' own pages on Hugging Face give them.
const modelCredits = [
  (model: 'Ling 3.0 Flash', maker: 'inclusionAI', quant: 'bloomer010 (MXFP4)', licence: 'MIT'),
  (model: 'Flint 40B', maker: 'Recursive', quant: 'Unsloth (UD-Q4_K_XL)', licence: 'Apache 2.0'),
  (model: 'Qwen3.8 Flash Next', maker: 'Qwen', quant: 'Grawnch (WV-v5, 3.5 bpw)', licence: 'Qwen Community License 1.0'),
  (model: 'Qwen4 35B A3B', maker: 'Qwen', quant: 'Unsloth (UD-Q4_K_XL)', licence: 'Apache 2.0'),
];

/// What the author's card says, and the two places it links to.
const authorName = 'Harin Mani Karri';
const authorQuote = "Just another typical nerd you wouldn't find around.";
const authorBio =
    '2nd-year student at Scaler School of Technology, Bangalore, India. '
    "I build games, optimizing tools and I love solving problems. Run My AI is what I'm building now.";
const authorLinks = [
  ('GitHub', 'https://github.com/HarinManiK'),
  ('LinkedIn', 'https://www.linkedin.com/in/harinmani/'),
];

/// The co-founder's card: no photo (a plain person icon instead).
const grawnchName = 'Grawnch';
const grawnchQuote = 'Make no mistakes, run the benchmark again';
const grawnchBio =
    'Math and systems tinkerer obsessed with extreme model compression and optimization. '
    'Built the Grawnch quants to make frontier models actually runnable on normal hardware.';
const grawnchLinks = [('Hugging Face', 'https://huggingface.co/Grawnch')];

/// One licence: whose it is and its text.
typedef Licence = ({String name, String text});

/// The licences of the Flutter framework and the packages the app uses, one entry per package, from what the build
/// registered. Empty when there are none.
Future<List<Licence>> packageLicenses() async {
  final byPackage = <String, List<String>>{};
  try {
    await for (final entry in LicenseRegistry.licenses) {
      final text = [for (final p in entry.paragraphs) '${'    ' * math.max(p.indent, 0)}${p.text}'].join('\n\n');
      for (final package in entry.packages) {
        final texts = byPackage.putIfAbsent(package, () => []);
        if (!texts.contains(text)) texts.add(text);
      }
    }
  } on Exception {
    // What was read so far is shown.
  }
  final names = byPackage.keys.toList()..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
  return [for (final name in names) (name: name, text: byPackage[name]!.join('\n\n--------\n\n'))];
}

Future<List<Licence>> _bundled() async => [
  for (final (name, asset) in bundledLicenses) (name: name, text: (await rootBundle.loadString(asset)).trim()),
];

/// About: the app's and the engine's versions, who made them and who they build on, and the licences of all of it.
/// [onBack] returns to Settings.
class AboutPage extends ConsumerStatefulWidget {
  const AboutPage({super.key, required this.onBack});

  final VoidCallback onBack;

  @override
  ConsumerState<AboutPage> createState() => _AboutPageState();
}

class _AboutPageState extends ConsumerState<AboutPage> {
  final _bundledTexts = _bundled();
  final _packageTexts = packageLicenses();

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final engine = ref.watch(engineVersionProvider);
    final engineVersion = engine.when(
      data: (version) => version ?? 'unknown',
      loading: () => '…',
      error: (_, _) => 'unknown',
    );
    return ListView(
      padding: const EdgeInsets.fromLTRB(40, 28, 40, 40),
      children: [
        Align(
          alignment: Alignment.centerLeft,
          child: AppButton(
            key: const Key('about-back'),
            label: 'Settings',
            icon: Icons.chevron_left,
            dense: true,
            onTap: widget.onBack,
          ),
        ),
        const SizedBox(height: 16),
        Text(
          'About',
          style: TextStyle(fontSize: FontSizes.page, fontWeight: FontWeight.w500, color: c.text),
        ),
        const SizedBox(height: 24),
        const _AuthorCard(
          id: 'about-author',
          name: authorName,
          quote: authorQuote,
          bio: authorBio,
          links: authorLinks,
          photo: 'assets/author/author.png',
        ),
        const SizedBox(height: 12),
        const _AuthorCard(
          id: 'about-grawnch',
          name: grawnchName,
          quote: grawnchQuote,
          bio: grawnchBio,
          links: grawnchLinks,
        ),
        const SizedBox(height: 28),
        const _Heading('Versions'),
        const SizedBox(height: 12),
        _Version(id: 'about-app-version', name: 'Run My AI', value: appVersion),
        const SizedBox(height: 6),
        _Version(id: 'about-engine-version', name: 'TokenWing engine', value: engineVersion),
        const SizedBox(height: 28),
        const _Heading('Community'),
        const SizedBox(height: 12),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            AppButton(
              key: const Key('community-star'),
              label: starUsLabel,
              iconAsset: 'assets/social/github.png',
              dense: true,
              onTap: () => openUrl(starUsUrl),
            ),
            AppButton(
              key: const Key('community-sponsor'),
              label: 'Sponsor',
              icon: Icons.favorite_border,
              dense: true,
              onTap: () => openUrl(sponsorUrl),
            ),
            for (final (label, url) in communityLinks)
              AppButton(
                key: Key('community-link-$label'),
                label: label,
                trailingIcon: Icons.north_east,
                dense: true,
                onTap: () => openUrl(url),
              ),
          ],
        ),
        const SizedBox(height: 28),
        const _Heading('Credits'),
        const SizedBox(height: 12),
        const _Paragraph('Run My AI and TokenWing are made by Harin Mani Karri and Grawnch.'),
        const SizedBox(height: 8),
        const _Paragraph('TokenWing is built on llama.cpp and its ggml library, with parts from ik_llama.cpp.'),
        const SizedBox(height: 8),
        _Paragraph(
          'Thanks to the projects and papers whose work it draws on: ${thanksProjects.join(', ')}; '
          'and to ${_list(_thanksSentencePeople)}, whose designs and code it started from.',
        ),
        const SizedBox(height: 16),
        Fold(
          title: 'Model credits',
          titleStyle: TextStyle(fontSize: FontSizes.title, fontWeight: FontWeight.w500, color: c.text),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (final m in modelCredits)
                Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: Column(
                    key: Key('model-credit-${m.model}'),
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(m.model, style: TextStyle(fontSize: FontSizes.body, fontWeight: FontWeight.w500, color: c.text)),
                      _Paragraph('Made by ${m.maker}. Quantized file by ${m.quant}. Licence: ${m.licence}.'),
                    ],
                  ),
                ),
            ],
          ),
        ),
        const SizedBox(height: 28),
        Fold(
          title: 'Licences',
          titleStyle: TextStyle(fontSize: FontSizes.title, fontWeight: FontWeight.w500, color: c.text),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Run My AI and TokenWing are free software under the MIT licence. Choose one to read it.',
                style: TextStyle(fontSize: FontSizes.ui, color: c.textSecondary),
              ),
              const SizedBox(height: 12),
              _Licenses(id: 'about-licenses', texts: _bundledTexts),
            ],
          ),
        ),
        const SizedBox(height: 16),
        Fold(
          title: 'Flutter and its packages',
          titleStyle: TextStyle(fontSize: FontSizes.title, fontWeight: FontWeight.w500, color: c.text),
          child: _Licenses(id: 'about-package-licenses', texts: _packageTexts),
        ),
      ],
    );
  }

  static String _list(List<String> names) =>
      names.length < 2 ? names.join() : '${names.sublist(0, names.length - 1).join(', ')} and ${names.last}';
}

class _Heading extends StatelessWidget {
  const _Heading(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Text(
    text,
    style: TextStyle(fontSize: FontSizes.title, fontWeight: FontWeight.w500, color: context.colors.text),
  );
}

class _Paragraph extends StatelessWidget {
  const _Paragraph(this.text);

  final String text;

  @override
  Widget build(BuildContext context) =>
      Text(text, style: TextStyle(fontSize: FontSizes.body, height: 1.45, color: context.colors.textSecondary));
}

/// One of the makers: a round photo (or a plain person icon), the name, a quote, a few words and links that open in
/// the browser.
class _AuthorCard extends StatelessWidget {
  const _AuthorCard({
    required this.id,
    required this.name,
    required this.quote,
    required this.bio,
    required this.links,
    this.photo,
  });

  final String id;
  final String name;
  final String quote;
  final String bio;
  final List<(String, String)> links;
  final String? photo;

  static const _photo = 96.0;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return DecoratedBox(
      key: Key(id),
      decoration: BoxDecoration(
        color: c.inputFill,
        border: Border.all(color: c.border),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            DecoratedBox(
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                border: Border.all(color: c.border, width: 2),
              ),
              child: ClipOval(
                child: photo == null
                    ? SizedBox(
                        width: _photo,
                        height: _photo,
                        child: ColoredBox(
                          color: c.page,
                          child: Icon(Icons.person, size: _photo * 0.55, color: c.textMuted, semanticLabel: name),
                        ),
                      )
                    : Image.asset(
                        photo!,
                        key: Key('$id-photo'),
                        width: _photo,
                        height: _photo,
                        fit: BoxFit.cover,
                        filterQuality: FilterQuality.medium,
                        semanticLabel: name,
                      ),
              ),
            ),
            const SizedBox(width: 22),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    name,
                    style: TextStyle(fontSize: FontSizes.heading, fontWeight: FontWeight.w500, color: c.text),
                  ),
                  const SizedBox(height: 10),
                  Container(
                    padding: const EdgeInsets.only(left: 12),
                    decoration: BoxDecoration(
                      border: Border(left: BorderSide(color: c.textMuted, width: 2)),
                    ),
                    child: Text(
                      '“$quote”',
                      style: TextStyle(fontSize: FontSizes.body, height: 1.4, fontWeight: FontWeight.w500, color: c.text),
                    ),
                  ),
                  const SizedBox(height: 12),
                  _Paragraph(bio),
                  const SizedBox(height: 14),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      for (final (label, url) in links)
                        AppButton(
                          key: Key('about-link-$label'),
                          label: label,
                          trailingIcon: Icons.north_east,
                          dense: true,
                          onTap: () => openUrl(url),
                        ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// A name and its version, side by side.
class _Version extends StatelessWidget {
  const _Version({required this.id, required this.name, required this.value});

  final String id;
  final String name;
  final String value;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: 150,
          child: Text(name, style: TextStyle(fontSize: FontSizes.body, color: c.textSecondary)),
        ),
        Expanded(
          child: SelectableText(
            value,
            key: Key(id),
            style: TextStyle(fontSize: FontSizes.body, color: c.text),
          ),
        ),
      ],
    );
  }
}

/// A list of licences, one row each; a row opens to its text. [texts] may still be loading.
class _Licenses extends StatefulWidget {
  const _Licenses({required this.id, required this.texts});

  final String id;
  final Future<List<Licence>> texts;

  @override
  State<_Licenses> createState() => _LicensesState();
}

class _LicensesState extends State<_Licenses> {
  final _open = <String>{};

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return FutureBuilder(
      future: widget.texts,
      builder: (context, snapshot) {
        final licences = snapshot.data;
        if (licences == null || licences.isEmpty) {
          final text = snapshot.hasError || snapshot.connectionState == ConnectionState.done
              ? 'No licence texts were found.'
              : 'Loading…';
          return Text(text, style: TextStyle(fontSize: FontSizes.ui, color: c.textMuted));
        }
        return DecoratedBox(
          key: Key(widget.id),
          decoration: BoxDecoration(
            border: Border.all(color: c.border),
            borderRadius: BorderRadius.circular(8),
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(7),
            child: Column(
              children: [
                for (var i = 0; i < licences.length; i++) ...[
                  if (i > 0) Divider(height: 1, thickness: 1, color: c.border),
                  _Licence(
                    licence: licences[i],
                    open: _open.contains(licences[i].name),
                    onTap: () => setState(() {
                      if (!_open.remove(licences[i].name)) _open.add(licences[i].name);
                    }),
                  ),
                ],
              ],
            ),
          ),
        );
      },
    );
  }
}

class _Licence extends StatelessWidget {
  const _Licence({required this.licence, required this.open, required this.onTap});

  final Licence licence;
  final bool open;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Clicky.builder(
          key: Key('licence-${licence.name}'),
          onTap: onTap,
          radius: 0,
          label: licence.name,
          builder: (context, s) => ColoredBox(
            color: s.pressed
                ? c.rowPressed
                : s.hovered
                ? c.rowHover
                : Colors.transparent,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
              child: Row(
                children: [
                  Expanded(
                    child: Text(licence.name, style: TextStyle(fontSize: FontSizes.body, color: c.text)),
                  ),
                  Icon(open ? Icons.keyboard_arrow_up : Icons.keyboard_arrow_down, size: 18, color: c.textMuted),
                ],
              ),
            ),
          ),
        ),
        if (open)
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 0, 14, 14),
            child: SelectableText(
              licence.text,
              style: TextStyle(fontSize: FontSizes.small, height: 1.4, color: c.textSecondary, fontFamily: codeFont),
            ),
          ),
      ],
    );
  }
}
