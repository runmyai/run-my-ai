import 'package:flutter/foundation.dart';

import '../system/downloads.dart';

/// How far one part of the setup is ([missing]: nothing is downloaded or installed before the user's click).
enum PartPhase { waiting, missing, working, done, failed }

/// One part of the setup: its phase, how much of its download came (null when not known; kept while it is paused, as
/// [PartPhase.missing], and once it is done) and, when it failed, why.
@immutable
class SetupPart {
  const SetupPart(this.phase, {this.progress, this.message});

  const SetupPart.waiting() : this(PartPhase.waiting);

  final PartPhase phase;
  final DownloadProgress? progress;
  final String? message;

  bool get done => phase == PartPhase.done;
}

/// Git on this PC: found, missing (with whether the app can install it here), being installed, or its install did not
/// finish.
enum GitPhase { checking, present, missing, installing, failed }

/// What the harness needs besides the engine, as the setup step shows it: the assistant's tools (Node, ripgrep, uv),
/// Python (it comes in the same download, counted on its own, and is then set up by uv) and Git (the PC's own, or on
/// Windows one in the same download). The setup in the background fills it; the step lists
/// it and closes only when all of it is there ([complete]).
@immutable
class SetupStatus {
  const SetupStatus({
    this.tools = const SetupPart.waiting(),
    this.python = const SetupPart.waiting(),
    this.git = GitPhase.checking,
    this.canInstallGit = false,
    this.gitMessage,
    this.gitProgress,
    this.looked = false,
  });

  final SetupPart tools;
  final SetupPart python;
  final GitPhase git;

  /// The app can install Git here (Linux with a package manager it knows; Windows).
  final bool canInstallGit;

  /// Why the last Git install did not finish.
  final String? gitMessage;

  /// How much of Git's download came (Windows; null where the system installs it). Kept while it is paused.
  final DownloadProgress? gitProgress;

  /// All of Git that has to be downloaded is there.
  bool get gitFetched => gitProgress == null || git == GitPhase.present || _fetched(gitProgress);

  static bool _fetched(DownloadProgress? p) => p != null && p.total > 0 && p.done >= p.total;

  /// The setup has looked at everything at least once (until then nothing can be judged missing).
  final bool looked;

  bool get complete => tools.done && python.done && git == GitPhase.present;

  /// Archives of the tools or of Python are being downloaded, or were stopped by a pause.
  bool get downloading =>
      (tools.phase == PartPhase.working && !_fetched(tools.progress)) ||
      ((tools.done || tools.phase == PartPhase.working) &&
          python.phase == PartPhase.waiting &&
          !_fetched(python.progress)) ||
      (git == GitPhase.installing && !gitFetched);
  bool get paused =>
      (tools.phase == PartPhase.missing && tools.progress != null) ||
      (python.phase == PartPhase.missing && python.progress != null) ||
      (git == GitPhase.missing && gitProgress != null);

  /// Whether the setup still checks what is there (nothing to show yet).
  bool get checking => !looked;

  SetupStatus copyWith({
    SetupPart? tools,
    SetupPart? python,
    GitPhase? git,
    bool? canInstallGit,
    String? gitMessage,
    DownloadProgress? gitProgress,
    bool? looked,
  }) => SetupStatus(
    tools: tools ?? this.tools,
    python: python ?? this.python,
    git: git ?? this.git,
    canInstallGit: canInstallGit ?? this.canInstallGit,
    gitMessage: gitMessage,
    gitProgress: gitProgress ?? this.gitProgress,
    looked: looked ?? this.looked,
  );
}

/// The setup's status, kept by the harness manager; [start] gets what is missing, [installGit] asks the system to install
/// Git (set by the setup).
class SetupProgress extends ValueNotifier<SetupStatus> {
  SetupProgress() : super(const SetupStatus());

  /// The user's click: gets the tools and Python as far as they are missing (a failed or paused download goes on).
  VoidCallback? start;

  /// Stops the tools' download; what came stays, and [start] goes on from there.
  VoidCallback? pause;

  /// Installs Git through the system's package manager and its own password window (on Windows: gets the app's own),
  /// then looks again.
  Future<void> Function()? installGit;

  /// Looks again whether Git is there (after the user installed it some other way).
  Future<void> Function()? checkGit;

  void update(SetupStatus Function(SetupStatus s) change) => value = change(value);
}
