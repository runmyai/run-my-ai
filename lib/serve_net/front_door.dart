import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import '../data/models.dart' show SamplingSets;
import 'gate.dart';
import 'media_links.dart';
import 'router_doors.dart' show Network, inNetwork, isPublicAddress, ownNetworksV4;
import 'socket_over.dart';
import 'thinking.dart';

/// An address and a port to listen on.
typedef Listen = ({InternetAddress address, int port});

/// Headers that belong to one connection, not to the request or the reply, so they are never passed on (RFC 9110 7.6.1).
const _hopByHop = {
  'connection',
  'keep-alive',
  'proxy-connection',
  'proxy-authenticate',
  'proxy-authorization',
  'te',
  'trailer',
  'transfer-encoding',
  'upgrade',
};

/// POST paths that do not use the model (they read or steer a request that is running, or count tokens): they pass
/// at once instead of waiting their turn.
const _quick = {
  '/v1/chat/completions/control',
  '/v1/streams/lookup',
  '/v1/chat/completions/input_tokens',
  '/v1/responses/input_tokens',
  '/v1/messages/count_tokens',
  // the engine's own names for such calls (reachable on this PC only)
  '/chat/completions/input_tokens',
  '/responses/input_tokens',
  '/tokenize',
  '/detokenize',
  '/apply-template',
  '/props',
};

/// The pages other devices may ask for: the API itself, named one by one, so a page a newer engine adds is not open
/// to the network until it is added here. Left out on purpose: `/v1/stream`, `/v1/streams/lookup` and
/// `/v1/chat/completions/control` follow or steer a reply by a conversation's name; names are shared by every key,
/// so they would let one key read, stop or outlive another's reply (and keep the engine writing behind the queue's
/// back). `/v1/health` is answered by the door itself.
const _forOthers = {
  '/v1/models',
  '/v1/chat/completions',
  '/v1/completions',
  '/v1/responses',
  '/v1/messages',
  '/v1/embeddings',
  '/v1/rerank',
  '/v1/reranking',
  '/v1/audio/transcriptions',
  '/v1/chat/completions/input_tokens',
  '/v1/responses/input_tokens',
  '/v1/messages/count_tokens',
};

/// The pages whose replies may be streamed (server-sent events).
const _streamed = {'/v1/chat/completions', '/v1/completions', '/v1/responses', '/v1/messages'};

/// The pages of Anthropic's API: the door's own errors there take its form.
const _anthropicPages = {'/v1/messages', '/v1/messages/count_tokens'};

/// How the door's own answers to one request are written: the CORS headers, in Anthropic's error form, with hints for
/// SDKs whether to retry, and for an HTTP/1.0 caller (no chunked replies).
typedef _Style = ({Map<String, String> cors, bool anthropic, bool hints, bool http10});

/// The ways of asking the API uses; anything else is turned away.
const _methods = {'GET', 'HEAD', 'POST', 'DELETE'};

/// The small server other programs reach the model through: it passes the API (`/v1/...`) to the engine on 127.0.0.1,
/// after checking the key against [gate]'s keys and, for a new device, the host's answer. Requests that use the model
/// wait their turn in [gate], one at a time. The engine gets its own key instead, so the users' keys never reach it
/// and a key changed in [gate] takes effect at once. Plain http on this PC and the home network, https (with [start]'s
/// `tls`) on the internet. With `local` (this PC only) every path of the engine passes, as programs on this PC have
/// always reached it; other devices get the API's own pages only ([_forOthers]), so the engine's settings and files
/// stay out of reach.
///
/// Whatever a caller does (says nothing, stops half way, never reads its answer), it holds a place only for a
/// limited time: every wait on a caller has a time limit, and every connection is closed by the door itself.
class FrontDoor {
  FrontDoor._(this._enginePort, this._engineKey, this.gate, this._local, this._privateOnly, this._handshakeWait);

  int _enginePort;
  final String _engineKey;
  final ServeGate gate;
  final bool _local, _privateOnly;

  /// With [_privateOnly]: this PC's own IPv6 blocks (/64), as [callerOf] names them, and the IPv4 networks it is on.
  var _ownBlocks = <String>{};
  var _ownNets = <Network>[];
  final Duration _handshakeWait;
  final _ports = <int>[];
  final _closers = <Future<void> Function()>[];
  final _servers = <HttpServer>[];

  /// Connections still in their https handshake.
  final _handshakes = <RawSocket>{};
  SecurityContext? _tls;
  final _waits = KeyWaits();
  final _client = HttpClient()
    ..autoUncompress =
        false // the body is passed on as the engine sent it, with its own content-encoding
    ..userAgent = null
    ..connectionTimeout = const Duration(seconds: 5);

  /// Requests passed to the engine, and requests turned away for a wrong or missing key, since [start].
  int passed = 0, wrongKeys = 0;

  /// Requests being handled now (waiting their turn included), all together and per caller: a flood is turned away at
  /// once instead of piling up. Programs on this PC all come from one address, so there only the total counts.
  static const maxRequests = 64, maxPerCaller = 32;

  /// The largest request body passed on (a prompt with several images stays well under it), and the most kept in
  /// memory at once by all requests waiting their turn.
  static const maxBody = 100 << 20, maxHeld = 512 << 20;

  /// Connections open at once, all together and per caller: past it new ones are dropped at once, so a flood of
  /// connections (or ones left open and silent) cannot use up what the app itself needs to open files.
  static const maxOpen = 256, maxOpenPerCaller = 128;

  /// How long a new https connection has for its whole handshake.
  static const handshakeWait = Duration(seconds: 10);

  /// How long a caller may take nothing of its answer before it is dropped (its app was closed, its phone sleeps):
  /// while a reply is being written the model answers nobody else.
  static const writeWait = Duration(seconds: 60);

  /// How long a request's body has to arrive, before the second per 32 KiB it said it would send.
  static const bodyWait = Duration(seconds: 30);

  /// The most of one reply kept in memory for a caller who reads slower than the model writes, and of all replies
  /// together: the model is read at full speed and freed for the next request as soon as it is done, and past these
  /// the engine is read only as fast as the caller takes the reply.
  static const maxReplyBuffer = 64 << 20, maxReplyHeld = 256 << 20;

  /// How long a streamed request waits its turn before the door starts its reply with a line that it is still
  /// waiting, and how often that line comes then (apps with a short time limit would give up otherwise).
  static const waitNoteAfter = Duration(seconds: 5), waitNoteEvery = Duration(seconds: 15);

  int _active = 0, _held = 0, _open = 0, _replyHeld = 0;
  final _activePer = <String, int>{}, _openPer = <String, int>{}, _heldPer = <String, int>{};

