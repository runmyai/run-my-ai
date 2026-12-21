import 'dart:io';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/models.dart';
import '../data/storage.dart';
import '../dev/dev_build.dart';
import '../engine/commands.dart';
import 'providers.dart';

class Prefs {
  const Prefs({
    this.theme = ThemeMode.system,
    this.darkStyle = 'dark3',
    this.lightStyle = 'light',
    this.sidebarHidden = false,
    this.textScale = 1,
    this.bell = true,
    this.soundName,
    this.soundFile,
    this.thinking = false,
    this.engineFolder,
    this.speedHighlighted = false,
    this.showSpeed = false,
    this.stateLimitGiB = PrefsData.defaultStateLimitGiB,
    this.shareBenchmarks = true,
    this.vramHeadroomGiB,
    this.vramHeadroom = const {},
    this.thinkingChoices = const {},
    this.starReplies = 0,
    this.starCardClosed = false,
    this.keepAwake = true,
    this.backgroundNotifications = true,
    this.jobsPanelWidth = 300,
    this.undoLimitBytes = PrefsData.defaultUndoLimitBytes,
    this.undoSkipPatterns = const [],
    this.disabledSkills = const [],
    this.disabledSkillsByProject = const {},
    this.slashRecents = const [],
  });

  /// System until the user picks one in Settings: then Run My AI Dark, unless the computer is set to light (see
  /// lib/system/appearance.dart).
  final ThemeMode theme;

  /// Which dark: "dark3" (Run My AI Dark, the app's own), "dark2" (Silk) or "dark" (Espresso); saved as the theme
  /// itself when one is picked.
  final String darkStyle;

  /// Which light: "light" (Run My AI Light, the app's own), "silklight" or "dusk"; saved as the theme itself when
  /// one is picked.
  final String lightStyle;
  final bool sidebarHidden;

  /// How big the text is: one of [textScales], 1 is normal.
  final double textScale;

  /// A sound plays when a reply finishes.
  final bool bell;

  /// The user's own sound for it: the chosen file's name, and its copy (relative to the data folder); null: the
  /// app's own.
  final String? soundName;
  final String? soundFile;

  /// The one on / off thinking setting older versions kept for every model: a model without its own choice in
  /// [thinkingChoices] starts from it.
  final bool thinking;

  /// Each model's thinking, by model id, as last picked: 'off', 'on', or one of its levels. A change applies from
  /// the next reply.
  final Map<String, String> thinkingChoices;

  /// [model]'s thinking now: 'off', 'on' (a model without levels), or one of its levels. A model that can switch it
  /// starts off, or as the one setting of older versions had it (on: its highest level).
  String thinkingChoice(CatalogModel model) => switch (model.thinking) {
    ModelThinking.none => 'off',
    ModelThinking.always => 'on',
    ModelThinking.optional => switch (thinkingChoices[model.id]) {
      final c? when c == 'off' || (model.thinkingLevels.isEmpty ? c == 'on' : model.thinkingLevels.contains(c)) => c,
      _ when thinking => model.thinkingLevels.isEmpty ? 'on' : model.thinkingLevels.last,
      _ => 'off',
    },
  };

  /// What a reply of [model] asks: whether it thinks, and at which level (null: the model's own default).
  ({bool on, String? effort}) thinkingFor(CatalogModel? model) {
    if (model == null) return (on: thinking, effort: null);
    final choice = thinkingChoice(model);
    return (on: choice != 'off', effort: model.thinkingLevels.contains(choice) ? choice : null);
  }

  /// The folder the engine is in; null: where it is by default.
  final String? engineFolder;

  /// The speed under a reply stands out (blue and bold) instead of looking like normal text.
  final bool speedHighlighted;

  /// The speed (tokens/s) is shown under the latest reply; off by default.
  final bool showSpeed;

  /// The most the chats' saved states may take on the disk.
  final double stateLimitGiB;

  /// The benchmark numbers (the hardware and the speeds, never a chat) may be shared.
  final bool shareBenchmarks;

