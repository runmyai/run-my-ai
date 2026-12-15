import 'dart:convert';
import 'dart:io';

/// What the Store remembers: the downloaded files and the picked one.
class LibraryData {
  const LibraryData({this.downloaded = const {}, this.picked, this.contextLength});

  final Set<String> downloaded;
  final String? picked;

  /// The context length last picked; null: none yet.
  final int? contextLength;
}

/// The user's display choices.
class PrefsData {
  const PrefsData({
    this.theme = 'system',
    this.sidebarHidden = false,
    this.textScale = 1,
    this.bell = true,
    this.soundName,
    this.soundFile,
    this.thinking = false,
    this.engineFolder,
    this.speedHighlighted = false,
    this.showSpeed = false,
    this.stateLimitGiB = defaultStateLimitGiB,
    this.shareBenchmarks = true,
    this.vramHeadroomGiB,
    this.vramHeadroom = const {},
    this.thinkingChoices = const {},
    this.starReplies = 0,
    this.starCardClosed = false,
    this.harnessBundlePath,
    this.keepAwake = true,
    this.backgroundNotifications = true,
    this.jobsPanelWidth = 300,
    this.safetySwitches = const [],
    this.safetyOffline = false,
    this.safetyAlwaysAllow = const [],
    this.safetyModes = const {},
    this.undoLimitBytes = defaultUndoLimitBytes,
    this.undoSkipPatterns = const [],
  });

  static const defaultStateLimitGiB = 10.0;

  /// The most all chats' undo stores may take together, unless Settings picks another.
  static const defaultUndoLimitBytes = 2000000000;

  /// 'system', 'light' or 'dark'.
  final String theme;
  final bool sidebarHidden;

  /// How big the text is (Ctrl+= / Ctrl+-): 1 is normal.
  final double textScale;

  /// A sound plays when a reply finishes (the bell in the top row).
  final bool bell;

  /// The user's own sound for it: the name of the file they chose, and its copy in the data folder (a path
  /// relative to it); null: the sound the app comes with.
  final String? soundName;
  final String? soundFile;

  /// The one on / off thinking setting older versions kept for every model: a model without its own choice in
  /// [thinkingChoices] starts from it.
  final bool thinking;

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

  /// The one value older versions saved for the graphics card memory left free: read as the value of every card that has none
  /// of its own, kept as it is, never written new.
  final double? vramHeadroomGiB;

  /// The graphics card memory left free on each card, by the card's key (lib/engine/tuning.dart, [cardKeys]).
  final Map<String, double> vramHeadroom;

  /// Each model's thinking, by model id, as last picked: 'off', 'on', or one of its levels.
  final Map<String, String> thinkingChoices;

  /// Finished replies counted toward the star card (up to the count it shows after), and whether it was closed for good.
  final int starReplies;
  final bool starCardClosed;

  /// Development setting: the folder holding the built harness bundle (`cli.js`) to run; null: the
  /// `RUNMYAI_HARNESS_BUNDLE` environment variable, else the `harness/` folder next to the app's executable
  /// (see harnessBundleFolder in lib/harness/harness_setup.dart). Release packaging replaces it.
  final String? harnessBundlePath;

  /// Keep the PC awake while the model works or any background job runs.
  final bool keepAwake;

  /// Show system pop-ups and sidebar dots for finished/needs-you moments while the app is in the background.
  final bool backgroundNotifications;
  /// The remembered width of the right (jobs) panel.
  final double jobsPanelWidth;

  /// The sixteen safety switches as saved ('free' / 'asks', switch 1 first); empty: the defaults.
  final List<String> safetySwitches;

  /// Whether the safe workspace's offline mode is on.
  final bool safetyOffline;

  /// The Always-allow entries ({kind, value} pairs), as saved.
  final List<({String kind, String value})> safetyAlwaysAllow;

  /// Each chat's safety mode by chat id, as saved (the wire words).
  final Map<String, String> safetyModes;

  /// The most all chats' undo stores (shadow repos and outside backups) may take together.
  final int undoLimitBytes;

  /// The user's own extra folders undo skips (one gitignore-style pattern each).
  final List<String> undoSkipPatterns;