  /// Starts listening on every address in [listen] (an IPv6 address listens for IPv6 only, so IPv4 and IPv6 can share a
  /// port). Fails, with nothing left listening, when any of them cannot be listened on. [idle]: how long a connection
  /// may stay open without a request; [privateOnly]: only callers on a private network are let in (a private address,
  /// as on a home network or a VPN, or one in this PC's own IPv6 block), never one from the internet; [handshake]:
  /// how long a new https connection has for its handshake; [writeLimit] and [bodyLimit]: [writeWait] and
  /// [bodyWait], shorter in tests; [linger]: how long a closed https connection may still take to send its last
  /// bytes; [fetchMedia]: what fetches a linked image, sound or video (tests; else [fetchPublicMedia], which also
  /// leaves out [notFetchable]); [noteAfter] and [noteEvery]: [waitNoteAfter] and [waitNoteEvery], shorter in tests.
  static Future<FrontDoor> start({
    required int enginePort,
    required String engineKey,
    required ServeGate gate,
    required List<Listen> listen,
    SecurityContext? tls,
    bool local = false,
    bool privateOnly = false,
    Duration idle = const Duration(seconds: 30),
    Duration handshake = handshakeWait,
    Duration writeLimit = writeWait,
    Duration bodyLimit = bodyWait,
    FetchMedia? fetchMedia,
    Duration linger = const Duration(seconds: 10),
    Duration noteAfter = waitNoteAfter,
    Duration noteEvery = waitNoteEvery,
  }) async {
    final door = FrontDoor._(enginePort, engineKey, gate, local, privateOnly, handshake)
      .._tls = tls
      .._writeWait = writeLimit
      .._bodyWait = bodyLimit
      .._fetchMedia = fetchMedia
      .._lingerWait = linger
      .._noteAfter = noteAfter
      .._noteEvery = noteEvery;
    if (privateOnly) await door.readOwnBlocks();
    try {
      for (final (:address, :port) in listen) {
        final v6Only = address.type == InternetAddressType.IPv6;
        // The connections are taken in here first (counted, and for https the handshake under its own time limit),
        // then handed to the server.
        final _Accepted accepted;
        if (tls == null) {
          final raw = await ServerSocket.bind(address, port, v6Only: v6Only);
          door._closers.add(raw.close);
          accepted = _Accepted(raw.address, raw.port);
          raw.listen((socket) => door._accept(socket, accepted), onError: (_) {});
        } else {
          final raw = await RawServerSocket.bind(address, port, v6Only: v6Only);
          door._closers.add(raw.close);
          accepted = _Accepted(raw.address, raw.port);
          raw.listen((socket) => door._acceptSecure(socket, accepted), onError: (_) {});
        }
        door._ports.add(accepted.port);
        final server = HttpServer.listenOn(accepted)..idleTimeout = idle;
        door._servers.add(server);
        server.listen(door._handle);
      }
    } catch (_) {
      await door.stop();
      rethrow;
    }
    return door;
  }

  var _writeWait = writeWait, _bodyWait = bodyWait, _lingerWait = const Duration(seconds: 10);
  var _noteAfter = waitNoteAfter, _noteEvery = waitNoteEvery;
  FetchMedia? _fetchMedia;

  /// Addresses a linked file is never fetched from, besides the ones that are never fetched from anyway (private
  /// ones, this PC's own): the home's own outside address, which leads back to the router from inside.
  List<InternetAddress> notFetchable = const [];

  /// Connections open now (tests).
  int get openConnections => _open;

  /// Bytes of replies kept in memory for callers who read slower than the model writes (tests).
  int get replyBytesHeld => _replyHeld;

  /// The ports listened on, in the order of [start]'s `listen` (a port asked as 0 shows the one the system picked).
  List<int> get ports => List.unmodifiable(_ports);

  /// The engine's port from now on (it moved: its first port was taken).
  set enginePort(int port) => _enginePort = port;

  /// The certificate new https connections get from now on (a renewed one): open connections carry on with theirs.
  set tls(SecurityContext context) => _tls = context;

  /// While Let's Encrypt's tls-alpn-01 check runs: the certificate its connections get (they offer `acme-tls/1`, are
  /// answered with it and closed after the handshake). Every other connection gets [tls] as always. Null: no check.
  SecurityContext? acmeTls;

  /// The model is still loading: calls that need it are told so (and when to try again) instead of finding nothing.
  bool loading = false;

  /// What the hosted model can do with its thinking: a caller's choice of thinking is passed on the way it
  /// understands it ([fitThinking]). Null: passed on as sent.
  ThinkingSupport? thinking;

  /// The hosted model's own sampling settings by thinking state, put into a request that sets none ([fitSampling]).
  SamplingSets? sampling;

  /// Reads this PC's own networks again (it may have joined another one): devices on the same network may have
  /// addresses that look public - IPv6 ones share this PC's block, and some Wi-Fi (hostels, campuses, some providers)
  /// hands out public IPv4 addresses inside the network too.
  Future<void> readOwnBlocks() async {
    try {
      _ownBlocks = {
        for (final i in await NetworkInterface.list(type: InternetAddressType.IPv6)) ...i.addresses.map(callerOf),
      };
      _ownNets = await ownNetworksV4();
    } on Object {
      // Not readable now: the networks known so far stay.
    }
  }

  var _stopped = false;

  /// Stops listening and drops every open connection, so the ports are free at once.
  Future<void> stop() async {
    _stopped = true;
    _client.close(force: true);
    await Future.wait([for (final close in _closers) close().then<void>((_) {}, onError: (_) {})]);
    _closers.clear();
    for (final raw in _handshakes.toList()) {
      unawaited(raw.close().then<void>((_) {}, onError: (_) {}));
    }
    await Future.wait([for (final s in _servers) s.close(force: true)]);
    _servers.clear();
  }

  /// Counts a new connection from [remote] and gives back what takes it out of the count again; null when it is one
  /// too many, or comes from the internet on a door for private networks only.
  void Function()? _admit(InternetAddress remote) {
    // On the home network the door is plain http: a PC whose own internet address can be reached from outside (IPv6
    // often can) must not answer the internet on it.
    if (_privateOnly && !onPrivateNetwork(remote, _ownBlocks, _ownNets)) return null;
    final who = callerOf(remote);
    if (_open >= maxOpen || (!_local && (_openPer[who] ?? 0) >= maxOpenPerCaller)) return null;
    _open++;
    _openPer[who] = (_openPer[who] ?? 0) + 1;
    var counted = true;
    return () {
      if (!counted) return;
      counted = false;
      _open--;
      final n = (_openPer[who] ?? 1) - 1;
      n > 0 ? _openPer[who] = n : _openPer.remove(who);
    };
  }

  /// Takes a new plain connection in: dropped at once when it is one too many, else counted until it closes.
  void _accept(Socket socket, _Accepted to) {
    final void Function()? closed;
    try {
      closed = _admit(socket.remoteAddress);
      if (closed != null) _keepAlive(socket.setRawOption);
    } on SocketException {
      socket.destroy(); // gone already
      return;
    }
    if (closed == null) return socket.destroy();
    to.add(_Counted(socket, closed));
  }

  /// Takes a new https connection in: counted like a plain one, and its whole handshake must end within the time
  /// limit. The door keeps hold of the connection throughout, so one that is silent, slow or stops half way is closed
  /// when the time is up and gives its place back (a handshake left to Dart could be neither timed nor closed).
  void _acceptSecure(RawSocket raw, _Accepted to) {
    void drop() => unawaited(raw.close().then<void>((_) {}, onError: (_) {}));
    final void Function()? closed;
    try {
      closed = _admit(raw.remoteAddress);
      if (closed != null) _keepAlive(raw.setRawOption);
    } on SocketException {
      return drop(); // gone already
    }
    final tls = _tls;
    if (closed == null || tls == null) return drop();
    _handshakes.add(raw);
    var over = false;
    late final Timer deadline;
    void end([Object? _]) {
      if (over) return;
      over = true;
      deadline.cancel();
      _handshakes.remove(raw);
      closed!();
      drop();
    }

    deadline = Timer(_handshakeWait, end);
    void secured(RawSecureSocket secure) {
      if (over || _stopped) {
        if (!over) closed!();
        over = true;
        deadline.cancel();
        _handshakes.remove(raw);
        unawaited(secure.close().then<void>((_) {}, onError: (_) {}));
        return;
      }
      over = true;
      deadline.cancel();
      _handshakes.remove(raw);
      // Ended for good: whatever the https layer still held, the connection underneath is closed with it.
      to.add(
        SocketOver(
          secure,
          linger: _lingerWait,
          onClosed: () {
            drop();
            closed!();
          },
        ),
      );
    }

    final challenge = acmeTls;
    if (challenge == null) {
      RawSecureSocket.secureServer(raw, tls).then(secured, onError: end);
      return;
    }
    // Let's Encrypt's tls-alpn-01 check is under way: the start of the handshake says whether this connection is its.
    readClientHello(raw, (acme, subscription, bytes) {
      if (over) return;
      if (acme) {
        unawaited(answerAcmeTls(raw, challenge, subscription, bytes).whenComplete(end));
        return;
      }
      try {
        RawSecureSocket.secureServer(
          raw,
          tls,
          subscription: subscription,
          bufferedData: bytes,
        ).then(secured, onError: end);
      } on Object catch (e) {
        end(e);
      }
    }, end);
  }

