import 'dart:async';

import 'package:bili_player/bili_player.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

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
    !session.isCastingRemotely &&
    (session.contentTarget == null ||
        session.contentTarget is PgcPlaybackTarget);

/// What one playback page offers to the room.
///
/// The room outlives the page it was opened on: following a shared video takes
/// the user to another page, and the room has to move with them. A page is
/// live while the user is on it or its sound is the one playing.
final class SyncRoomPage {
  SyncRoomPage({
    required this.session,
    required this.isLive,
    required this.openVideo,
  });

  final PlaybackSession session;
  final bool Function() isLive;

  /// Opens a video the way this page opens any other, through navigation.
  final SyncOpenVideo openVideo;
}

/// Drives the app's one watch-together room.
///
/// The controller owns the protocol state: connecting, joining, sharing and
/// leaving. Playback pages attach themselves with [attach]; the newest live
/// page provides the player that a [SyncPlayerBinding] keeps in step with the
/// room, both ways, while the shared video matches the local one. The room is
/// left shortly after the last page is gone.
///
/// Every late callback carries the attempt it belongs to, so a response for a
/// previous connection can never touch newer state. Detach is synchronous, so
/// no timer or subscription outlives the controller.
class SyncRoomController extends ChangeNotifier {
  SyncRoomController({
    required this.environment,
    this.connectTimeout = const Duration(seconds: 15),
    this.heartbeatInterval = const Duration(seconds: 4),
    this.emptyGrace = const Duration(seconds: 2),
    Duration Function()? monotonicNow,
    int Function()? wallClockMilliseconds,
  }) : _now = monotonicNow ?? _stopwatchClock(),
       _wall = wallClockMilliseconds ?? _systemWallClock();

  final SyncRoomEnvironment environment;
  final Duration connectTimeout;
  final Duration heartbeatInterval;
  final Duration Function() _now;
  final int Function() _wall;
  final _codec = const SyncRoomCodec();

  /// How long the room waits for another page after the last one is gone.
  final Duration emptyGrace;

  /// Pages that can show the room, oldest first.
  final _pages = <SyncRoomPage>[];

  /// Bound to the player of the live page; null while no page is live.
  SyncPlayerBinding? _binding;
  SyncRoomPage? _boundPage;
  String? _sharedUrl;
  Duration? _playbackReceivedAt;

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

  /// Video the player of the live page is showing, when a room could sync it.
  SyncVideoRef? get currentVideo => _binding?.currentVideo;

  /// True while that player is showing the room's shared video.
  bool get followsShared => _binding?.followsShared ?? false;

  /// Puts [page] last among the pages, so it is the one the room follows
  /// while it is live. Safe to call again on every return to the page.
  void attach(SyncRoomPage page) {
    if (_disposed) return;
    _pages
      ..remove(page)
      ..add(page);
    _emptyTimer?.cancel();
    _emptyTimer = null;
    _retarget();
    // The user may be back on a page that was hidden when a share arrived.
    _followShared(_state.shared);
  }

  /// Takes [page] away. The room is left once no page is left to show it,
  /// after [emptyGrace]: a page that replaces this one, as following a shared
  /// video does, only attaches once its first frame is up.
  void detach(SyncRoomPage page) {
    if (_disposed || !_pages.remove(page)) return;
    if (_pages.isNotEmpty) {
      _retarget();
      return;
    }
    _binding?.dispose();
    _binding = null;
    _boundPage = null;
    if (_state.phase == SyncRoomPhase.idle) return;
    _emptyTimer?.cancel();
    _emptyTimer = Timer(emptyGrace, () {
      _emptyTimer = null;
      if (!_disposed && _pages.isEmpty) unawaited(leave());
    });
  }

  /// The page the user is on: the newest attached page that is live.
  SyncRoomPage? get _livePage {
    for (var i = _pages.length - 1; i >= 0; i--) {
      final page = _pages[i];
      if (page.isLive() && canWatchTogether(page.session)) return page;
    }
    return null;
  }

  /// Updates ownership when the active page is hidden or starts casting.
  void refreshPlaybackPage() {
    _retarget();
    _followShared(_state.shared);
  }

  /// Binds the player of the live page, dropping the one bound before. A
  /// freshly bound player is told where the room is, so it falls in line as
  /// soon as it is ready.
  void _retarget() {
    if (_disposed) return;
    final page = _livePage;
    if (identical(page, _boundPage)) return;
    _boundPage = page;
    final session = page?.session;
    _binding?.dispose();
    final binding = session == null
        ? null
        : SyncPlayerBinding(
            session: session,
            selfId: () => _credentials?.memberId,
            now: _now,
            onLocalChange: _onLocalChange,
            onVideoChanged: () => scheduleMicrotask(() {
              if (!_disposed && identical(_boundPage, page)) {
                notifyListeners();
              }
            }),
          );
    _binding = binding;
    binding?.sharedVideoChanged(_state.shared);
    final playback = _state.playback;
    final receivedAt = _playbackReceivedAt;
    if (binding != null && playback != null && receivedAt != null) {
      binding.onRemotePlayback(
        playback.copyWith(age: playback.age + _now() - receivedAt),
        restoring: true,
      );
    }
    notifyListeners();
    _followShared(_state.shared);
  }

