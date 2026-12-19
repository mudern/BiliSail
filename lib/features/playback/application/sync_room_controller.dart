import 'dart:async';

import 'package:bili_player/bili_player.dart';
import 'package:flutter/foundation.dart';

import '../../../domain/app_failure.dart';
import '../data/io_sync_room_transport.dart';
import '../data/sync_room_codec.dart';
import '../domain/content_playback.dart';
import '../domain/sync_room.dart';
import '../domain/sync_room_transport.dart';
import '../domain/sync_video_ref.dart';
import 'playback_session.dart';
import 'sync_player_binding.dart';

/// Where a room gets its server and connection from. The app supplies the
/// `dart:io` transport and an in-memory last server; tests substitute fakes
/// so that no socket is ever opened.
abstract interface class SyncRoomEnvironment {
  SyncRoomTransport get transport;

  /// Server used to prefill the join form, or null on first use. Kept for
  /// the life of the process only.
  Uri? get lastServer;
  set lastServer(Uri? server);
}

/// Default environment over the real transport.
final class MemorySyncRoomEnvironment implements SyncRoomEnvironment {
  @override
  SyncRoomTransport transport = const IoSyncRoomTransport();

  @override
  Uri? lastServer;
}

/// Follows a video another member shared. The page opens it through its own
/// navigation so history, queues and part selection behave as usual.
typedef SyncOpenVideo = void Function(SyncVideoRef video);

/// Whether [session] has something a room can share and keep in step.
///
/// A room carries a Bilibili video page, so a live stream or a downloaded
/// file has nothing to offer, and a player that is only casting elsewhere
/// has no local picture to drive.
bool canWatchTogether(PlaybackSession session) =>
    !session.isLive &&
    session.contentTarget is! OfflinePlaybackTarget &&
    !session.isCastingRemotely;

/// Drives one watch-together room for one playback owner.
///
/// The controller owns the protocol state: connecting, joining, sharing and
/// leaving. It also owns a [SyncPlayerBinding], so play, pause, seek and rate
/// changes travel both ways while the shared video matches the local one.
///
/// Lifecycle follows the casting controller: the page creates it, passes an
/// [isCurrent] guard, and disposes it when the page goes away. Every late
/// callback re-checks that guard together with a per-attempt counter, so a
/// response for a closed page or a previous connection can never touch newer
/// state.
class SyncRoomController extends ChangeNotifier {
  SyncRoomController({
    required this.environment,
    required this.session,
    required this.isCurrent,
    required this._openVideo,
    this.connectTimeout = const Duration(seconds: 15),
    this.heartbeatInterval = const Duration(seconds: 4),
    Duration Function()? monotonicNow,
    int Function()? wallClockMilliseconds,
  }) : _now = monotonicNow ?? _stopwatchClock(),
       _wall = wallClockMilliseconds ?? _systemWallClock() {
    _binding = SyncPlayerBinding(
      session: session,
      selfId: () => _credentials?.memberId,
      now: _now,
      onLocalChange: _onLocalChange,
    );
  }

  final SyncRoomEnvironment environment;
  final PlaybackSession session;

  /// False once the owning page is gone or its account changed.
  final bool Function() isCurrent;
  final Duration connectTimeout;
  final Duration heartbeatInterval;
  final Duration Function() _now;
  final int Function() _wall;
  final void Function(SyncVideoRef video) _openVideo;
  final _codec = const SyncRoomCodec();
  late final SyncPlayerBinding _binding;

  static Duration Function() _stopwatchClock() {
    final clock = Stopwatch()..start();
    return () => clock.elapsed;
  }

  static int Function() _systemWallClock() {
    final clock = Stopwatch()..start();
    final origin = DateTime.now().millisecondsSinceEpoch;
    return () => origin + clock.elapsedMilliseconds;
  }

  SyncRoomState _state = const SyncRoomState.idle();
  SyncRoomConnection? _connection;
  StreamSubscription<SyncRoomMessage>? _incoming;
  SyncCredentials? _credentials;
  int _attempt = 0;
  int _sequence = 0;
  bool _disposed = false;

  /// Room state for the dialog to render.
  SyncRoomState get state => _state;

  /// Video the player is showing, when a room could sync it.
  SyncVideoRef? get currentVideo => _binding.currentVideo;

  /// True while the local player is showing the room's shared video.
  bool get followsShared => _binding.followsShared;