  /// Lets the system notice a caller that vanished without closing (a crashed PC, a dropped line) within about two
  /// minutes instead of never, and one that no longer confirms what it is sent within a minute, so its connection
  /// does not stay counted. Systems without these settings keep theirs.
  static void _keepAlive(void Function(RawSocketOption) set) {
    // (level, option, value) per system: SO_KEEPALIVE, then the idle seconds, the seconds between probes and their
    // count; on Linux also TCP_USER_TIMEOUT (ms).
    final List<(int, int, int)> options;
    if (Platform.isLinux) {
      options = const [(1, 9, 1), (6, 4, 60), (6, 5, 15), (6, 6, 4), (6, 18, 60000)];
    } else if (Platform.isWindows) {
      options = const [(0xffff, 8, 1), (6, 3, 60), (6, 17, 15), (6, 16, 4)];
    } else {
      return;
    }
    for (final (level, option, value) in options) {
      try {
        set(RawSocketOption.fromInt(level, option, value));
      } on Object {
        // not settable here: the system's own timing stays
      }
    }
  }

  Future<void> _handle(HttpRequest req) async {
    final who = callerOf(req.connectionInfo?.remoteAddress);
    // The page as the engine names it: on this PC the path as it came, from other devices one of the API's pages.
    final page = _local ? req.uri.path : _pageFor(req.uri.path);
    final style = (
      cors: _cors(req),
      anthropic: !_local && _anthropicPages.contains(page),
      hints: !_local,
      http10: !_local && req.protocolVersion == '1.0',
    );
    if (_active >= maxRequests || (!_local && (_activePer[who] ?? 0) >= maxPerCaller)) {
      return _refuse(req, _busy, style);
    }
    _active++;
    _activePer[who] = (_activePer[who] ?? 0) + 1;
    // What this request holds in memory, counted in the door's total and its caller's share; nothing more is
    // counted once it is over (a fetch still running then holds nothing for it).
    var held = 0, over = false;
    bool take(int bytes) {
      final mine = (_heldPer[who] ?? 0) + bytes;
      if (over || _held + bytes > maxHeld || (!_local && mine > maxHeld ~/ 2)) return false;
      _held += bytes;
      _heldPer[who] = mine;
      held += bytes;
      return true;
    }

    try {
      final path = req.uri.path; // already without '.' and '..' parts
      // Asked without a key by programs that check the server is up (the engine answers it without one too): answered
      // here, so nothing without a key reaches the engine.
      if ((path == '/health' || path == '/v1/health') && (req.method == 'GET' || req.method == 'HEAD')) {
        return await _answer(req, loading ? HttpStatus.serviceUnavailable : HttpStatus.ok, {
          ...style.cors,
          'content-type': 'application/json; charset=utf-8',
        }, loading ? _errorJson('Loading model', 'unavailable_error', null) : '{"status":"ok"}');
      }
      if (page == null || !_allowed(req.uri)) return await _refuse(req, _notFound, style);
      // A browser's question before a call from a web page: it comes without a key and is answered here.
      if (req.method == 'OPTIONS') return await _preflight(req, style.cors);
      if (!_methods.contains(req.method)) return await _refuse(req, _notAllowed, style);
      final key = gate.keyFor(_sentKey(req));
      if (key == null) {
        // Only wrong keys wait: a right key always passes, so wrong ones sent from the same address (another
        // program on this PC, another device behind the same connection) cannot lock its owner out.
        final now = DateTime.now();
        final left = _waits.waitLeft(who, now);
        if (left != null) {
          return await _refuse(req, (
            status: HttpStatus.tooManyRequests,
            message: 'Too many wrong keys, try again later',
            type: 'rate_limit_error',
            code: null,
            retryAfter: left,
          ), style);
        }
        wrongKeys++;
        _waits.failed(who, now);
        return await _refuse(req, ServeGate.invalidKey, style);
      }
      if (!key.on) return await _refuse(req, ServeGate.switchedOff, style);
      // A device the host blocked is turned away before its body is read.
      if (gate.blocks(key, who)) return await _refuse(req, ServeGate.blockedByHost, style);
      if (req.headers.contentLength > maxBody) return await _refuse(req, _tooLarge, style);
      // The body is read whole first (within a time limit): it waits in memory while the request waits its turn.
      final _Body body;
      try {
        body = _Body(await _readBody(req, take));
      } on _Refused catch (r) {
        return await _refuse(req, r.refusal, style);
      }
      // From other devices a request is JSON (the door reads and adjusts it): the engine would turn a form into JSON
      // itself, past the key's limits. A sound file for a transcript comes as a form, as that API sends it.
      if (!_local && req.method == 'POST' && page != '/v1/audio/transcriptions' && await body.object() == null) {
        return await _refuse(req, _notJson, style);
      }
      // From here the answer is written on the connection itself: Dart's HttpResponse neither sends a piece before
      // the end nor notices a caller that left; the socket shows the caller leaving at once, also while the request
      // waits its turn or the engine is still silent (reading a long prompt).
      final socket = await req.response.detachSocket(writeHeaders: false);
      await _serve(req, socket, key, who, page, body, style, take);
    } catch (_) {
      // The caller left or the connection broke; there is nobody to tell.
      await _refuse(req, _broken, style);
    } finally {
      over = true;
      _held -= held;
      final mine = (_heldPer[who] ?? 0) - held;
      mine > 0 ? _heldPer[who] = mine : _heldPer.remove(who);
      _active--;
      final n = (_activePer[who] ?? 1) - 1;
      n > 0 ? _activePer[who] = n : _activePer.remove(who);
    }
  }

  /// The page other devices ask for by [path], named as the engine names it: also without `/v1` (as some apps build
  /// it), with `/v1` twice, or with one slash at the end. Null: none of the API's pages.
  static String? _pageFor(String path) {
    var p = path.length > 1 && path.endsWith('/') ? path.substring(0, path.length - 1) : path;
    if (p.startsWith('/v1/v1/')) {
      p = p.substring(3);
    } else if (!p.startsWith('/v1/')) {
      p = '/v1$p';
    }
    return _forOthers.contains(p) ? p : null;
  }