  /// The value older versions saved for all cards: the one for a card that has none of its own (null: the default).
  final double? vramHeadroomGiB;

  /// The graphics card memory (VRAM) the engine leaves free on each card, by [cardKeys].
  final Map<String, double> vramHeadroom;

  /// Finished replies counted toward the star card (see [starCardAfter]), and whether it was closed for good.
  final int starReplies;
  final bool starCardClosed;

  /// Keep the PC awake while the model works or any background job runs.
  final bool keepAwake;

  /// Show sidebar dots for finished/needs-you moments while the app is in the background.
  final bool backgroundNotifications;
  /// The remembered width of the right (jobs) panel.
  final double jobsPanelWidth;

  /// The most all chats' undo stores may take together (Settings: Undo storage).
  final int undoLimitBytes;

  /// The user's own extra folders undo skips (Settings: Folders undo skips).
  final List<String> undoSkipPatterns;

  /// Our own skills turned off everywhere (Settings -> Skills).
  final List<String> disabledSkills;

  /// Turned-off skills per project folder (canonical keys, see [canonicalSkillFolder]).
  final Map<String, List<String>> disabledSkillsByProject;

  /// The `/` list's recent picks (keys like `skill:name`), newest first, at most 5.
  final List<String> slashRecents;

  /// Whether skill [name] is off globally or in [projectFolder]'s list.
  bool skillDisabled(String name, {String? projectFolder}) =>
      disabledSkills.contains(name) ||
      (projectFolder != null &&
          (disabledSkillsByProject[canonicalSkillFolder(projectFolder)]?.contains(name) ?? false));

  /// The effective switched-off names for a chat in [projectFolder]: the global
  /// offs plus that project's (deduplicated, global order first).
  List<String> effectiveDisabledSkills({String? projectFolder}) {
    final out = List<String>.of(disabledSkills);
    if (projectFolder != null) {
      for (final name in disabledSkillsByProject[canonicalSkillFolder(projectFolder)] ?? const <String>[]) {
        if (!out.contains(name)) out.add(name);
      }
    }
    return out;
  }

  /// What the engine is started with.
  VramHeadroom get vramHeadroomSetting =>
      VramHeadroom(byCard: vramHeadroom, others: vramHeadroomGiB ?? defaultVramHeadroomGiB);

  /// The text sizes Ctrl+= and Ctrl+- step through.
  static const textScales = [0.8, 0.9, 1.0, 1.1, 1.2, 1.3, 1.4];

  Prefs copyWith({
    ThemeMode? theme,
    String? darkStyle,
    String? lightStyle,
    bool? sidebarHidden,
    double? textScale,
    bool? bell,
    ({String? name, String? file})? sound,
    bool? thinking,
    String? Function()? engineFolder,
    bool? speedHighlighted,
    bool? showSpeed,
    double? stateLimitGiB,
    bool? shareBenchmarks,
    Map<String, double>? vramHeadroom,
    Map<String, String>? thinkingChoices,
    int? starReplies,
    bool? starCardClosed,
    bool? keepAwake,
    bool? backgroundNotifications,
    double? jobsPanelWidth,
    int? undoLimitBytes,
    List<String>? undoSkipPatterns,
    List<String>? disabledSkills,
    Map<String, List<String>>? disabledSkillsByProject,
    List<String>? slashRecents,
  }) => Prefs(
    theme: theme ?? this.theme,
    darkStyle: darkStyle ?? this.darkStyle,
    lightStyle: lightStyle ?? this.lightStyle,
    sidebarHidden: sidebarHidden ?? this.sidebarHidden,
    textScale: textScale ?? this.textScale,
    bell: bell ?? this.bell,
    soundName: sound != null ? sound.name : soundName,
    soundFile: sound != null ? sound.file : soundFile,
    thinking: thinking ?? this.thinking,
    engineFolder: engineFolder != null ? engineFolder() : this.engineFolder,
    speedHighlighted: speedHighlighted ?? this.speedHighlighted,
    showSpeed: showSpeed ?? this.showSpeed,
    stateLimitGiB: stateLimitGiB ?? this.stateLimitGiB,
    shareBenchmarks: shareBenchmarks ?? this.shareBenchmarks,
    vramHeadroomGiB: vramHeadroomGiB,
    vramHeadroom: vramHeadroom ?? this.vramHeadroom,
    thinkingChoices: thinkingChoices ?? this.thinkingChoices,
    starReplies: starReplies ?? this.starReplies,
    starCardClosed: starCardClosed ?? this.starCardClosed,
    keepAwake: keepAwake ?? this.keepAwake,
    backgroundNotifications: backgroundNotifications ?? this.backgroundNotifications,
    jobsPanelWidth: jobsPanelWidth ?? this.jobsPanelWidth,
    undoLimitBytes: undoLimitBytes ?? this.undoLimitBytes,
    undoSkipPatterns: undoSkipPatterns ?? this.undoSkipPatterns,
    disabledSkills: disabledSkills ?? this.disabledSkills,
    disabledSkillsByProject: disabledSkillsByProject ?? this.disabledSkillsByProject,
    slashRecents: slashRecents ?? this.slashRecents,
  );
}