  /// False once the owning page is gone or the account changed. The page
  /// uses it to discard a controller whose room can no longer be shown.
  bool get isValid => !_disposed && isCurrent();

  // ---------------------------------------------------------------------------
  // Sharing and outbound updates
  // ---------------------------------------------------------------------------

  /// Shares the video being played with the room at its present position.
  void shareCurrent() {
    final credentials = _credentials;
    final video = currentVideo;
    if (credentials == null || video == null) return;
    final change = _localChange(userInitiated: true);
    if (change == null) return;
    _connection?.send(
      _codec.shareVideo(
        memberToken: credentials.memberToken,
        video: video,
        title: _shareTitle,
        playback: _outgoing(change, credentials, seek: false, rate: false),
      ),
    );
  }

  String get _shareTitle {
    final title = (session.contentTitle ?? session.detail?.summary.title ?? '')
        .trim();
    if (title.isEmpty) return 'BiliSail';
    return title.length <= 128 ? title : title.substring(0, 128);
  }

  /// The binding reports a change the user made to the player.
  void _onLocalChange(LocalPlaybackChange change) {
    final credentials = _credentials;
    if (credentials == null || !followsShared) return;
    _connection?.send(
      _codec.updatePlayback(
        memberToken: credentials.memberToken,
        video: change.video,
        playback: _outgoing(
          change,
          credentials,
          seek: change.seek,
          rate: change.rateChange,
        ),
      ),
    );
  }

  /// Refreshes the room's position while this member is the one driving
  /// playback, so a member joining late starts from the real position.
  void _startHeartbeat() {
    _stopHeartbeat();
    _heartbeat = Timer.periodic(heartbeatInterval, (_) {
      final credentials = _credentials;
      if (_disposed || credentials == null) return;
      final change = _binding.heartbeat();
      if (change == null) return;
      _connection?.send(
        _codec.updatePlayback(
          memberToken: credentials.memberToken,
          video: change.video,
          playback: _outgoing(change, credentials, seek: false, rate: false),
        ),
      );
    });
  }

  LocalPlaybackChange? _localChange({required bool userInitiated}) {
    final snapshot = session.snapshots.value;
    final video = currentVideo;
    if (video == null) return null;
    return LocalPlaybackChange(
      video: video,
      position: snapshot.position,
      playing: snapshot.phase == PlaybackPhase.playing,
      rate: snapshot.rate,
      seek: false,
      rateChange: false,
    );
  }

  SyncOutgoingPlayback _outgoing(
    LocalPlaybackChange change,
    SyncCredentials credentials, {
    required bool seek,
    required bool rate,
  }) => SyncOutgoingPlayback(
    position: change.position,
    playing: change.playing,
    rate: change.rate,
    actorId: credentials.memberId,
    sequence: ++_sequence,
    updatedAtMilliseconds: _wall(),
    explicitSeek: seek,
    explicitRateChange: rate,
    // A heartbeat is housekeeping; anything else is the user's doing.
    userInitiated: seek || rate || change.playing,
  );

  void _publish(SyncRoomState state) {
    if (_disposed) return;
    _state = state;
    notifyListeners();
  }

  // ---------------------------------------------------------------------------
  // Room commands
  // ---------------------------------------------------------------------------

  /// Starts a new room on [rawServer]. Resolves once joined or failed.
  Future<void> createRoom(String rawServer) async {
    final server = _parseServer(rawServer);
    if (server == null) {
      _publish(_state.endedWith(SyncRoomError.invalidServer));
      return;
    }
    await _begin(server, null);
  }

  /// Joins the room named by [rawInvite] on [rawServer].
  Future<void> joinRoom(String rawServer, String rawInvite) async {
    final server = _parseServer(rawServer);
    if (server == null) {
      _publish(_state.endedWith(SyncRoomError.invalidServer));
      return;
    }
    final invite = SyncRoomCodec.parseInvite(rawInvite);
    if (invite == null) {
      _publish(_state.endedWith(SyncRoomError.invalidInvite));
      return;
    }
    await _begin(server, invite);
  }

  /// Leaves the current room, if any. Always safe to call.
  Future<void> leave() async {
    final (connection, credentials) = _detach();
    await _close(connection, credentials);
    if (!_disposed && _state.phase != SyncRoomPhase.idle) {
      _publish(_state.endedWith(null));
    }
  }