  /// Never a path with a hidden separator or a step up in it.
  static bool _allowed(Uri uri) =>
      !uri.pathSegments.any((s) => s.contains('/') || s.contains(r'\') || s.contains('..'));

  static const Refusal _busy = (
    status: HttpStatus.serviceUnavailable,
    message: 'Too many requests at once, try again shortly',
    type: 'server_error',
    code: null,
    retryAfter: Duration(seconds: 5),
  );
  static const Refusal _notFound = (
    status: HttpStatus.notFound,
    message: 'Not found',
    type: 'not_found_error',
    code: null,
    retryAfter: null,
  );
  static const Refusal _notAllowed = (
    status: HttpStatus.methodNotAllowed,
    message: 'Method not allowed',
    type: 'invalid_request_error',
    code: null,
    retryAfter: null,
  );
  static const Refusal _tooLarge = (
    status: HttpStatus.requestEntityTooLarge,
    message: 'The request is too large',
    type: 'invalid_request_error',
    code: null,
    retryAfter: null,
  );
  static const Refusal _tooSlow = (
    status: HttpStatus.requestTimeout,
    message: 'The request took too long to arrive',
    type: 'invalid_request_error',
    code: null,
    retryAfter: null,
  );
  static const Refusal _broken = (
    status: HttpStatus.internalServerError,
    message: 'The request could not be handled',
    type: 'server_error',
    code: null,
    retryAfter: null,
  );
  static const Refusal _stillLoading = (
    status: HttpStatus.serviceUnavailable,
    message: 'The model is still loading. Try again in a moment.',
    type: 'server_error',
    code: 'model_loading',
    retryAfter: Duration(seconds: 15),
  );

  static const Refusal _notJson = (
    status: HttpStatus.badRequest,
    message: 'The request body must be JSON.',
    type: 'invalid_request_error',
    code: null,
    retryAfter: null,
  );
  static const Refusal _numberTooLarge = (
    status: HttpStatus.badRequest,
    message: 'The request contains a number too large to read.',
    type: 'invalid_request_error',
    code: null,
    retryAfter: null,
  );
  static const Refusal _unreachable = (
    status: HttpStatus.badGateway,
    message: 'The model is not reachable',
    type: 'server_error',
    code: null,
    retryAfter: null,
  );
  static const Refusal _engineStopped = (
    status: HttpStatus.badGateway,
    message: 'The model stopped before it answered',
    type: 'server_error',
    code: null,
    retryAfter: null,
  );

  /// Reads a request's whole body, counting it in what all waiting requests hold ([take] is asked for each piece and
  /// says false when that is too much). It has [bodyWait], plus a second for every 32 KiB it said it would send (four
  /// times [bodyWait] when it did not say): a caller sending a byte now and then cannot keep its place for long.
  /// Throws [_Refused] when it is too large, too slow, or too much is held already.
  Future<List<int>> _readBody(HttpRequest req, bool Function(int bytes) take) {
    final done = Completer<List<int>>();
    final body = BytesBuilder(copy: false);
    final declared = req.headers.contentLength;
    final limit = declared >= 0 ? _bodyWait + Duration(seconds: declared ~/ (32 << 10)) : _bodyWait * 4;
    late final StreamSubscription<Uint8List> pieces;
    late final Timer deadline;
    void fail(Refusal why) {
      deadline.cancel();
      // Paused, not cancelled: cancelling makes Dart close the connection, and the refusal is still to be written
      // on it (the door closes it right after).
      pieces.pause();
      if (!done.isCompleted) done.completeError(_Refused(why));
    }

    deadline = Timer(limit, () => fail(_tooSlow));
    pieces = req.listen(
      (piece) {
        if (body.length + piece.length > maxBody) return fail(_tooLarge);
        if (!take(piece.length)) return fail(_busy);
        body.add(piece);
      },
      onError: (Object e, StackTrace st) {
        deadline.cancel();
        if (!done.isCompleted) done.completeError(e, st);
      },
      onDone: () {
        deadline.cancel();
        if (!done.isCompleted) done.complete(body.takeBytes());
      },
      cancelOnError: true,
    );
    return done.future;
  }

  /// Waits for the host's answer about a new device and for the request's turn, then passes it to the engine. A
  /// caller that leaves meanwhile is taken out of the queue. A streamed request that waits long gets its reply's
  /// start and a line now and then that it is still waiting; whatever goes wrong after that is said inside the stream.
  Future<void> _serve(
    HttpRequest req,
    Socket socket,
    ServeKey key,
    String who,
    String page,
    _Body body,
    _Style style,
    bool Function(int bytes) take,
  ) async {
    final left = Completer<void>();
    socket.listen(
      (_) {},
      onError: (_) {},
      onDone: () {
        if (!left.isCompleted) left.complete();
      },
    );
    Future<Refusal?> unlessLeft(Future<Refusal?> wait) => Future.any([wait, left.future.then((_) => null)]);
    final out = _Out(socket, _writeWait, (n) => _replyHeld += n);
    var headSent = false;
    Future<void> fail(Refusal r) => headSent ? _streamError(socket, out, r, page, style) : _error(socket, r, style);
    Ticket? ticket;
    Timer? note;
    var tokens = 0;
    try {
      gate.seen(who, key); // listed from the moment it connects, also while it waits for the host or for its turn
      final refused = await unlessLeft(gate.approve(key, who));
      if (left.isCompleted) return;
      if (refused != null) return await fail(refused);
      if (loading) return await fail(_stillLoading);
      final post = req.method == 'POST';
      // A linked image, sound or video is fetched here, from the public internet only, and put into the request:
      // left to the engine, this PC would open any address another device names, also ones only this PC and its
      // home network can reach.
      if (post && !_local) {
        final fetch = _fetchMedia ?? (link, {hold}) => fetchPublicMedia(link, hold: hold, refused: notFetchable);
        final media = await inlineMediaLinks(
          await body.object(),
          fetch: fetch,
          hold: (bytes) {
            if (!take(bytes)) return false;
            body.grown += bytes;
            return true;
          },
        );
        if (left.isCompleted) return;
        if (media.refusal case final refusal?) return await fail(refusal);
        if (media.changed) body.changed = true;
      }
      final model = thinking;
      final asked = post && (model != null || !_local) ? await body.object() : null;
      if (model != null && asked != null) {
        final fitted = fitThinking(asked, model);
        if (fitted.refusal case final refusal?) return await fail(refusal);
        if (fitted.changed) body.changed = true;
        if (sampling case final sets? when fitSampling(asked, sets, off: fitted.off)) body.changed = true;
      }
      if (post && !_quick.contains(page)) {
        final t = ticket = gate.enter(key, who);
        if (!_local && _streamed.contains(page) && asked?['stream'] == true) {
          // Still waiting after a few seconds: the reply starts now, with a line now and then until its turn.
          void waiting() => out.add(_frame(utf8.encode(': waiting for its turn\n\n'), !style.http10));
          note = Timer(_noteAfter, () {
            headSent = true;
            out.add(
              utf8.encode(
                'HTTP/1.1 200 OK\r\n${style.cors.entries.map((h) => '${h.key}: ${h.value}\r\n').join()}'
                'content-type: text/event-stream\r\ncache-control: no-cache\r\nx-accel-buffering: no\r\n'
                '${style.http10 ? '' : 'transfer-encoding: chunked\r\n'}connection: close\r\n\r\n',
              ),
            );
            waiting();
            note = Timer.periodic(_noteEvery, (_) => waiting());
          });
        }
        final refusal = await unlessLeft(t.turn);
        note?.cancel();
        // A caller that stopped taking even the waiting lines is gone.
        if (left.isCompleted || out.failure != null) return;
        if (refusal != null) return await fail(refusal);
        // The key's longest reply as it is now (the host may have changed it while the request waited).
        final cap = gate.keys.where((k) => k.id == key.id).firstOrNull?.longestReply;
        final capped = cap == null ? null : await body.object();
        if (capped != null && capReply(capped, cap!, page)) body.changed = true;
        if (left.isCompleted) return;
      }
      final bytes = await body.encoded();
      if (left.isCompleted) return;
      if (bytes == null) return await fail(_numberTooLarge);
      passed++;
      tokens = await _pass(
        req,
        socket,
        out,
        page,
        bytes,
        left.future,
        style,
        headSent: headSent,
        // The model is free for the next request as soon as it is done, however slowly this caller takes its reply.
        engineDone: (n) {
          final t = ticket;
          if (t != null) gate.finish(t, n);
        },
      );
    } finally {
      note?.cancel();
      if (ticket != null) gate.finish(ticket, tokens);
      socket.destroy();
    }
  }

  /// Passes [req] with [body] to the engine as [page] and streams its answer back on [socket] through [out], so
  /// streamed replies (SSE) arrive as they are written. The engine is read as fast as it writes, up to
  /// [maxReplyBuffer] ahead of the caller ([maxReplyHeld] for all replies together), and [engineDone] is told the
  /// prompt and reply tokens it reported as soon as its reply has ended. A caller that leaves ([left]) before then
  /// ends the engine's request, which makes the engine stop working on it; one that takes nothing of its answer for
  /// [writeWait] is dropped. [headSent]: the reply's start is out already (a streamed request that waited); the
  /// engine's reply goes on in it, an error from the engine as an error inside the stream. Gives the tokens.
  Future<int> _pass(
    HttpRequest req,
    Socket socket,
    _Out out,
    String page,
    List<int> body,
    Future<void> left,
    _Style style, {
    required bool headSent,
    required void Function(int tokens) engineDone,
  }) async {
    Future<void> fail(Refusal r) => headSent ? _streamError(socket, out, r, page, style) : _error(socket, r, style);
    var tokens = 0, ended = false;
    void end(int n) {
      if (ended) return;
      ended = true;
      tokens = n;
      engineDone(n);
    }

    final HttpClientRequest request;
    try {
      request = await _client.openUrl(
        req.method,
        Uri(
          scheme: 'http',
          host: '127.0.0.1',
          port: _enginePort,
          path: page,
          query: req.uri.hasQuery ? req.uri.query : null,
        ),
      );
    } on IOException {
      end(0);
      await fail(_unreachable);
      return 0;
    }
    // One connection to the engine per request, never used again: what is left of a reply that was cut short can
    // then never reach the next caller.
    request.persistentConnection = false;
    request.headers.removeAll(HttpHeaders.acceptEncodingHeader); // the client's own, if any, is passed on below
    // From other devices the body is a JSON object (checked), and is said to be one, so the engine reads nothing else.
    final jsonOnly = !_local && req.method == 'POST' && page != '/v1/audio/transcriptions';
    final dropped = {
      ..._hopByHop,
      ..._connectionNamed(req.headers),
      'host',
      'authorization',
      'x-api-key',
      'api-key',
      'expect', // the body is here already, the engine need not be asked whether to send it
      // A conversation's name lets the engine carry a reply on after its caller left and lets anyone who knows the
      // name read or stop it: only for programs on this PC.
      if (!_local) 'x-conversation-id',
      if (jsonOnly) 'content-type',
      // The start of the reply is out already and says nothing of an encoding.
      if (headSent) 'accept-encoding',
    };
    req.headers.forEach((name, values) {
      if (!dropped.contains(name)) {
        for (final v in values) {
          request.headers.add(name, v);
        }
      }
    });
    request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $_engineKey');
    if (jsonOnly) request.headers.set(HttpHeaders.contentTypeHeader, 'application/json');
    request.contentLength = body.length;
    request.add(body);

    HttpClientResponse? back;
    ReplyTokens? count;
    StreamSubscription<List<int>>? reading;
    var callerLeft = false, engineDropped = false;
    void dropEngine() {
      if (engineDropped) return;
      engineDropped = true;
      request.abort(); // ends a request whose reply has not started
      back?.detachSocket().then((s) => s.destroy(), onError: (_) {}); // and one whose reply has
    }

    unawaited(
      left.then((_) {
        callerLeft = true;
        if (!ended) dropEngine();
      }),
    );
    try {
      back = await request.close();
    } on Object {
      dropEngine();
      if (callerLeft) {
        // Gone while the engine read the prompt: that work was done all the same.
        end(body.length ~/ 4);
      } else {
        end(0);
        await fail(_engineStopped);
      }
      return tokens;
    }
    final ok = back.statusCode >= 200 && back.statusCode < 300;
    try {
      final bool chunked;
      if (headSent) {
        chunked = !style.http10;
        if (!ok) {
          // The engine refused: its error, in the stream's own form.
          final said = BytesBuilder(copy: false);
          await for (final piece in back.timeout(_writeWait)) {
            if (said.length < 64 << 10) said.add(piece);
          }
          end(0);
          await _streamError(socket, out, _engineSaid(back.statusCode, said.takeBytes()), page, style);
          return 0;
        }
      } else {
        final noBody =
            req.method == 'HEAD' ||
            back.statusCode == HttpStatus.noContent ||
            back.statusCode == HttpStatus.notModified;
        // An HTTP/1.0 caller cannot read a chunked reply: its end is the connection's end.
        chunked = back.contentLength < 0 && !noBody && !style.http10;
        final head = StringBuffer('HTTP/1.1 ${back.statusCode} ${back.reasonPhrase}\r\n');
        final droppedBack = {..._hopByHop, ..._connectionNamed(back.headers)};
        back.headers.forEach((name, values) {
          if (!droppedBack.contains(name)) {
            for (final v in values) {
              head.write('$name: $v\r\n');
            }
          }
        });
        if (chunked) head.write('transfer-encoding: chunked\r\n');
        head.write('connection: close\r\n\r\n');
        out.add(utf8.encode(head.toString()));
      }
      final reply = count = ReplyTokens(back.headers.value(HttpHeaders.contentTypeHeader), promptBytes: body.length);
      final read = Completer<void>();
      // Reading the engine waits only while this reply has much in memory, or all replies together have.
      bool full() => out.queued > 0 && (out.queued >= maxReplyBuffer || _replyHeld >= maxReplyHeld);
      out.onLess = () {
        final r = reading;
        if (r != null && r.isPaused && !full()) r.resume();
      };
      final r = reading = back.listen(
        (piece) {
          if (piece.isEmpty) return;
          reply.add(piece);
          out.add(_frame(piece, chunked));
          final r = reading;
          if (r != null && !r.isPaused && full()) r.pause();
        },
        onError: (Object e, StackTrace st) {
          if (!read.isCompleted) read.completeError(e, st);
        },
        onDone: () {
          if (!read.isCompleted) read.complete();
        },
        cancelOnError: true,
      );
      await Future.any([read.future, out.gone, left]);
      if (out.failure != null || (callerLeft && !read.isCompleted)) throw StateError('the caller is gone');
      reading = null;
      unawaited(r.cancel());
      end(ok ? reply.total : 0);
      if (chunked) out.add(_lastChunk);
      await out.sent();
      await socket.close().timeout(_writeWait);
    } on Object {
      // The engine broke off, or the caller left or stopped reading: the caller sees the reply cut short.
      dropEngine();
      unawaited(reading?.cancel());
      // A request the engine refused used no tokens.
      end(ok ? count?.total ?? 0 : 0);
      socket.destroy();
    }
    return tokens;
  }

  static final _lastChunk = ascii.encode('0\r\n\r\n');

  /// [bytes] as one piece of a chunked reply, or as they are.
  static List<int> _frame(List<int> bytes, bool chunked) => chunked
      ? (BytesBuilder(copy: false)
              ..add(ascii.encode('${bytes.length.toRadixString(16)}\r\n'))
              ..add(bytes)
              ..add(const [13, 10]))
            .takeBytes()
      : bytes;

  /// What the engine said when it refused a request, from its error ([body]: the start of its answer).
  static Refusal _engineSaid(int status, List<int> body) {
    var message = 'The model could not answer (status $status).';
    var type = status >= 500 ? 'server_error' : 'invalid_request_error';
    String? code;
    try {
      final error = (jsonDecode(utf8.decode(body, allowMalformed: true)) as Map)['error'];
      if (error is Map) {
        if (error['message'] case final String m) message = m;
        if (error['type'] case final String t) type = t;
        if (error['code'] case final String c) code = c;
      }
    } on Object {
      // Not the engine's usual error: the status says it.
    }
    return (status: status, message: message, type: type, code: code, retryAfter: null);
  }

  /// [r] inside a streamed reply whose start is out already, in [page]'s own form, and the reply ended.
  Future<void> _streamError(Socket socket, _Out out, Refusal r, String page, _Style style) async {
    final event = switch (page) {
      '/v1/messages' =>
        'event: error\ndata: ${jsonEncode({
          'type': 'error',
          'error': {'type': _anthropicType(r.status), 'message': r.message},
        })}\n\n',
      '/v1/responses' =>
        'event: error\ndata: ${jsonEncode({'type': 'error', 'code': r.code ?? r.type, 'message': r.message})}\n\n',
      _ => 'data: ${_errorJson(r.message, r.type, r.code)}\n\n',
    };
    out.add(_frame(utf8.encode(event), !style.http10));
    if (!style.http10) out.add(_lastChunk);
    try {
      await out.sent();
      await socket.close().timeout(_writeWait);
    } on Object {
      // The caller is gone or takes nothing.
    }
  }

  /// Whether a caller at [remote] is on a private network with this PC: a private address (a home network, a VPN's
  /// network, this PC itself), one in this PC's own IPv6 blocks ([ownBlocks], as [callerOf] names them), or one in an
  /// IPv4 network this PC is on itself ([ownNets]). Anything else comes from the internet.
  static bool onPrivateNetwork(InternetAddress remote, Set<String> ownBlocks, [List<Network> ownNets = const []]) =>
      !isPublicAddress(remote) || ownBlocks.contains(callerOf(remote)) || ownNets.any((n) => inNetwork(remote, n));

  /// A caller as the list and the wrong-key waits know it: its IPv4 address, or for IPv6 its /64 block (an IPv6
  /// device usually owns a whole block of addresses, so it counts as one).
  static String callerOf(InternetAddress? address) {
    if (address == null) return '';
    if (address.type != InternetAddressType.IPv6) return address.address;
    final block = Uint8List(16)..setRange(0, 8, address.rawAddress);
    return '${InternetAddress.fromRawAddress(block).address}/64';
  }

  /// The key sent as `Authorization: Bearer <key>`, or as `x-api-key` or `api-key` (some programs send those).
  /// A header sent twice counts as no key.
  static String _sentKey(HttpRequest req) {
    String? one(String name) => switch (req.headers[name]) {
      [final v] => v,
      _ => null,
    };
    final auth = one(HttpHeaders.authorizationHeader);
    if (auth != null && auth.length > 7 && auth.substring(0, 7).toLowerCase() == 'bearer ') {
      return auth.substring(7).trim();
    }
    if (req.headers['x-api-key'] != null) return one('x-api-key') ?? '';
    return one('api-key') ?? '';
  }

  /// Further headers that `Connection` names as belonging to this connection only.
  static Set<String> _connectionNamed(HttpHeaders headers) => {
    for (final v in headers[HttpHeaders.connectionHeader] ?? const <String>[])
      for (final name in v.split(',')) name.trim().toLowerCase(),
  };

  /// What lets a web page in a browser read the door's own answers (CORS); the engine adds the same to the replies it
  /// writes. Any page may call: the key is what protects the model, and a page has it only if the user gave it.
  static Map<String, String> _cors(HttpRequest req) {
    final origin = req.headers.value('origin');
    if (origin == null) return const {};
    return {'access-control-allow-origin': origin, 'access-control-allow-credentials': 'true', 'vary': 'Origin'};
  }

  /// A browser's question before a call from a web page (a CORS preflight). The headers the page will send are
  /// allowed by name: browsers do not count Authorization under a `*`. A page on the internet may call an address on
  /// this PC or the home network when the browser asks for that (Access-Control-Allow-Private-Network).
  Future<void> _preflight(HttpRequest req, Map<String, String> cors) => _answer(req, HttpStatus.noContent, {
    ...cors,
    'access-control-allow-methods': 'GET, POST, DELETE, OPTIONS',
    'access-control-allow-headers':
        req.headers.value('access-control-request-headers') ?? 'Authorization, Content-Type, x-api-key, api-key',
    'access-control-max-age': '600',
    if (req.headers.value('access-control-request-private-network') == 'true')
      'access-control-allow-private-network': 'true',
  }, '');

  /// Turns [req] away with [r], in the short JSON form clients read (Anthropic's on its pages).
  Future<void> _refuse(HttpRequest req, Refusal r, _Style style) =>
      _answer(req, r.status, _errorHeaders(r, style), _errorBody(r, style));

  /// The door's own answer to [req], written on the connection itself and the connection closed after it: a caller
  /// that does not take it within a short time is dropped all the same, so an answer nobody reads holds nothing.
  Future<void> _answer(HttpRequest req, int status, Map<String, String> headers, String body) async {
    Socket? socket;
    try {
      socket = await req.response.detachSocket(writeHeaders: false);
      await _write(socket, status, headers, utf8.encode(body), head: req.method == 'HEAD');
    } on Object {
      // The caller is gone, or the connection was taken over already: nobody to tell.
    } finally {
      socket?.destroy();
    }
  }

  /// [_refuse] once the connection was taken over.
  static Future<void> _error(Socket socket, Refusal r, _Style style) async {
    try {
      await _write(socket, r.status, _errorHeaders(r, style), utf8.encode(_errorBody(r, style)));
    } on Object {
      // The caller is gone or takes nothing.
    }
  }

  static Map<String, String> _errorHeaders(Refusal r, _Style style) => {
    ...style.cors,
    'content-type': 'application/json; charset=utf-8',
    if (r.retryAfter != null) 'retry-after': '${(r.retryAfter!.inMilliseconds / 1000).ceil()}',
    // SDKs retry by themselves: not when the same request cannot succeed soon.
    if (style.hints &&
        (const {400, 401, 403, 404, 405, 413}.contains(r.status) ||
            (r.status == 429 && (r.retryAfter ?? Duration.zero) > const Duration(seconds: 60))))
      'x-should-retry': 'false',
  };

  static String _errorBody(Refusal r, _Style style) => style.anthropic
      ? jsonEncode({
          'type': 'error',
          'error': {'type': _anthropicType(r.status), 'message': r.message},
        })
      : _errorJson(r.message, r.type, r.code);

  static String _errorJson(String message, String type, String? code) => jsonEncode({
    'error': {'message': message, 'type': type, 'code': ?code},
  });

  /// Anthropic's name for an error with [status].
  static String _anthropicType(int status) => switch (status) {
    400 => 'invalid_request_error',
    401 => 'authentication_error',
    403 => 'permission_error',
    404 => 'not_found_error',
    408 => 'timeout_error',
    413 => 'request_too_large',
    429 => 'rate_limit_error',
    503 => 'overloaded_error',
    _ => 'api_error',
  };

  static const _reasons = {
    200: 'OK',
    204: 'No Content',
    400: 'Bad Request',
    401: 'Unauthorized',
    403: 'Forbidden',
    404: 'Not Found',
    405: 'Method Not Allowed',
    408: 'Request Timeout',
    413: 'Payload Too Large',
    429: 'Too Many Requests',
    500: 'Internal Server Error',
    502: 'Bad Gateway',
    503: 'Service Unavailable',
  };

  /// One whole answer on [socket], within a short time (a caller that takes nothing is not waited for).
  static Future<void> _write(
    Socket socket,
    int status,
    Map<String, String> headers,
    List<int> body, {
    bool head = false,
  }) async {
    socket.write(
      'HTTP/1.1 $status ${_reasons[status] ?? ''}\r\n'
      '${headers.entries.map((h) => '${h.key}: ${h.value}\r\n').join()}'
      'content-length: ${body.length}\r\nconnection: close\r\n\r\n',
    );
    if (!head) socket.add(body);
    await socket.flush().timeout(const Duration(seconds: 10));
    await socket.close().timeout(const Duration(seconds: 10));
  }
}

