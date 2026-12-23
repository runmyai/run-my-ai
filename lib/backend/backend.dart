import '../data/models.dart';
import '../data/storage.dart' show PrefsData;
import '../engine/commands.dart';
import '../engine/engine_process.dart';
import '../system/watch.dart';

/// The context length of a fresh install, in tokens.
const defaultContextLength = 65536;

/// What happens while a reply is being written.
sealed class ReplyEvent {
  const ReplyEvent();
}

/// A piece of the reply itself.
class ReplyText extends ReplyEvent {
  const ReplyText(this.text);
  final String text;
}

/// A piece of what the model thinks before it answers.
class ReplyThinking extends ReplyEvent {
  const ReplyThinking(this.text);
  final String text;
}

/// How fast the reply is being written, in tokens a second. [live]: right now; [average]: over the reply so far.
class ReplySpeed extends ReplyEvent {
  const ReplySpeed({this.live, this.average, this.predicted});
  final double? live;
  final double? average;

  /// Tokens written so far this reply (the context ring's live writing count).
  final int? predicted;
}

/// The reply has ended by itself. [timings]: the engine's own numbers for it.
class ReplyDone extends ReplyEvent {
  const ReplyDone(this.timings, {this.wordMillis = const [], this.finishReason});
  final Map<String, Object?> timings;

  /// The time each word took as the engine counted it, in milliseconds; empty when it did not give them per word.
  final List<double> wordMillis;

  /// Why it ended: `stop` (the model stopped) or `length` (the longest allowed reply was reached).
  final String? finishReason;
}

/// A user message arrived inside the run (steering delivered, or a follow-up starting): the reply being
/// written is closed and [text] (what the model was sent) becomes its own message on screen.
class ReplyUserMessage extends ReplyEvent {
  const ReplyUserMessage(this.text);
  final String text;
}

/// A later assistant message starts in the same run (the reply to that user message): a new bubble opens.
/// [interrupted]: the reply before it was cut by the steering (shown with the Interrupted mark).
class ReplyNextMessage extends ReplyEvent {
  const ReplyNextMessage({this.interrupted = false});
  final bool interrupted;
}

/// A step the model is writing right now, before it runs ([name]: its tool; [argsJson]: its arguments so far, as
/// written; [callId]: its call); a draft with no [name] ends the one being written.
class ReplyToolDraft extends ReplyEvent {
  const ReplyToolDraft({this.callId, this.name, this.argsJson = ''});
  final String? callId;
  final String? name;
  final String argsJson;
}

/// The chat's real size after one engine request of the reply ([tokens]: its prompt and what it wrote).
class ReplyContext extends ReplyEvent {
  const ReplyContext(this.tokens);
  final int tokens;
}

/// How far the engine is in reading the prompt: [processed] of [total] tokens (the [cached] ones were not read again),
/// [millis] after it began. Only when the request asks for it ([EngineRun.reportProgress]).
class ReplyProgress extends ReplyEvent {
  const ReplyProgress({required this.processed, required this.total, this.cached = 0, this.millis = 0});
  final int processed;
  final int total;
  final int cached;
  final int millis;
}

/// A tool call started while the reply is written (the step block's rows come from these).
class ReplyToolStart extends ReplyEvent {
  const ReplyToolStart({required this.callId, required this.name, required this.label, this.argsText = '', this.args});

  final String callId;
  final String name;
  final String label;

  /// The call's main input as one line (path, command, query…), for detail lines.
  final String argsText;
  final Map<String, Object?>? args;
}

/// A running tool call produced more output (its partial result so far).
class ReplyToolUpdate extends ReplyEvent {
  const ReplyToolUpdate({required this.callId, this.resultText, this.details});

  final String callId;

  /// The partial output text, when the tool reports any; null when it reports none yet.
  final String? resultText;
  final Map<String, Object?>? details;
}

/// A tool call ended: its result text, whether it failed, and its tool-specific details.
class ReplyToolEnd extends ReplyEvent {
  const ReplyToolEnd({
    required this.callId,
    required this.name,
    required this.label,
    this.resultText = '',
    this.isError = false,
    this.details,
    this.durationMs,
  });

  final String callId;
  final String name;
  final String label;
  final String resultText;
  final bool isError;
  final Map<String, Object?>? details;

  /// How long the tool itself took, when the harness measured it.
  final int? durationMs;
}

/// A compaction (automatic or manual) started or ended while the reply is written.
class ReplyCompacting extends ReplyEvent {
  const ReplyCompacting(this.active, {this.reading = false, this.compacted = false});
  final bool active;