  /// Stops every timer and subscription and forgets the connection, all
  /// synchronously. Returns what still has to be closed politely.
  ///
  /// Kept free of awaits on purpose: `dispose` cannot wait, and under a
  /// paused event loop an `async` body might never get to run. Everything
  /// that must happen no matter what happens here.
  (SyncRoomConnection?, SyncCredentials?) _detach() {
    ++_attempt;
    _connectTimer?.cancel();
    _connectTimer = null;
    _stopHeartbeat();
    final connection = _connection;
    final credentials = _credentials;
    _connection = null;
    _credentials = null;
    // Cancelling a broadcast subscription is synchronous for this stream;
    // the returned future only waits for the listener's cleanup.
    unawaited(_incoming?.cancel());
    _incoming = null;
    _sequence = 0;
    _followedUrl = null;
    _binding.sharedVideoChanged(null);
    return (connection, credentials);
  }

  Future<void> _close(
    SyncRoomConnection? connection,
    SyncCredentials? credentials,
  ) async {
    if (connection == null) return;
    // Tell the server we left on purpose so the other members see it at
    // once rather than after the socket times out.
    if (credentials != null) {
      connection.send(_codec.leaveRoom(credentials.memberToken));
    }
    await connection.close();
  }

  Future<void> _begin(Uri server, ({String code, String token})? invite) async {
    await leave();
    if (_disposed) return;
    final attempt = ++_attempt;
    // Remembered so that, once joined, the invite can be offered to others.
    _joiningToken = invite?.token;
    environment.lastServer = server;
    _publish(_state.connectingTo(server));
    final SyncRoomConnection connection;
    try {
      connection = await environment.transport.connect(server, connectTimeout);
    } on AppFailure catch (failure) {
      if (_stale(attempt)) return;
      _publish(
        _state.endedWith(
          SyncRoomException.fromFailure(failure)?.error ??
              SyncRoomError.disconnected,
        ),
      );
      return;
    }
    if (_stale(attempt)) {
      // The user moved on while the handshake was in flight. Nothing may be
      // bound to this connection, so simply drop it.
      await connection.close();
      return;
    }
    _connection = connection;
    // Every callback carries its attempt number, so a frame from a
    // superseded connection or a page that went away is dropped on arrival.
    _incoming = connection.messages.listen(
      (message) {
        if (!_stale(attempt)) _onMessage(message);
      },
      onError: (Object _) => _onDropped(attempt),
      onDone: () => _onDropped(attempt),
    );
    _connectTimer = Timer(connectTimeout, () => _onDropped(attempt));
    connection.send(
      invite == null ? _codec.createRoom() : _codec.joinRoom(invite),
    );
  }

  /// True when [attempt] has been superseded or this controller is gone.
  bool _stale(int attempt) => _disposed || attempt != _attempt || !isCurrent();

  /// Validates a user-entered server address. Only `ws://` to loopback and
  /// any `wss://` are accepted, so a join token never travels in clear.
  static Uri? _parseServer(String raw) {
    final text = raw.trim();
    if (text.isEmpty || text.length > 2048) return null;
    final Uri uri;
    try {
      uri = Uri.parse(text);
    } on FormatException {
      return null;
    }
    if (uri.scheme != 'ws' && uri.scheme != 'wss') return null;
    if (uri.host.isEmpty || uri.userInfo.isNotEmpty || uri.hasFragment) {
      return null;
    }
    return uri;
  }

  Timer? _connectTimer;
  Timer? _heartbeat;
  String? _followedUrl;

  void _stopHeartbeat() {
    _heartbeat?.cancel();
    _heartbeat = null;
  }

  // ---------------------------------------------------------------------------
  // Server messages
  // ---------------------------------------------------------------------------

  void _onMessage(SyncRoomMessage message) {
    if (_disposed) return;
    switch (message.type) {
      case SyncRoomMessage.created:
      case SyncRoomMessage.joined:
        _onJoined(message);
      case SyncRoomMessage.state:
        _onState(message);
      case SyncRoomMessage.memberJoined:
      case SyncRoomMessage.memberLeft:
        _onMemberEvent();
      case SyncRoomMessage.failure:
        _onFailure(message);
    }
  }