/// A request turned away while its body was read.
class _Refused implements Exception {
  const _Refused(this.refusal);
  final Refusal refusal;
}

/// A request's body: read once, decoded once when a step needs its JSON, and written out again only when a step
/// changed it (else the bytes pass as they came). A large one is decoded and encoded on another thread, so the app's
/// window does not stall meanwhile.
class _Body {
  _Body(this.bytes);

  final List<int> bytes;
  Map<String, dynamic>? _json;
  var _decoded = false;

  /// A step changed the JSON; [grown]: the bytes it added (fetched files).
  var changed = false;
  var grown = 0;

  static const _readHere = 256 << 10;

  /// The body as a JSON object; null when it is something else.
  Future<Map<String, dynamic>?> object() async {
    if (!_decoded) {
      _decoded = true;
      final b = bytes;
      final json = b.length < _readHere ? _decode(b) : await Isolate.run(() => _decode(b));
      _json = json is Map<String, dynamic> ? json : null;
    }
    return _json;
  }

  /// What to pass on; null when the changed JSON cannot be written (a number too large, read as infinity).
  Future<List<int>?> encoded() async {
    if (!changed) return bytes;
    final json = _json;
    return bytes.length + grown < _readHere ? _encode(json) : Isolate.run(() => _encode(json));
  }