  /// This with the settings the command-line program changes; every other one kept as it is.
  PrefsData withSettings({
    String? Function()? engineFolder,
    bool? shareBenchmarks,
    Map<String, double>? vramHeadroom,
  }) => PrefsData(
    theme: theme,
    sidebarHidden: sidebarHidden,
    textScale: textScale,
    bell: bell,
    soundName: soundName,
    soundFile: soundFile,
    thinking: thinking,
    engineFolder: engineFolder != null ? engineFolder() : this.engineFolder,
    speedHighlighted: speedHighlighted,
    showSpeed: showSpeed,
    stateLimitGiB: stateLimitGiB,
    shareBenchmarks: shareBenchmarks ?? this.shareBenchmarks,
    vramHeadroomGiB: vramHeadroomGiB,
    vramHeadroom: vramHeadroom ?? this.vramHeadroom,
    thinkingChoices: thinkingChoices,
    starReplies: starReplies,
    starCardClosed: starCardClosed,
    harnessBundlePath: harnessBundlePath,
    keepAwake: keepAwake,
    backgroundNotifications: backgroundNotifications,
    jobsPanelWidth: jobsPanelWidth,
    safetySwitches: safetySwitches,
    safetyOffline: safetyOffline,
    safetyAlwaysAllow: safetyAlwaysAllow,
    safetyModes: safetyModes,
    undoLimitBytes: undoLimitBytes,
    undoSkipPatterns: undoSkipPatterns,
  );

  /// This with the safety settings changed; every other one kept as it is.
  PrefsData copyWithSafety({
    List<String>? switches,
    bool? offline,
    List<({String kind, String value})>? alwaysAllow,
    Map<String, String>? modes,
  }) => PrefsData(
    theme: theme,
    sidebarHidden: sidebarHidden,
    textScale: textScale,
    bell: bell,
    soundName: soundName,
    soundFile: soundFile,
    thinking: thinking,
    engineFolder: engineFolder,
    speedHighlighted: speedHighlighted,
    showSpeed: showSpeed,
    stateLimitGiB: stateLimitGiB,
    shareBenchmarks: shareBenchmarks,
    vramHeadroomGiB: vramHeadroomGiB,
    vramHeadroom: vramHeadroom,
    thinkingChoices: thinkingChoices,
    starReplies: starReplies,
    starCardClosed: starCardClosed,
    harnessBundlePath: harnessBundlePath,
    keepAwake: keepAwake,
    backgroundNotifications: backgroundNotifications,
    jobsPanelWidth: jobsPanelWidth,
    safetySwitches: switches ?? safetySwitches,
    safetyOffline: offline ?? safetyOffline,
    safetyAlwaysAllow: alwaysAllow ?? safetyAlwaysAllow,
    safetyModes: modes ?? safetyModes,
    undoLimitBytes: undoLimitBytes,
    undoSkipPatterns: undoSkipPatterns,
  );
}

/// Where the window was when it was last moved or resized: its normal size and place (also kept
/// while maximized, so un-maximizing brings it back) and whether it was maximized.
class WindowData {
  const WindowData({required this.width, required this.height, this.x, this.y, this.maximized = false});

  final double width;
  final double height;

  /// Null where the app cannot choose its own place (Linux on Wayland).
  final double? x;
  final double? y;
  final bool maximized;

  WindowData withMaximized(bool maximized) =>
      WindowData(width: width, height: height, x: x, y: y, maximized: maximized);
}

/// The app's saved data, as small JSON files in the app's data folder:
///   settings.json      theme, whether the sidebar is hidden, the text size, the bell and its sound
///   sounds/            the user's own reply-finished sound (a copy of the file they chose)
///   drafts.json        the unsent text in each chat's message box (and in each section's new chat)
///   window.json        the window's size, place and maximized state
///   library.json       downloaded model files and the picked one
///   folds.json         the chat list's folded groups, by section
///   first_run.json     which first-start screens and hints have been seen
///   chat_lines.json    the lines under the message box: the first day of use, the links clicked, the usual reply speeds
///   serve.json         the Serve panel's setup: who can connect, the ports and the API key
///   serve_doors.json   the doors held on the router while hosting on the internet
///   serve-certificate  the certificate for hosting on the internet, and its Let's Encrypt account key
///   power_limits.json  the highest power limit each graphics card has been given (the Benchmark page's bars)
///   chat-index.db      the index of the chats (the list and the search), made from the chat files
///   benchmarks.db      the Benchmark page's history of runs
/// The chats themselves are files in the chats folder ([chatsDir], lib/data/chat_db.dart).
class Storage {
  Storage(this.dir) {
    dir.createSync(recursive: true);
  }