  void _onJoined(SyncRoomMessage message) {
    if (_state.phase != SyncRoomPhase.connecting) return;
    final credentials = _codec.credentials(message);
    if (credentials == null) {
      _endWith(SyncRoomError.disconnected);
      return;
    }
    _connectTimer?.cancel();
    _connectTimer = null;
    _credentials = credentials;
    _sequence = 0;
    // A joined member has no join token of its own to hand out, but the one
    // it joined with still works for the room, so keep offering it.
    final joinToken = credentials.joinToken ?? _joiningToken;
    _publish(
      _state.joinedAs(
        roomCode: credentials.roomCode,
        invite: joinToken == null ? '' : '${credentials.roomCode}:$joinToken',
        self: credentials.memberId,
      ),
    );
    _startHeartbeat();
    // Ask for the authoritative state at once: the room may already have a
    // shared video and a position to join at.
    _connection?.send(_codec.requestState(credentials.memberToken));
  }

  /// Token we are joining with, kept so the invite can be re-offered.
  String? _joiningToken;

  void _onState(SyncRoomMessage message) {
    if (!_state.isJoined) return;
    final update = _codec.roomUpdate(message);
    if (update == null || update.roomCode != _state.roomCode) return;
    if (update.members.isEmpty) {
      _endWith(SyncRoomError.roomNotFound);
      return;
    }
    final previous = _state.playback;
    final playback = update.playback;
    // Member list churn makes the server resend the current playback. It is
    // the same command, not a new one, so do not hand it to the player again.
    final unchanged =
        playback != null && previous != null && playback.isSameUpdate(previous);
    _publish(
      _state.withRoomUpdate(
        members: update.members,
        shared: update.shared,
        sharedTitle: update.sharedTitle,
        playback: unchanged ? previous : playback,
      ),
    );
    _binding.sharedVideoChanged(_state.shared);
    _binding.onRemotePlayback(unchanged ? null : playback);
    _followShared(update.shared);
  }

  /// Opens a video another member shared when this page is not already on it.
  void _followShared(SyncVideoRef? shared) {
    if (shared == null || followsShared) return;
    final url = shared.url.toString();
    if (_followedUrl == url) return;
    _followedUrl = url;
    // Deferred so navigation never happens in the middle of a frame delivery.
    scheduleMicrotask(() {
      if (!_disposed && isCurrent()) _openVideo(shared);
    });
  }

  /// Opens the room's shared video on the user's request, such as through
  /// the dialog's button after an automatic follow was declined or missed.
  void openShared() {
    final shared = _state.shared;
    if (_disposed || shared == null || !isCurrent()) return;
    _followedUrl = shared.url.toString();
    _openVideo(shared);
  }

  void _onMemberEvent() {
    if (!_state.isJoined) return;
    // The server may follow a member change with a full state. Request the
    // authoritative list instead of counting the event twice.
    final token = _credentials?.memberToken;
    if (token != null) _connection?.send(_codec.requestState(token));
  }

  void _onFailure(SyncRoomMessage message) {
    final code = _codec.errorCode(message);
    final error = switch (code) {
      'room_not_found' => SyncRoomError.roomNotFound,
      'join_token_invalid' => SyncRoomError.joinTokenInvalid,
      'origin_not_allowed' => SyncRoomError.originNotAllowed,
      'member_token_invalid' || 'not_in_room' => SyncRoomError.roomNotFound,
      _ => null,
    };
    if (error != null) {
      _endWith(error);
      return;
    }
    if (_state.isJoined) {
      // A single share or update was refused, most often by rate limiting. The
      // room itself is intact, so surface it and let the user retry.
      _publish(_state.withError(SyncRoomError.disconnected));
    } else {
      _endWith(SyncRoomError.disconnected);
    }
  }

  void _onDropped(int attempt) {
    if (_stale(attempt)) return;
    // The socket closed, or nothing came back before the timeout. While still
    // joining that is a failed attempt; once joined the room is simply gone.
    _endWith(SyncRoomError.disconnected);
  }

  /// Closes the connection and leaves the user on the join form with [error].
  void _endWith(SyncRoomError error) {
    _joiningToken = null;
    unawaited(
      leave().whenComplete(() {
        if (!_disposed) _publish(_state.endedWith(error));
      }),
    );
  }

  @override
  void dispose() {
    if (_disposed) return;
    // Detach first, synchronously, so no timer or subscription outlives this
    // object even if the event loop never yields again.
    final (connection, credentials) = _detach();
    _disposed = true;
    _binding.dispose();
    unawaited(_close(connection, credentials));
    super.dispose();
  }
}