  static Object? _decode(List<int> bytes) {
    try {
      return jsonDecode(utf8.decode(bytes));
    } on FormatException {
      return null;
    }
  }

  static List<int>? _encode(Object? json) {
    try {
      return utf8.encode(jsonEncode(json));
    } on JsonUnsupportedObjectError {
      return null;
    }
  }
}

/// What is still to be sent to one caller: sent in order, at the caller's pace, a slice at a time. A caller that
/// takes nothing of a slice for the time it is given has stopped reading: [gone] completes and the rest is let go.
class _Out {
  _Out(this._socket, this._wait, this._count);

  final Socket _socket;
  final Duration _wait;

  /// Told the bytes added (and, negative, sent or let go), for the door's total.
  final void Function(int bytes) _count;
  final _queue = Queue<List<int>>();
  final _gone = Completer<void>();
  Future<void>? _pump;

  /// Bytes not yet taken by the caller.
  int queued = 0;

  /// Why the caller is taken to be gone.
  Object? failure;

  /// Called whenever a slice was taken.
  void Function()? onLess;

  static const _slice = 64 << 10;

  Future<void> get gone => _gone.future;

  void add(List<int> bytes) {
    if (failure != null || bytes.isEmpty) return;
    _queue.add(bytes);
    queued += bytes.length;
    _count(bytes.length);
    _pump ??= _run();
  }

