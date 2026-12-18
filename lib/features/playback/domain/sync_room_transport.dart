import '../../../domain/app_failure.dart';
import 'sync_room.dart';

/// A message in the Bili-SyncPlay room protocol (version 6).
///
/// Every frame is `{"type": ..., "payload": {...}}`. [payload] is kept as a
/// plain map so the domain layer stays free of JSON and transport concerns.
final class SyncRoomMessage {
  const SyncRoomMessage(this.type, this.payload);

  final String type;
  final Map<String, Object?> payload;

  static const createRoom = 'room:create';
  static const joinRoom = 'room:join';
  static const leaveRoom = 'room:leave';
  static const shareVideo = 'video:share';
  static const updatePlayback = 'playback:update';
  static const requestState = 'sync:request';

  static const created = 'room:created';
  static const joined = 'room:joined';
  static const state = 'room:state';
  static const memberJoined = 'room:member-joined';
  static const memberLeft = 'room:member-left';
  static const failure = 'error';

  /// Protocol version this client speaks. Must stay in step with the server's
  /// `CURRENT_PROTOCOL_VERSION`; the server still accepts older ones.
  static const protocolVersion = 6;

  /// `Origin` the server must allow for this app. Deliberately not a real
  /// site: it identifies the app and can be confused with nobody.
  static const origin = 'https://bilisail.invalid';

  @override
  String toString() => 'SyncRoomMessage($type)';
}

/// One live connection to a room server. Created by [SyncRoomTransport].
abstract interface class SyncRoomConnection {
  /// Server frames. Completes when the server closes or the link drops.
  Stream<SyncRoomMessage> get messages;

  void send(SyncRoomMessage message);

  /// Closes politely. Safe to call more than once.
  Future<void> close();
}

/// Opens room connections. Implemented over `dart:io` in `data`; tests supply
/// an in-memory version.
abstract interface class SyncRoomTransport {
  /// Upgrades to a WebSocket and returns the live connection.
  ///
  /// Throws [AppFailure] with a [SyncRoomError] code in `message`:
  /// `SyncRoomError.originNotAllowed.name` on HTTP 403,
  /// `SyncRoomError.disconnected.name` on timeout or a refused upgrade.
  Future<SyncRoomConnection> connect(Uri server, Duration timeout);

  /// Whether the server address may be used from this build. Plain `ws://`
  /// is limited to loopback so a mistyped address never sends room traffic,
  /// which carries the join token, in clear over a network.
  bool allows(Uri server);
}

/// Pinpoints why a room attempt failed, for mapping to user-facing text.
final class SyncRoomException implements Exception {
  const SyncRoomException(this.error);

  final SyncRoomError error;

  static SyncRoomException? fromFailure(AppFailure failure) {
    for (final error in SyncRoomError.values) {
      if (failure.message == error.name) return SyncRoomException(error);
    }
    return null;
  }

  @override
  String toString() => 'SyncRoomException(${error.name})';
}