  /// Its last part: the model reads the shortened chat.
  final bool reading;

  /// It ended and the chat was made shorter.
  final bool compacted;
}

/// The reply failed and is being tried again by itself ([attempt] of [maxAttempts]); [active] false: the retrying ended.
class ReplyRetry extends ReplyEvent {
  const ReplyRetry(this.attempt, this.maxAttempts, {this.active = true});
  final int attempt;
  final int maxAttempts;
  final bool active;
}

/// The model is being loaded before it can answer.
class ReplyLoading extends ReplyEvent {
  const ReplyLoading(this.modelName);
  final String modelName;
}

/// The model is loaded.
class ReplyLoaded extends ReplyEvent {
  const ReplyLoaded();
}

/// How to run a model: the engine's flags, the context length they set, the memory cap and the graphics card headroom.
class EngineRun {
  const EngineRun({
    required this.flags,
    required this.contextLength,
    this.memoryCapGiB,
    this.vramHeadroom = const VramHeadroom(),
    this.kvCardShare = PrefsData.defaultKvCardShare,
    this.keepState = true,
    this.reportProgress = false,
    this.addedFlags = '',
  });

  final String flags;
  final int contextLength;

  /// Null: all the RAM but 1 GB.
  final double? memoryCapGiB;

  /// The graphics card memory left free on each card.
  final VramHeadroom vramHeadroom;

  /// For a model whose KV cache can live partly on the drive: the percent kept on the graphics card.
  final int kvCardShare;

  /// What a request asks besides the chat (these do not change how the engine starts): whether the engine saves the
  /// conversation's state when the reply ends, and whether it reports how far it is in reading the prompt.
  final bool keepState;
  final bool reportProgress;

  /// Flags the benchmark adds on top of the command the engine is started with (the Auto command keeps only the
  /// user's choices from [flags], so these would be lost there).
  final String addedFlags;

  EngineRun withFlags(String flags) => EngineRun(
    flags: flags,
    contextLength: contextLength,
    memoryCapGiB: memoryCapGiB,
    vramHeadroom: vramHeadroom,
    kvCardShare: kvCardShare,
    keepState: keepState,
    reportProgress: reportProgress,
    addedFlags: addedFlags,
  );

  /// The run of a benchmark, with [added] flags on top of its command.
  EngineRun forBenchmark({String added = ''}) => EngineRun(
    flags: flags,
    contextLength: contextLength,
    memoryCapGiB: memoryCapGiB,
    vramHeadroom: vramHeadroom,
    kvCardShare: kvCardShare,
    keepState: false,
    reportProgress: true,
    addedFlags: added,
  );
}

/// Everything the app needs from the side that has the models.
abstract class Backend {
  Future<List<CatalogModel>> loadCatalog();

  /// Download progress from 0 to 1. Cancelling the subscription cancels the download.
  Stream<double> download(ModelFile file);

  Future<void> deleteDownload(ModelFile file);

  /// The reply to the last message, piece by piece. Cancelling the subscription stops it. [thinking]: the model
  /// thinks before it answers, for a model that can choose. Ends with an EngineFailure error if the engine fails.
  Stream<ReplyEvent> reply({
    required String chatId,
    required ModelFile model,
    required List<ChatMessage> messages,
    required EngineRun run,
    bool thinking = false,
    String? effort,
    int? maxTokens,
  });

  /// The commands [file] comes with, by context length.
  Map<int, String> autoCommands(ModelFile file);

  /// The longest context [file] can run with, as the model itself says.
  int maxContext(ModelFile file);
}

/// What the engine is doing.
enum EnginePhase { stopped, loading, ready }

class EngineState {
  const EngineState(this.phase, {this.modelId, this.run});

  final EnginePhase phase;

  /// The model file it is loading or running, and how.
  final String? modelId;
  final EngineRun? run;
}

/// A backend with an engine that can be started and watched from the Engine page.
abstract class EngineControl {
  Watchable<EngineState> get engineState;

  /// The engine's output, the most recent lines; [logChanged] tells when there is more.
  List<String> get logLines;
  Changes get logChanged;

  /// Loads [file] the way [run] says; with [restart], even if it is already loaded.
  Future<void> startEngine(ModelFile file, EngineRun run, {bool restart = false});

  Future<void> stopEngine();

  /// Deletes the chat's saved state and snapshots.
  Future<void> eraseChatState(String chatId);

  /// The chats whose saved states should be the last to go when the folder is full.
  Future<void> setPinnedChats(List<String> chatIds);