  /// Completes when everything added has been taken; throws when the caller stopped taking.
  Future<void> sent() async {
    while (_pump != null) {
      await _pump;
    }
    if (failure case final failure?) throw failure;
  }

  Future<void> _run() async {
    try {
      while (_queue.isNotEmpty) {
        final slice = BytesBuilder(copy: false)..add(_queue.removeFirst());
        while (_queue.isNotEmpty && slice.length + _queue.first.length <= _slice) {
          slice.add(_queue.removeFirst());
        }
        final n = slice.length;
        _socket.add(slice.takeBytes());
        // Per slice: a caller that reads slowly still takes each one in time.
        await _socket.flush().timeout(_wait);
        queued -= n;
        _count(-n);
        onLess?.call();
      }
    } on Object catch (e) {
      failure = e;
      _queue.clear();
      _count(-queued);
      queued = 0;
      if (!_gone.isCompleted) _gone.complete();
    } finally {
      _pump = null;
    }
  }
}

/// How long each caller must wait after a wrong key before its next wrong key is even looked at: 1 s after the first,
/// doubling with each one after that up to a minute; forgotten after 15 minutes without a wrong one. (Guessing a key
/// is hopeless anyway; this keeps a guesser from keeping the PC busy.)
class KeyWaits {
  KeyWaits({this.maxCallers = 4096});

  /// The most callers remembered; past it the one remembered longest ago is forgotten, so a flood of addresses cannot
  /// fill the memory.
  final int maxCallers;

  static const first = Duration(seconds: 1), longest = Duration(minutes: 1), forget = Duration(minutes: 15);

  final _waits = <String, ({Duration wait, DateTime last})>{};

  /// How long [who] still has to wait, or null when it may be checked now.
  Duration? waitLeft(String who, DateTime now) {
    final w = _waits[who];
    if (w == null) return null;
    if (now.difference(w.last) >= forget) {
      _waits.remove(who);
      return null;
    }
    final left = w.last.add(w.wait).difference(now);
    return left > Duration.zero ? left : null;
  }

  /// Records a wrong key from [who] at [now].
  void failed(String who, DateTime now) {
    final before = _waits.remove(who);
    final fresh = before == null || now.difference(before.last) >= forget;
    final wait = fresh ? first : before.wait * 2;
    _waits[who] = (wait: wait > longest ? longest : wait, last: now);
    if (_waits.length > maxCallers) _waits.remove(_waits.keys.first);
  }

  /// How many callers are remembered.
  int get length => _waits.length;
}

/// A plain-http listener that answers Let's Encrypt's http-01 check while a certificate is fetched: the outside door 80
/// is mapped to it. It serves only `GET /.well-known/acme-challenge/<token>` for the tokens set; everything else is 404.
/// Or, started with [startTls] before the front door runs, one that answers the tls-alpn-01 check on the port outside
/// door 443 leads to.
class ChallengeListener {
  ChallengeListener._();

  final _servers = <HttpServer>[];
  final _tokens = <String, String>{};
  RawServerSocket? _tlsServer;
  final _tlsOpen = <RawSocket>{};

  /// [startTls]: the certificate tls-alpn-01's connections get; null: none is answered.
  SecurityContext? acmeTls;

  /// Connections [startTls] keeps at once: Let's Encrypt opens a few; past it new ones are dropped at once.
  static const maxTlsOpen = 32;

  /// Listens on [port] (0: the system picks one) for tls-alpn-01's check, IPv4 or with [ipv6] IPv6 only: a connection
  /// that offers `acme-tls/1` while [acmeTls] is set gets that certificate and is closed after its handshake; any
  /// other is closed at once. Each has [FrontDoor.handshakeWait] for all of it.
  static Future<ChallengeListener> startTls(int port, {bool ipv6 = false}) async {
    final l = ChallengeListener._();
    final server = await RawServerSocket.bind(
      ipv6 ? InternetAddress.anyIPv6 : InternetAddress.anyIPv4,
      port,
      v6Only: ipv6,
    );
    l._tlsServer = server;
    server.listen(l._acceptTls, onError: (_) {});
    return l;
  }

  void _acceptTls(RawSocket raw) {
    var over = false;
    late final Timer deadline;
    void end([Object? _]) {
      if (over) return;
      over = true;
      deadline.cancel();
      _tlsOpen.remove(raw);
      unawaited(raw.close().then<void>((_) {}, onError: (_) {}));
    }

    deadline = Timer(FrontDoor.handshakeWait, end);
    if (_tlsOpen.length >= maxTlsOpen) return end();
    _tlsOpen.add(raw);
    readClientHello(raw, (acme, subscription, bytes) {
      final challenge = acmeTls;
      if (over || !acme || challenge == null) return end();
      unawaited(answerAcmeTls(raw, challenge, subscription, bytes).whenComplete(end));
    }, end);
  }

  /// Listens on [port] (0: the system picks one) on every IPv4 address, or with [ipv6] on every IPv6 address only:
  /// the check comes over the kind of address the certificate is for, so nothing listens on the other.
  static Future<ChallengeListener> start(int port, {bool ipv6 = false}) async {
    final l = ChallengeListener._();
    final server = ipv6
        ? await HttpServer.bind(InternetAddress.anyIPv6, port, v6Only: true)
        : await HttpServer.bind(InternetAddress.anyIPv4, port);
    // It answers a few short questions and is up only while a certificate is fetched: nothing stays connected.
    server.idleTimeout = const Duration(seconds: 10);
    l._servers.add(server);
    server.listen(l._handle);
    return l;
  }

  /// The port listened on.
  int get port => _tlsServer?.port ?? _servers.first.port;

  void setChallenge(String token, String keyAuthorization) => _tokens[token] = keyAuthorization;

  void clearChallenge(String token) => _tokens.remove(token);

  /// Stops listening and drops every open connection.
  Future<void> stop() async {
    await Future.wait([for (final s in _servers) s.close(force: true)]);
    _servers.clear();
    await _tlsServer?.close();
    _tlsServer = null;
    for (final raw in _tlsOpen.toList()) {
      unawaited(raw.close().then<void>((_) {}, onError: (_) {}));
    }
    _tlsOpen.clear();
  }

  Future<void> _handle(HttpRequest req) async {
    final res = req.response;
    const prefix = '/.well-known/acme-challenge/';
    final path = req.uri.path;
    final answer = req.method == 'GET' && path.startsWith(prefix) ? _tokens[path.substring(prefix.length)] : null;
    try {
      if (answer == null) {
        res.statusCode = HttpStatus.notFound;
      } else {
        res.headers.contentType = ContentType('text', 'plain', charset: 'utf-8');
        res.write(answer);
      }
      await res.close();
    } catch (_) {}
  }
}