  final Directory dir;

  /// The data folder RUNMYAI_DATA_DIR names (tests, test copies of the app); null when it is not set.
  static Directory? customDir(Map<String, String> env) {
    final custom = env['RUNMYAI_DATA_DIR'];
    return custom == null || custom.isEmpty ? null : Directory(custom);
  }

  /// The app's id, which names its data folder on Linux.
  static const appId = 'com.runmyai.runmyai';

  /// The app's data folder on Linux, as the window app's system library has always named it, so the app and the
  /// command-line program find the same one: the folder named by [appId] in XDG_DATA_HOME (else ~/.local/share),
  /// or, when only that one exists, the folder named by the program (early versions).
  static Directory linuxDataDir(Map<String, String> env) {
    final xdg = env['XDG_DATA_HOME'];
    final home = xdg != null && xdg.isNotEmpty ? xdg : '${env['HOME'] ?? ''}/.local/share';
    final byId = Directory('$home/$appId');
    if (byId.existsSync()) return byId;
    final legacy = Directory('$home/runmyai');
    return legacy.existsSync() ? legacy : byId;
  }

  String _path(String name) => '${dir.path}${Platform.pathSeparator}$name';

  /// The folder the chats are saved in, one file each: "chats" in the data folder.
  Directory get chatsDir => Directory(_path('chats'));

  PrefsData readPrefs() {
    final json = _readJson(File(_path('settings.json')));
    if (json == null) return const PrefsData();
    return PrefsData(
      theme: json['theme'] as String? ?? 'system',
      sidebarHidden: json['sidebarHidden'] as bool? ?? false,
      textScale: (json['textScale'] as num?)?.toDouble() ?? 1,
      bell: json['bell'] as bool? ?? true,
      soundName: json['soundName'] as String?,
      soundFile: json['soundFile'] as String?,
      thinking: json['thinking'] as bool? ?? false,
      engineFolder: json['engineFolder'] as String?,
      speedHighlighted: json['speedHighlighted'] as bool? ?? false,
      showSpeed: json['showSpeed'] as bool? ?? false,
      stateLimitGiB: (json['stateLimitGiB'] as num?)?.toDouble() ?? PrefsData.defaultStateLimitGiB,
      shareBenchmarks: json['shareBenchmarks'] as bool? ?? true,
      vramHeadroomGiB: (json['vramHeadroomGiB'] as num?)?.toDouble(),
      vramHeadroom: {
        for (final MapEntry(:key, :value) in (json['vramHeadroom'] as Map? ?? const {}).entries)
          if (value is num) '$key': value.toDouble(),
      },
      thinkingChoices: {
        for (final MapEntry(:key, :value) in (json['thinkingChoices'] as Map? ?? const {}).entries)
          if (value is String) '$key': value,
      },
      starReplies: json['starReplies'] as int? ?? 0,
      starCardClosed: json['starCardClosed'] as bool? ?? false,
      harnessBundlePath: json['harnessBundlePath'] as String?,
      keepAwake: json['keepAwake'] as bool? ?? true,
      backgroundNotifications: json['backgroundNotifications'] as bool? ?? true,
      jobsPanelWidth: (json['jobsPanelWidth'] as num?)?.toDouble() ?? 300,
      safetySwitches: [for (final v in json['safetySwitches'] as List? ?? const []) if (v is String) v],
      safetyOffline: json['safetyOffline'] as bool? ?? false,
      safetyAlwaysAllow: [
        for (final e in json['safetyAlwaysAllow'] as List? ?? const [])
          if (e is Map && e['kind'] is String && e['value'] is String)
            (kind: e['kind'] as String, value: e['value'] as String),
      ],
      safetyModes: {
        for (final MapEntry(:key, :value) in (json['safetyModes'] as Map? ?? const {}).entries)
          if (value is String) '$key': value,
      },
      undoLimitBytes: (json['undoLimitBytes'] as num?)?.toInt() ?? PrefsData.defaultUndoLimitBytes,
      undoSkipPatterns: [
        for (final p in json['undoSkipPatterns'] as List? ?? const [])
          if (p is String) p,
      ],
    );
  }