  /// The version the running engine reports about itself; null when no engine is running or it does not say.
  Future<String?> reportedVersion();
}

/// Vision limits reported by the running engine (`GET /props`).
class VisionCapabilities {
  const VisionCapabilities({
    this.visionReady = false,
    this.imageMaxTokens = 4096,
    this.patchAlign = 32,
  });

  /// True when the running engine was started with the model's vision file, so it is sent images.
  final bool visionReady;

  /// Per-image vision token ceiling reported by the engine (default 4096 for Qwen-VL).
  final int imageMaxTokens;

  /// Spatial pixel alignment reported by the engine (`patch_size * spatial_merge_size`, e.g. 32 for Qwen3-VL).
  final int patchAlign;
}

/// Whether images can be sent with a model, and if not, why.
enum ImageSupport {
  /// The model reads text only.
  none,

  /// The model can see images, but its vision file is not on this computer.
  missingFile,

  /// The engine cannot load the vision file only when a message has an image (an older engine).
  oldEngine,
  ready,
}

/// A backend whose engine can be sent images, for the models that can see them.
abstract class VisionControl {
  Watchable<VisionCapabilities> get visionCapabilities;

  /// Whether images can be sent with [file]'s model (looks at the disk and the engine's options: not for a build()).
  Future<ImageSupport> imageSupport(ModelFile file);
}

/// A backend that can tell more about its engine than the chat needs: what its program accepts and what it counts while
/// it runs. The Benchmark tab uses it; each part is optional, so a missing one only leaves its numbers out.
abstract class EngineInsight {
  /// Whether the engine's program lists [flag] among its options; false when that cannot be told.
  Future<bool> acceptsFlag(String flag);

  /// The running engine's counters (GET /moe-stream/stats) as a JSON map; null when it is not running or has no such
  /// route. [experts]: also how often each expert of each layer was used.
  Future<Map<String, Object?>?> liveStats({bool experts = false});

  /// The size and last change of the model file.
  Future<({int bytes, DateTime modified})?> modelFileInfo(ModelFile file);

  /// How many tokens the running engine counts in [text]; null when it cannot say.
  Future<int?> countTokens(String text);
}

/// The port asked for is already in use by another program.
class PortInUse extends EngineFailure {
  PortInUse(this.port) : super('Port $port is already in use by another program. Pick another port.');

  final int port;
}

/// A backend that can host a model for other programs on this computer (any tool that takes an OpenAI-compatible
/// server).
abstract class ServeControl {
  /// Stops whatever engine is running, then loads [file] the way [run] says and answers other programs on this
  /// computer's own address, at [port], under the model name [alias] and only with the key [apiKey]. Returns when the model is loaded. Throws [PortInUse] or an [EngineFailure]. [onEnded]: the engine ended
  /// later on its own (or another start replaced it), with the failure that says so. [saveStates] false: the
  /// conversations it answers are not saved on disk (other people's, on the network).
  Future<void> startServing(
    ModelFile file,
    EngineRun run, {
    required int port,
    required String alias,
    required String apiKey,
    bool saveStates = true,
    void Function(EngineFailure ended)? onEnded,
  });

  Future<void> stopServing();
}

/// A backend that measures this PC for each model with the autotuner. One result per model file and autotuner build
/// covers every context length and cache type; it is kept, and the engine starts with it.
abstract class TuneControl {
  /// The kept result for [file] while it still holds (the same model file and the same autotuner); null when there is
  /// none. `busy` in it: other programs kept the PC busy while it was measured.
  Map<String, dynamic>? savedTune(ModelFile file);

  /// Measures the PC for [file] again and keeps the result; null when the autotuner is missing or failed. Every engine
  /// start waits until it ends. The engine should not have [file] loaded meanwhile.
  Future<Map<String, dynamic>?> tune(ModelFile file);

  /// The model file being measured right now, also when the engine measures one by itself before its first load.
  Watchable<String?> get tuning;

  /// The graphics cards the engine can use, fastest first: separate cards of any size and make, or a built-in GPU the app
  /// uses as its card (empty: none). [key]: what the card's settings are saved under; [name]: as the engine lists it (empty
  /// before the autotuner's first run); [desc]: its full name (e.g. "NVIDIA GeForce RTX 4070"), empty when unknown.
  List<({String key, String name, String desc, int mib})> get cards;

  /// Whether the card in use is a built-in GPU that shares the RAM (no separate card): its memory is the RAM, so the
  /// engine runs with fixed memory (no elastic RAM) and Memory headroom is the only memory setting.
  bool get sharesRam;
}
