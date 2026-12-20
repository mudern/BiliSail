import 'sync_video_ref.dart';

/// How the local side is attached to a room right now.
enum SyncRoomPhase {
  /// Not in a room and not trying to join one.
  idle,

  /// A WebSocket handshake and `room:create` / `room:join` are in flight.
  connecting,

  /// Joined. [SyncRoomState.roomCode] and [SyncRoomState.invite] are set.
  joined,
}

/// Why a room attempt ended. Mapped to user-facing text in presentation.
enum SyncRoomError {
  /// Server URL was blank, malformed, or not `ws://` / `wss://`.
  invalidServer,

  /// Plain `ws://` to somewhere other than this device. Only `wss://` is
  /// accepted there, so a join token never travels in clear.
  insecureServer,

  /// Invite was not `ROOMCODE:JOINTOKEN`.
  invalidInvite,

  /// The server rejected our `Origin`; its operator must allow BiliSail.
  originNotAllowed,

  /// Room code unknown, or the room expired since the invite was made.
  roomNotFound,

  /// Join token was wrong or already used.
  joinTokenInvalid,

  /// Server dropped us, or nothing arrived within the connect timeout.
  disconnected,
}

/// A playback snapshot as received from the room.
///
/// The position is anchored to the instant this object was created, so
/// [positionAt] can project it forward without a second clock.
final class SyncPlayback {
  const SyncPlayback({
    required this.url,
    required this.positionSeconds,
    required this.playing,
    required this.rate,
    required this.actorId,
    required this.sequence,
    required this.serverTime,
    required this.age,
    required this.explicitSeek,
  });

  final Uri url;
  final double positionSeconds;
  final bool playing;

  /// Playback rate. Always finite and in `0.1..16`.
  final double rate;

  /// Member that produced this state. Compared against our own id to drop
  /// echoes of updates we sent.
  final String actorId;
  final int sequence;
  final int serverTime;

  /// How old the snapshot already was when the server relayed it.
  final Duration age;

  /// True when the sender flagged an explicit seek rather than steady playback.
  final bool explicitSeek;

  /// Every field of a snapshot is non-null, so a plain `copyWith` is
  /// unambiguous here, unlike on [SyncRoomState].
  SyncPlayback copyWith({
    Uri? url,
    double? positionSeconds,
    bool? playing,
    double? rate,
    String? actorId,
    int? sequence,
    int? serverTime,
    Duration? age,
    bool? explicitSeek,
  }) => SyncPlayback(
    url: url ?? this.url,
    positionSeconds: positionSeconds ?? this.positionSeconds,
    playing: playing ?? this.playing,
    rate: rate ?? this.rate,
    actorId: actorId ?? this.actorId,
    sequence: sequence ?? this.sequence,
    serverTime: serverTime ?? this.serverTime,
    age: age ?? this.age,
    explicitSeek: explicitSeek ?? this.explicitSeek,
  );

  /// Position at [elapsed] after this snapshot was received.
  Duration positionAt(Duration elapsed) {
    final run = playing ? (age + elapsed).inMicroseconds * rate : 0.0;
    return Duration(
      microseconds: (positionSeconds * Duration.microsecondsPerSecond + run)
          .round(),
    );
  }

  /// Same sender and same update. Member list churn makes servers resend the
  /// current playback, which must not read as a new remote command.
  bool isSameUpdate(SyncPlayback other) =>
      actorId == other.actorId &&
      sequence == other.sequence &&
      serverTime == other.serverTime &&
      url == other.url;

  @override
  bool operator ==(Object other) =>
      other is SyncPlayback &&
      url == other.url &&
      positionSeconds == other.positionSeconds &&
      playing == other.playing &&
      rate == other.rate &&
      actorId == other.actorId &&
      sequence == other.sequence &&
      serverTime == other.serverTime &&
      age == other.age &&
      explicitSeek == other.explicitSeek;

  @override
  int get hashCode => Object.hash(
    url,
    positionSeconds,
    playing,
    rate,
    actorId,
    sequence,
    serverTime,
    age,
    explicitSeek,
  );
}

final class SyncMember {
  const SyncMember({required this.id, required this.name});

  final String id;
  final String name;

  @override
  bool operator ==(Object other) =>
      other is SyncMember && id == other.id && name == other.name;

  @override
  int get hashCode => Object.hash(id, name);
}

/// Immutable room snapshot. Every transition below states which fields it
/// keeps and which it clears; there is no general `copyWith` on purpose, so a
/// cleared field can never be mistaken for an unchanged one.
final class SyncRoomState {
  const SyncRoomState({
    this.phase = SyncRoomPhase.idle,
    this.server,
    this.roomCode,
    this.invite,
    this.self,
    this.members = const [],
    this.shared,
    this.sharedTitle,
    this.playback,
    this.error,
  });

  /// Nothing joined. [server] is remembered from the last attempt.
  const SyncRoomState.idle({this.server})
    : phase = SyncRoomPhase.idle,
      roomCode = null,
      invite = null,
      self = null,
      members = const [],
      shared = null,
      sharedTitle = null,
      playback = null,
      error = null;

  final SyncRoomPhase phase;

  /// Server we are attached to, or are trying to. Kept so the dialog can
  /// offer the last server again after leaving.
  final Uri? server;
  final String? roomCode;

  /// `ROOMCODE:JOINTOKEN` to hand to another member. Null while joining.
  final String? invite;

  /// Our own member id once joined.
  final String? self;
  final List<SyncMember> members;

  /// Video the room is sharing. Null until someone shares one, or when the
  /// shared page has no playable video or episode identity.
  final SyncVideoRef? shared;
  final String? sharedTitle;
  final SyncPlayback? playback;
  final SyncRoomError? error;

  bool get isJoined => phase == SyncRoomPhase.joined;
  int get memberCount => members.length;

  /// Handshake started against [server]. Nothing from a previous room remains.
  SyncRoomState connectingTo(Uri server) =>
      SyncRoomState(phase: SyncRoomPhase.connecting, server: server);

  /// `room:created` or `room:joined` accepted.
  SyncRoomState joinedAs({
    required String roomCode,
    required String invite,
    required String self,
  }) => SyncRoomState(
    phase: SyncRoomPhase.joined,
    server: server,
    roomCode: roomCode,
    invite: invite,
    self: self,
  );

  /// A `room:state` arrived. [shared] is null both for "nothing shared" and
  /// for "shared something this app cannot play"; [sharedTitle] tells the two
  /// apart for display.
  SyncRoomState withRoomUpdate({
    required List<SyncMember> members,
    required SyncVideoRef? shared,
    required String? sharedTitle,
    required SyncPlayback? playback,
  }) => SyncRoomState(
    phase: phase,
    server: server,
    roomCode: roomCode,
    invite: invite,
    self: self,
    members: members,
    shared: shared,
    sharedTitle: sharedTitle,
    playback: playback,
    error: null,
  );

  /// A retryable problem while still joined, such as a rejected share. The
  /// room itself is intact.
  SyncRoomState withError(SyncRoomError error) => SyncRoomState(
    phase: phase,
    server: server,
    roomCode: roomCode,
    invite: invite,
    self: self,
    members: members,
    shared: shared,
    sharedTitle: sharedTitle,
    playback: playback,
    error: error,
  );

  /// The room is gone. Leaves the user on the join form with [error] shown.
  SyncRoomState endedWith(SyncRoomError? error) =>
      SyncRoomState(phase: SyncRoomPhase.idle, server: server, error: error);
}