/// The undo fields the chat settings push carries, read from [prefs] in one place.
({int undoLimitBytes, List<String> undoSkipPatterns}) undoSettingsFields(Prefs prefs) => (
  undoLimitBytes: prefs.undoLimitBytes,
  undoSkipPatterns: prefs.undoSkipPatterns,
);

/// The canonical key a project folder's skill switches are stored under: its
/// real folder (symlinks resolved), so the same folder reached by two
/// spellings shares one list.
String canonicalSkillFolder(String folder) {
  final trimmed = folder.replaceAll(RegExp(r'/+$'), '');
  if (trimmed.isEmpty) return folder;
  try {
    return Directory(trimmed).resolveSymbolicLinksSync();
  } catch (_) {
    return trimmed;
  }
}

/// The effective switched-off skill names [prefs] sends for a chat in
/// [projectFolder] (the chat settings push's `skillsDisabled`).
List<String> skillsDisabledField(Prefs prefs, String? projectFolder) =>
    prefs.effectiveDisabledSkills(projectFolder: projectFolder);

/// The theme, the sidebar's shown / hidden state, the text size and the bell. Saved to settings.json on every change.
class PrefsNotifier extends Notifier<Prefs> {
  @override
  Prefs build() {
    final saved = ref.read(storageProvider).readPrefs();
    return Prefs(
      theme: _darks.contains(saved.theme) || saved.theme.startsWith('dpick')
          ? ThemeMode.dark
          : _lights.contains(saved.theme) || saved.theme.startsWith('pick')
          ? ThemeMode.light
          : ThemeMode.values.where((m) => m.name == saved.theme).firstOrNull ?? ThemeMode.system,
      // ("mist" and "stone" were themes once, now gone: Run My AI Light.)
      // ("pick1" ... were trials for the lights' colours: Run My AI Light.)
      // (The shipped app has only Run My AI Light and Dark; the other families are the developer's build's.)
      lightStyle: devBuild && (saved.theme == 'silklight' || saved.theme == 'dusk') ? saved.theme : 'light',
      // ("dark4" and "dpick1" ... were trials, now gone: Run My AI Dark.)
      darkStyle: switch (saved.theme) {
        'dark' || 'dark2' when devBuild => saved.theme,
        _ => 'dark3',
      },
      sidebarHidden: saved.sidebarHidden,
      // (A size saved by hand outside the steps goes to the nearest one.)
      textScale: Prefs.textScales.reduce((a, b) => (a - saved.textScale).abs() <= (b - saved.textScale).abs() ? a : b),
      bell: saved.bell,
      soundName: saved.soundName,
      soundFile: saved.soundFile,
      thinking: saved.thinking,
      engineFolder: saved.engineFolder,
      speedHighlighted: saved.speedHighlighted,
      showSpeed: saved.showSpeed,
      stateLimitGiB: saved.stateLimitGiB,
      shareBenchmarks: saved.shareBenchmarks,
      vramHeadroomGiB: saved.vramHeadroomGiB,
      vramHeadroom: saved.vramHeadroom,
      thinkingChoices: saved.thinkingChoices,
      starReplies: saved.starReplies,
      starCardClosed: saved.starCardClosed,
      keepAwake: saved.keepAwake,
      backgroundNotifications: saved.backgroundNotifications,
      jobsPanelWidth: saved.jobsPanelWidth,
      undoLimitBytes: saved.undoLimitBytes,
      undoSkipPatterns: saved.undoSkipPatterns,
      disabledSkills: saved.disabledSkills,
      disabledSkillsByProject: saved.disabledSkillsByProject,
      slashRecents: saved.slashRecents,
    );
  }

