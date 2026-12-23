import 'package:flutter/foundation.dart';

/// How far one part of the setup is ([missing]: it was there before and is gone; the user starts its download).
enum PartPhase { waiting, missing, working, done, failed }

/// One part of the setup: its phase, how much of its download came (0..1, null when not known) and, when it failed,
/// why.
@immutable
class SetupPart {
  const SetupPart(this.phase, {this.fraction, this.message});

  const SetupPart.waiting() : this(PartPhase.waiting);

  final PartPhase phase;
  final double? fraction;
  final String? message;

  bool get done => phase == PartPhase.done;
}

/// Git on this PC: found, missing (with whether the app can install it here), being installed, or its install did not
/// finish.
enum GitPhase { checking, present, missing, installing, failed }

/// What the harness needs besides the engine, as the setup step shows it: the assistant's tools (Node, ripgrep, uv,
/// one download), Python (set up by uv) and Git (the PC's own). The setup in the background fills it; the step lists
/// it and closes only when all of it is there ([complete]).
@immutable
class SetupStatus {
  const SetupStatus({
    this.tools = const SetupPart.waiting(),
    this.python = const SetupPart.waiting(),
    this.git = GitPhase.checking,
    this.canInstallGit = false,
    this.gitMessage,
    this.looked = false,
  });

  final SetupPart tools;
  final SetupPart python;
  final GitPhase git;

  /// The app can install Git here (Linux with a package manager it knows).
  final bool canInstallGit;

  /// Why the last Git install did not finish.
  final String? gitMessage;

  /// The setup has looked at everything at least once (until then nothing can be judged missing).
  final bool looked;

  bool get complete => tools.done && python.done && git == GitPhase.present;

  /// Whether the setup still checks what is there (nothing to show yet).
  bool get checking => !looked;

  SetupStatus copyWith({
    SetupPart? tools,
    SetupPart? python,
    GitPhase? git,
    bool? canInstallGit,
    String? gitMessage,
    bool? looked,
  }) => SetupStatus(
    tools: tools ?? this.tools,
    python: python ?? this.python,
    git: git ?? this.git,
    canInstallGit: canInstallGit ?? this.canInstallGit,
    gitMessage: gitMessage,
    looked: looked ?? this.looked,
  );
}

/// The setup's status, kept by the harness manager; [retry] runs a missing or failed part, [installGit] asks the system to
/// install Git (both set by the setup).
class SetupProgress extends ValueNotifier<SetupStatus> {
  SetupProgress() : super(const SetupStatus());

  /// Gets a missing part, or runs a failed one again (the tools' download, Python).
  VoidCallback? retry;

  /// Installs Git through the system's package manager and its own password window, then looks again.
  Future<void> Function()? installGit;

  /// Looks again whether Git is there (after the user installed it some other way).
  Future<void> Function()? checkGit;

  void update(SetupStatus Function(SetupStatus s) change) => value = change(value);
}