  void writePrefs(PrefsData data) => _writeJson(File(_path('settings.json')), {
    'theme': data.theme,
    'sidebarHidden': data.sidebarHidden,
    'textScale': data.textScale,
    'bell': data.bell,
    'soundName': data.soundName,
    'soundFile': data.soundFile,
    'thinking': data.thinking,
    'engineFolder': data.engineFolder,
    'speedHighlighted': data.speedHighlighted,
    'showSpeed': data.showSpeed,
    'stateLimitGiB': data.stateLimitGiB,
    'shareBenchmarks': data.shareBenchmarks,
    if (data.vramHeadroomGiB != null) 'vramHeadroomGiB': data.vramHeadroomGiB,
    if (data.vramHeadroom.isNotEmpty) 'vramHeadroom': data.vramHeadroom,
    if (data.thinkingChoices.isNotEmpty) 'thinkingChoices': data.thinkingChoices,
    if (data.starReplies != 0) 'starReplies': data.starReplies,
    if (data.starCardClosed) 'starCardClosed': true,
    if (data.harnessBundlePath != null) 'harnessBundlePath': data.harnessBundlePath,
    if (!data.keepAwake) 'keepAwake': false,
    if (!data.backgroundNotifications) 'backgroundNotifications': false,
    'jobsPanelWidth': data.jobsPanelWidth,
    if (data.safetySwitches.isNotEmpty) 'safetySwitches': data.safetySwitches,
    if (data.safetyOffline) 'safetyOffline': true,
    if (data.safetyAlwaysAllow.isNotEmpty)
      'safetyAlwaysAllow': [for (final a in data.safetyAlwaysAllow) {'kind': a.kind, 'value': a.value}],
    if (data.safetyModes.isNotEmpty) 'safetyModes': data.safetyModes,
    'undoLimitBytes': data.undoLimitBytes,
    if (data.undoSkipPatterns.isNotEmpty) 'undoSkipPatterns': data.undoSkipPatterns,
  });

  WindowData? readWindow() {
    final json = _readJson(File(_path('window.json')));
    final width = json?['width'];
    final height = json?['height'];
    if (json == null || width is! num || height is! num) return null;
    return WindowData(
      width: width.toDouble(),
      height: height.toDouble(),
      x: (json['x'] as num?)?.toDouble(),
      y: (json['y'] as num?)?.toDouble(),
      maximized: json['maximized'] as bool? ?? false,
    );
  }

  void writeWindow(WindowData data) => _writeJson(File(_path('window.json')), {
    'width': data.width,
    'height': data.height,
    'x': data.x,
    'y': data.y,
    'maximized': data.maximized,
  });

  LibraryData readLibrary() {
    final json = _readJson(File(_path('library.json')));
    if (json == null) return const LibraryData();
    return LibraryData(
      downloaded: {for (final id in json['downloaded'] as List? ?? const []) id as String},
      picked: json['picked'] as String?,
      contextLength: json['contextLength'] as int?,
    );
  }

  void writeLibrary(LibraryData data) =>
      _writeJson(File(_path('library.json')), {
        'downloaded': data.downloaded.toList(),
        'picked': data.picked,
        'contextLength': data.contextLength,
      });

  /// The folded groups of the chat list, by section ("chat", "code"): "pinned" or a day ("2026-10-30").
  Map<String, List<String>> readFolds() {
    final json = _readJson(File(_path('folds.json'))) ?? const {};
    return {
      for (final e in json.entries)
        if (e.value is List)
          e.key: [
            for (final v in e.value! as List)
              if (v is String) v,
          ],
    };
  }

  void writeFolds(Map<String, List<String>> folds) => _writeJson(File(_path('folds.json')), folds);

  /// The drafts, by chat id ("new:chat" / "new:code" for each section's new chat).
  Map<String, String> readDrafts() {
    final json = _readJson(File(_path('drafts.json'))) ?? const {};
    return {
      for (final e in json.entries)
        if (e.value is String) e.key: e.value! as String,
    };
  }

  void writeDrafts(Map<String, String> drafts) => _writeJson(File(_path('drafts.json')), drafts);

  /// Which first-start screens have been seen, as written by [writeFirstRun].
  Map<String, Object?> readFirstRun() => _readJson(File(_path('first_run.json'))) ?? const {};

  void writeFirstRun(Map<String, Object?> seen) => _writeJson(File(_path('first_run.json')), seen);