  /// The other darks, saved as the theme itself ("dark4": a trial, now Run My AI Dark).
  static const _darks = {'dark2', 'dark3', 'dark4'};

  /// The lights, saved as the theme itself ("light": the old Light, now Run My AI Light).
  static const _lights = {'light', 'silklight', 'dusk', 'mist', 'stone'};

  /// The theme picked in Settings ([darkStyle] / [lightStyle]: which dark / light, see [Prefs.darkStyle]).
  void setTheme(ThemeMode theme, {String darkStyle = 'dark', String lightStyle = 'light'}) =>
      _save(state.copyWith(theme: theme, darkStyle: darkStyle, lightStyle: lightStyle));

  void toggleSidebar() => _save(state.copyWith(sidebarHidden: !state.sidebarHidden));

  void toggleBell() => _save(state.copyWith(bell: !state.bell));

  void setBell(bool on) => _save(state.copyWith(bell: on));

  void setKeepAwake(bool on) => _save(state.copyWith(keepAwake: on));

  void setBackgroundNotifications(bool on) => _save(state.copyWith(backgroundNotifications: on));

  void setStateLimit(double gib) => _save(state.copyWith(stateLimitGiB: gib));

  void setUndoLimitBytes(int bytes) => _save(state.copyWith(undoLimitBytes: bytes));

  void setUndoSkipPatterns(List<String> patterns) => _save(state.copyWith(undoSkipPatterns: patterns));

  /// Turns skill [name] off or on: everywhere ([projectFolder] null, our own
  /// skills) or in one project folder only. Saved at once; the caller pushes
  /// the new effective list (the chat settings notifier's pushAllNow).
  void setSkillDisabled(String name, {required bool disabled, String? projectFolder}) {
    if (projectFolder == null) {
      final list = List<String>.of(state.disabledSkills);
      if (disabled) {
        if (!list.contains(name)) list.add(name);
      } else {
        list.remove(name);
      }
      _save(state.copyWith(disabledSkills: list));
      return;
    }
    final key = canonicalSkillFolder(projectFolder);
    final byProject = {for (final e in state.disabledSkillsByProject.entries) e.key: List<String>.of(e.value)};
    final list = byProject[key] ?? <String>[];
    if (disabled) {
      if (!list.contains(name)) list.add(name);
    } else {
      list.remove(name);
    }
    if (list.isEmpty) {
      byProject.remove(key);
    } else {
      byProject[key] = list;
    }
    _save(state.copyWith(disabledSkillsByProject: byProject));
  }

  void setSpeedHighlighted(bool on) => _save(state.copyWith(speedHighlighted: on));

  /// Records a `/` list pick ([key] like `skill:name`) at the front of the recents.
  void recordSlashPick(String key) {
    final recents = [key, for (final k in state.slashRecents) if (k != key) k].take(5).toList();
    if (recents.length == state.slashRecents.length && recents.first == state.slashRecents.first) return;
    _save(state.copyWith(slashRecents: recents));
  }