  // ---------------------------------------------------------------------------
  // Sharing and outbound updates
  // ---------------------------------------------------------------------------

  /// Shares the video being played with the room at its present position.
  void shareCurrent() {
    final credentials = _credentials;
    final binding = _binding;
    if (credentials == null || binding == null) return;
    final video = binding.currentVideo;
    if (video == null) return;
    if (_boundPage != _livePage) return;
    final snapshot = binding.session.snapshots.value;
    final change = LocalPlaybackChange(
      video: video,
      position: snapshot.position,
      playing: snapshot.phase == PlaybackPhase.playing,
      rate: snapshot.rate,
      seek: false,
      rateChange: false,
    );
    _connection?.send(
      _codec.shareVideo(
        memberToken: credentials.memberToken,
        video: video,
        title: _shareTitle(binding.session),
        playback: _outgoing(change, credentials, userInitiated: true),
      ),
    );
  }

  static String _shareTitle(PlaybackSession session) {
    final title = (session.contentTitle ?? session.detail?.summary.title ?? '')
        .trim();
    if (title.isEmpty) return 'BiliSail';
    return title.length <= 128 ? title : title.substring(0, 128);
  }

  /// The binding reports a change the user made to the player.
  void _onLocalChange(LocalPlaybackChange change) {
    final credentials = _credentials;
    final url = _sharedUrl;
    if (credentials == null ||
        url == null ||
        !followsShared ||
        _boundPage != _livePage) {
      return;
    }
    _connection?.send(
      _codec.updatePlayback(
        memberToken: credentials.memberToken,
        sharedUrl: url,
        playback: _outgoing(change, credentials, userInitiated: true),
      ),
    );
  }

  void _startHeartbeat() {
    _stopHeartbeat();
    _heartbeat = Timer.periodic(heartbeatInterval, (_) {
      final credentials = _credentials;
      final url = _sharedUrl;
      if (_disposed ||
          credentials == null ||
          url == null ||
          _boundPage != _livePage ||
          _state.playback?.actorId != credentials.memberId) {
        return;
      }
      final change = _binding?.heartbeat();
      if (change == null) return;
      _connection?.send(
        _codec.updatePlayback(
          memberToken: credentials.memberToken,
          sharedUrl: url,
          playback: _outgoing(change, credentials, userInitiated: false),
        ),
      );
    });
  }

  SyncOutgoingPlayback _outgoing(
    LocalPlaybackChange change,
    SyncCredentials credentials, {
    required bool userInitiated,
  }) => SyncOutgoingPlayback(
    position: change.position,
    playing: change.playing,
    rate: change.rate,
    actorId: credentials.memberId,
    sequence: ++_sequence,
    updatedAtMilliseconds: _wall(),
    explicitSeek: change.seek,
    explicitRateChange: change.rateChange && !change.seek,
    userInitiated: userInitiated,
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
    final (server, refusal) = _acceptServer(rawServer);
    if (server == null) {
      if (refusal != null) _publish(_state.withError(refusal));
      return;
    }
    await _begin(server, null);
  }

  /// Joins the room named by [rawInvite] on [rawServer].
  Future<void> joinRoom(String rawServer, String rawInvite) async {
    final (server, refusal) = _acceptServer(rawServer);
    if (server == null) {
      if (refusal != null) _publish(_state.withError(refusal));
      return;
    }
    final invite = SyncRoomCodec.parseInvite(rawInvite);
    if (invite == null) {
      _publish(_state.withError(SyncRoomError.invalidInvite));
      return;
    }
    await _begin(server, invite);
  }

  /// Leaves the current room, if any. Always safe to call.
  Future<void> leave() async {
    final (connection, credentials) = _drop();
    _publish(_state.endedWith(null));
    await _close(connection, credentials);
  }