  /// What the lines under the message box go by, as written by [writeChatLines].
  Map<String, Object?> readChatLines() => _readJson(File(_path('chat_lines.json'))) ?? const {};

  void writeChatLines(Map<String, Object?> lines) => _writeJson(File(_path('chat_lines.json')), lines);

  /// Each model's engine profiles, as written by [writeProfiles].
  Map<String, Object?> readProfiles() => _readJson(File(_path('profiles.json'))) ?? const {};

  void writeProfiles(Map<String, Object?> profiles) => _writeJson(File(_path('profiles.json')), profiles);

  /// What the Benchmark tab was last set to, as written by [writeBenchmarkSetup]; null: never set.
  Map<String, Object?>? readBenchmarkSetup() => _readJson(File(_path('benchmark.json')));

  void writeBenchmarkSetup(Map<String, Object?> setup) => _writeJson(File(_path('benchmark.json')), setup);

  /// The highest power limit each graphics card has been given on this PC, by the card's name, as written by
  /// [writePowerLimits].
  Map<String, double> readPowerLimits() => {
    for (final e in (_readJson(File(_path('power_limits.json'))) ?? const {}).entries)
      if (e.value is num) e.key: (e.value! as num).toDouble(),
  };

  void writePowerLimits(Map<String, double> limits) => _writeJson(File(_path('power_limits.json')), limits);

  /// [readServeSetup] found serve.json damaged: it was kept as serve.json.bad, and the setup starts afresh.
  var serveSetupReset = false;

  /// What Serve was last set to (port, keys, who can connect...), as written by [writeServeSetup]; null: never set, or
  /// the file could not be read (then it is kept as serve.json.bad and [serveSetupReset] is set).
  Map<String, Object?>? readServeSetup() {
    final f = File(_path('serve.json'));
    final json = _readJson(f);
    if (json == null && f.existsSync()) {
      serveSetupReset = true;
      try {
        f.renameSync('${f.path}.bad');
      } on FileSystemException {
        // it stays; the fresh setup is written over it
      }
    }
    return json;
  }

  /// The file holds the API keys: only this user may read it.
  void writeServeSetup(Map<String, Object?> setup) => _writeJson(File(_path('serve.json')), setup, private: true);

  /// The doors held on the router while hosting on the internet (records of RouterDoors.saved); left behind only when
  /// the app ended without closing them.
  List<Object?> readServeDoors() => switch (_readJson(File(_path('serve_doors.json')))?['doors']) {
    final List<Object?> doors => doors,
    _ => const [],
  };

  void writeServeDoors(List<Map<String, Object?>> doors) {
    final f = File(_path('serve_doors.json'));
    if (doors.isNotEmpty) return _writeJson(f, {'doors': doors});
    if (f.existsSync()) f.deleteSync();
  }

  /// The messages waiting to be sent, by chat.
  /// The messages waiting in each chat, as saved: each a text, or a map with its text and attachments.
  Map<String, List<Object>> readQueues() {
    final json = _readJson(File(_path('queues.json'))) ?? const {};
    return {
      for (final e in json.entries)
        if (e.value is List) e.key: [for (final m in e.value! as List) if (m is String || m is Map) m as Object],
    };
  }

  void writeQueues(Map<String, List<Object>> queues) => _writeJson(File(_path('queues.json')), queues);

  /// A JSON object file; null when there is none or it does not read (not JSON, not an object, not UTF-8, no access).
  Map<String, Object?>? _readJson(File f) {
    if (!f.existsSync()) return null;
    try {
      return switch (jsonDecode(f.readAsStringSync())) {
        final Map<String, Object?> json => json,
        _ => null,
      };
    } on Object {
      return null;
    }
  }

  /// Writes a temporary file first and renames it, so a crash never leaves a half-written file.
  void _writeJson(File f, Object json, {bool private = false}) {
    final tmp = File('${f.path}.tmp');
    if (private && !Platform.isWindows) {
      // Made empty and closed to other users first, so what is written is never readable by them.
      tmp.writeAsBytesSync(const []);
      try {
        Process.runSync('chmod', ['600', tmp.path]);
      } on ProcessException {
        // no chmod here: the file keeps the system's usual rights
      }
    }
    tmp.writeAsStringSync(jsonEncode(json), flush: true);
    tmp.renameSync(f.path);
  }
}