/// The most read of a new TLS connection before deciding whether it is Let's Encrypt's tls-alpn-01 check: one TLS
/// record header and the largest record a ClientHello may come in.
const maxClientHello = 5 + 16384;

/// Whether the TLS ClientHello at the start of [bytes] offers ALPN `acme-tls/1`: true or false, or null while more
/// bytes are needed (never past [maxClientHello]). Anything that is not one whole ClientHello in its first record
/// (another protocol, a malformed or split one) is false: the connection is then treated as an ordinary one, and
/// the TLS layer turns down what it cannot read.
bool? offersAcmeTls(List<int> bytes) {
  // Record: content type 22 (handshake), version, length; then the handshake: type 1 (ClientHello), 3-byte length.
  if (bytes.isNotEmpty && bytes[0] != 22) return false;
  if (bytes.length < 5) return null;
  final record = bytes[3] << 8 | bytes[4];
  if (record > 16384 || record < 4) return false;
  if (bytes.length < 5 + record) return null;
  if (bytes[5] != 1) return false;
  final end = 9 + (bytes[6] << 16 | bytes[7] << 8 | bytes[8]);
  if (end > 5 + record) return false;
  var at = 9 + 2 + 32; // version, random
  int take(int width) {
    if (at + width > end) throw const FormatException();
    var v = 0;
    for (var i = 0; i < width; i++) {
      v = v << 8 | bytes[at++];
    }
    return v;
  }

  try {
    // Each length is read first and then skipped (`at += take(n)` would add it to the position before the read).
    for (final width in const [1, 2, 1]) {
      final skip = take(width); // session id, cipher suites, compression methods
      at += skip;
    }
    if (at == end) return false; // no extensions
    final extensions = take(2);
    final extensionsEnd = at + extensions;
    if (extensionsEnd > end) return false;
    while (at < extensionsEnd) {
      final type = take(2), length = take(2), next = at + length;
      if (next > extensionsEnd) return false;
      if (type == 16) {
        // ALPN: a 2-byte list length, then names with a 1-byte length each.
        final list = take(2);
        final listEnd = at + list;
        if (listEnd > next) return false;
        while (at < listEnd) {
          final n = take(1);
          if (at + n > listEnd) return false;
          if (n == 10 && ascii.decode(bytes.sublist(at, at + n), allowInvalid: true) == 'acme-tls/1') return true;
          at += n;
        }
        return false;
      }
      at = next;
    }
    return false;
  } on FormatException {
    return false;
  }
}

/// Reads the start of a new TLS connection on [raw] (at most [maxClientHello] bytes) until [offersAcmeTls] can tell,
/// then calls [then] once, from inside the read, with the subscription and the bytes read: both go on to the TLS layer
/// right away ([RawSecureSocket.secureServer]'s `subscription` and `bufferedData`), so nothing is lost or read twice.
/// [gone]: the connection closed or failed first. A time limit is the caller's (closing [raw] ends the read).
void readClientHello(
  RawSocket raw,
  void Function(bool acme, StreamSubscription<RawSocketEvent> subscription, Uint8List bytes) then,
  void Function() gone,
) {
  // One buffer of the largest size: each read only adds to it, and [offersAcmeTls] answers at once until the whole
  // record is there, so a caller sending a byte at a time costs no more than one sending it all.
  final buffer = Uint8List(maxClientHello);
  var have = 0;
  var decided = false;
  void fail([Object? _]) {
    if (decided) return;
    decided = true;
    gone();
  }

  late final StreamSubscription<RawSocketEvent> subscription;
  subscription = raw.listen(
    (event) {
      if (decided) return;
      if (event != RawSocketEvent.read) {
        if (event == RawSocketEvent.readClosed || event == RawSocketEvent.closed) fail();
        return;
      }
      try {
        final piece = raw.read(maxClientHello - have);
        if (piece != null) {
          buffer.setRange(have, have + piece.length, piece);
          have += piece.length;
        }
      } on Object {
        return fail();
      }
      final acme = have >= maxClientHello ? false : offersAcmeTls(Uint8List.sublistView(buffer, 0, have));
      if (acme == null) return;
      decided = true;
      then(acme, subscription, buffer.sublist(0, have));
    },
    onError: fail,
    onDone: fail,
  );
}

/// Answers Let's Encrypt's tls-alpn-01 connection on [raw] with [challenge] (`acme-tls/1` only) and closes it once
/// the handshake is done: nothing else is served on it. Never throws.
Future<void> answerAcmeTls(
  RawSocket raw,
  SecurityContext challenge,
  StreamSubscription<RawSocketEvent> subscription,
  Uint8List bytes,
) async {
  try {
    final secure = await RawSecureSocket.secureServer(
      raw,
      challenge,
      subscription: subscription,
      bufferedData: bytes,
      supportedProtocols: const ['acme-tls/1'],
    );
    await secure.close();
  } on Object {
    // A handshake that failed or stopped half way: the caller closes the connection.
  }
}

/// The listening socket an HttpServer reads its connections from, fed by [FrontDoor._accept] with the connections it
/// let in (counted, and for https with the handshake done).
class _Accepted extends Stream<Socket> implements ServerSocket {
  _Accepted(this.address, this.port);

  @override
  final InternetAddress address;
  @override
  final int port;
  final _out = StreamController<Socket>();

  void add(Socket socket) => _out.isClosed ? socket.destroy() : _out.add(socket);

  @override
  Future<ServerSocket> close() async {
    unawaited(_out.close());
    return this;
  }

  @override
  StreamSubscription<Socket> listen(
    void Function(Socket event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => _out.stream.listen(onData, onError: onError, onDone: onDone, cancelOnError: cancelOnError);
}

/// A connection that tells when it is closed, so its place can be given back: Dart's own `done` stays silent when the
/// server drops a connection, but the server and the door end every connection through [destroy].
class _Counted extends Stream<Uint8List> implements Socket {
  _Counted(this._socket, this._closed);

  final Socket _socket;
  void Function()? _closed;

  @override
  void destroy() {
    _socket.destroy();
    final closed = _closed;
    _closed = null;
    closed?.call();
  }

  @override
  StreamSubscription<Uint8List> listen(
    void Function(Uint8List event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => _socket.listen(onData, onError: onError, onDone: onDone, cancelOnError: cancelOnError);

  @override
  Encoding get encoding => _socket.encoding;
  @override
  set encoding(Encoding value) => _socket.encoding = value;
  @override
  void add(List<int> data) => _socket.add(data);
  @override
  void addError(Object error, [StackTrace? stackTrace]) => _socket.addError(error, stackTrace);
  @override
  Future<void> addStream(Stream<List<int>> stream) => _socket.addStream(stream);
  @override
  Future<void> flush() => _socket.flush();
  @override
  Future<void> close() => _socket.close();
  @override
  Future<void> get done => _socket.done;
  @override
  void write(Object? object) => _socket.write(object);
  @override
  void writeAll(Iterable<Object?> objects, [String separator = '']) => _socket.writeAll(objects, separator);
  @override
  void writeln([Object? object = '']) => _socket.writeln(object);
  @override
  void writeCharCode(int charCode) => _socket.writeCharCode(charCode);
  @override
  int get port => _socket.port;
  @override
  int get remotePort => _socket.remotePort;
  @override
  InternetAddress get address => _socket.address;
  @override
  InternetAddress get remoteAddress => _socket.remoteAddress;
  @override
  bool setOption(SocketOption option, bool enabled) => _socket.setOption(option, enabled);
  @override
  Uint8List getRawOption(RawSocketOption option) => _socket.getRawOption(option);
  @override
  void setRawOption(RawSocketOption option) => _socket.setRawOption(option);
}