  /// Stops every timer and subscription and forgets the connection, all
  /// synchronously. Returns what still has to be closed politely.
  ///
  /// Kept free of awaits on purpose: `dispose` cannot wait, and under a
  /// paused event loop an `async` body might never get to run. Everything
  /// that must happen no matter what happens here.
  (SyncRoomConnection?, SyncCredentials?) _drop() {
    ++_attempt;
    _connectTimer?.cancel();
    _connectTimer = null;
    _emptyTimer?.cancel();
    _emptyTimer = null;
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
    _sharedUrl = null;
    _playbackReceivedAt = null;
    _joiningToken = null;
    _binding?.sharedVideoChanged(null);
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
    if (_disposed) return;
    final (oldConnection, oldCredentials) = _drop();
    final attempt = _attempt;
    // Remembered so that, once joined, the invite can be offered to others.
    _joiningToken = invite?.token;
    environment.lastServer = server;
    _publish(_state.connectingTo(server));
    unawaited(_close(oldConnection, oldCredentials));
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
    // superseded connection is dropped on arrival.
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
  bool _stale(int attempt) => _disposed || attempt != _attempt;

  /// Checks a user-entered server address before anything is sent to it.
  /// Returns the address, or the reason it was refused.
  (Uri?, SyncRoomError?) _acceptServer(String raw) {
    final server = _parseServer(raw);
    if (server == null) return (null, SyncRoomError.invalidServer);
    if (!environment.transport.allows(server)) {
      return (
        null,
        server.scheme == 'ws'
            ? SyncRoomError.insecureServer
            : SyncRoomError.invalidServer,
      );
    }
    return (server, null);
  }

  /// Validates a user-entered server address. Only `ws://` and `wss://`
  /// without credentials or a fragment are accepted; which of the two is
  /// allowed for which host is the transport's say, see [SyncRoomTransport.allows].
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
  Timer? _emptyTimer;
  String? _followedUrl;
  int _followRevision = 0;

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
    _sharedUrl = update.shared == null ? null : update.sharedUrl;
    if (!unchanged) _playbackReceivedAt = playback == null ? null : _now();
    _publish(
      _state.withRoomUpdate(
        members: update.members,
        shared: update.shared,
        sharedTitle: update.sharedTitle,
        playback: unchanged ? previous : playback,
      ),
    );
    // The user may have moved to another page since the last frame.
    _retarget();
    _binding?.sharedVideoChanged(_state.shared);
    _binding?.onRemotePlayback(unchanged ? null : playback);
    _followShared(update.shared);
  }

  /// Opens a video another member shared when no page is already on it. The
  /// page used is the one the user is on, so the new page opens on top of it.
  void _followShared(SyncVideoRef? shared) {
    if (_disposed) return;
    if (shared == null) {
      _followedUrl = null;
      return;
    }
    final url = shared.url.toString();
    if (followsShared) {
      _followedUrl = url;
      return;
    }
    if (_followedUrl == url) return;
    final page = _livePage;
    if (page == null) return;
    _followedUrl = url;
    final attempt = _attempt;
    final revision = ++_followRevision;
    // Deferred so navigation never happens in the middle of a frame delivery.
    scheduleMicrotask(() {
      if (_stale(attempt) ||
          revision != _followRevision ||
          _followedUrl != url ||
          _state.shared != shared ||
          followsShared) {
        return;
      }
      if (identical(page, _livePage)) {
        page.openVideo(shared);
      } else if (_followedUrl == url) {
        // The user was on no page just then. Forget the attempt so the share
        // is followed once a page is back.
        _followedUrl = null;
      }
    });
  }

  /// Opens the room's shared video on the user's request, such as through
  /// the dialog's button after an automatic follow was declined or missed.
  ///
  /// When no playback page is attached (the room was opened from outside the
  /// player), [fallback] performs the same navigation through the app's
  /// workspace links.
  void openShared({SyncOpenVideo? fallback}) {
    final shared = _state.shared;
    if (_disposed || shared == null) return;
    final page = _livePage;
    if (page == null) {
      fallback?.call(shared);
      return;
    }
    _followedUrl = shared.url.toString();
    ++_followRevision;
    page.openVideo(shared);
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
    final (connection, credentials) = _drop();
    _publish(_state.endedWith(error));
    unawaited(_close(connection, credentials));
  }

  @override
  void dispose() {
    if (_disposed) return;
    // Detach first, synchronously, so no timer or subscription outlives this
    // object even if the event loop never yields again.
    final (connection, credentials) = _drop();
    _disposed = true;
    _pages.clear();
    _binding?.dispose();
    _binding = null;
    unawaited(_close(connection, credentials));
    super.dispose();
  }
}

/// The app's one watch-together room. A playback page joins it with
/// [SyncRoomController.attach] while the user is on it; the room is left when
/// the last page is gone, so following a shared video to another page keeps
/// the room rather than silently dropping out of it.
final watchTogetherProvider = Provider<SyncRoomController>((ref) {
  final controller = SyncRoomController(
    environment: MemorySyncRoomEnvironment(),
  );
  ref.onDispose(controller.dispose);
  return controller;
}, dependencies: const []);