  void setShowSpeed(bool on) => _save(state.copyWith(showSpeed: on));

  void setShareBenchmarks(bool on) => _save(state.copyWith(shareBenchmarks: on));

  /// The graphics card memory to leave free on the card [card] (its key), at least [minVramHeadroomGiB]. Applies the next
  /// time the model loads. Always saved as the card's own value: a card with one no longer takes the older single value.
  void setVramHeadroom(String card, double gib) =>
      _save(state.copyWith(vramHeadroom: {...state.vramHeadroom, card: max(gib, minVramHeadroomGiB)}));

  /// One more finished reply toward the star card, until it has shown or was closed.
  void countReply() {
    if (state.starCardClosed || state.starReplies >= starCardAfter) return;
    _save(state.copyWith(starReplies: state.starReplies + 1));
  }

  void closeStarCard() => _save(state.copyWith(starCardClosed: true));

  /// The right panel's width, dragged by its left edge (kept within sane bounds).
  void setJobsPanelWidth(double width) =>
      _save(state.copyWith(jobsPanelWidth: width.clamp(180.0, 560.0).toDouble()));


  /// [modelId]'s thinking from now on: 'off', 'on', or one of its levels.
  void setThinking(String modelId, String choice) =>
      _save(state.copyWith(thinkingChoices: {...state.thinkingChoices, modelId: choice}));

  /// The folder the engine is in; empty: where it is by default.
  void setEngineFolder(String folder) {
    folder = folder.trim();
    _save(state.copyWith(engineFolder: () => folder.isEmpty ? null : folder));
  }

  /// The user's own reply-finished sound ([file] relative to the data folder), or (both null) the app's own.
  void setSound(String? name, String? file) => _save(state.copyWith(sound: (name: name, file: file)));

  /// The text one step bigger ([step] 1) or smaller (-1), up to the biggest or smallest; [step] 0: normal.
  void stepTextScale(int step) {
    const scales = Prefs.textScales;
    final at = scales.indexOf(state.textScale);
    final to = step == 0 ? 1.0 : scales[(at + step).clamp(0, scales.length - 1)];
    if (to != state.textScale) _save(state.copyWith(textScale: to));
  }

  void _save(Prefs prefs) {
    state = prefs;
    final storage = ref.read(storageProvider);
    storage.writePrefs(
      PrefsData(
        theme: switch (prefs.theme) {
          ThemeMode.dark => prefs.darkStyle,
          ThemeMode.light => prefs.lightStyle,
          ThemeMode.system => 'system',
        },
        sidebarHidden: prefs.sidebarHidden,
        textScale: prefs.textScale,
        bell: prefs.bell,
        thinking: prefs.thinking,
        engineFolder: prefs.engineFolder,
        speedHighlighted: prefs.speedHighlighted,
        showSpeed: prefs.showSpeed,
        stateLimitGiB: prefs.stateLimitGiB,
        soundName: prefs.soundName,
        soundFile: prefs.soundFile,
        shareBenchmarks: prefs.shareBenchmarks,
        vramHeadroomGiB: prefs.vramHeadroomGiB,
        vramHeadroom: prefs.vramHeadroom,
        thinkingChoices: prefs.thinkingChoices,
        starReplies: prefs.starReplies,
        starCardClosed: prefs.starCardClosed,
        keepAwake: prefs.keepAwake,
        backgroundNotifications: prefs.backgroundNotifications,
        jobsPanelWidth: prefs.jobsPanelWidth,
        undoLimitBytes: prefs.undoLimitBytes,
        undoSkipPatterns: prefs.undoSkipPatterns,
        disabledSkills: prefs.disabledSkills,
        disabledSkillsByProject: prefs.disabledSkillsByProject,
        slashRecents: prefs.slashRecents,
      ),
    );
  }
}

/// The star card shows after this many finished replies ever.
const starCardAfter = 3;

final prefsProvider = NotifierProvider<PrefsNotifier, Prefs>(PrefsNotifier.new);
