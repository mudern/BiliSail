import 'dart:convert';

import '../domain/sync_room.dart';
import '../domain/sync_room_transport.dart';
import '../domain/sync_video_ref.dart';

/// Decodes server frames and encodes client frames of the room protocol.
///
/// Everything arriving from the network is untrusted: each decoder validates
/// shape and ranges and returns null rather than throwing, so one malformed
/// frame can never take a room down.
final class SyncRoomCodec {
  const SyncRoomCodec();

  static const _maxFrameBytes = 64 * 1024;
  static const _maxMembers = 64;
  static const _maxPlaybackRate = 16.0;
  static const _minPlaybackRate = 0.1;

  static final RegExp _roomCode = RegExp(r'^[A-Z0-9]{6}$');
  static final RegExp _token = RegExp(r'^[A-Za-z0-9_-]{16,128}$');

  /// `ROOMCODE:JOINTOKEN`, or null when it is not shaped like one.
  static ({String code, String token})? parseInvite(String raw) {
    final separator = raw.indexOf(':');
    if (separator <= 0 || separator == raw.length - 1) return null;
    final code = raw.substring(0, separator).trim().toUpperCase();
    final token = raw.substring(separator + 1).trim();
    if (!_roomCode.hasMatch(code) || !_token.hasMatch(token)) return null;
    return (code: code, token: token);
  }

  /// Parses a frame. Returns null for anything that is not JSON, not an
  /// object with string `type`, too large, or of a type this client ignores.
  SyncRoomMessage? decode(String text) {
    if (text.isEmpty || utf8.encode(text).length > _maxFrameBytes) return null;
    final Object? decoded;
    try {
      decoded = jsonDecode(text);
    } on FormatException {
      return null;
    }
    if (decoded is! Map<String, Object?>) return null;
    final type = decoded['type'];
    final payload = decoded['payload'];
    if (type is! String) return null;
    return SyncRoomMessage(
      type,
      payload is Map<String, Object?> ? payload : const {},
    );
  }

  String encode(SyncRoomMessage message) =>
      jsonEncode({'type': message.type, 'payload': message.payload});

  SyncRoomMessage createRoom({String displayName = 'BiliSail'}) =>
      SyncRoomMessage(SyncRoomMessage.createRoom, {
        'protocolVersion': SyncRoomMessage.protocolVersion,
        'displayName': displayName,
      });

  /// [invite] must already be validated by [parseInvite].
  SyncRoomMessage joinRoom(
    ({String code, String token}) invite, {
    String displayName = 'BiliSail',
  }) => SyncRoomMessage(SyncRoomMessage.joinRoom, {
    'protocolVersion': SyncRoomMessage.protocolVersion,
    'displayName': displayName,
    'roomCode': invite.code,
    'joinToken': invite.token,
  });

  SyncRoomMessage leaveRoom(String memberToken) =>
      SyncRoomMessage(SyncRoomMessage.leaveRoom, {'memberToken': memberToken});

  SyncRoomMessage requestState(String memberToken) => SyncRoomMessage(
    SyncRoomMessage.requestState,
    {'memberToken': memberToken},
  );

  SyncRoomMessage shareVideo({
    required String memberToken,
    required SyncVideoRef video,
    required String title,
    required SyncOutgoingPlayback playback,
  }) => SyncRoomMessage(SyncRoomMessage.shareVideo, {
    'memberToken': memberToken,
    'video': {'videoId': video.id, 'url': video.url.toString(), 'title': title},
    'playback': _playbackJson(video.url.toString(), playback),
  });

  SyncRoomMessage updatePlayback({
    required String memberToken,
    required String sharedUrl,
    required SyncOutgoingPlayback playback,
  }) => SyncRoomMessage(SyncRoomMessage.updatePlayback, {
    'memberToken': memberToken,
    'playback': _playbackJson(sharedUrl, playback),
  });

  Map<String, Object?> _playbackJson(String url, SyncOutgoingPlayback p) => {
    'url': url,
    'currentTime': p.position.inMicroseconds / Duration.microsecondsPerSecond,
    'playState': p.playing ? 'playing' : 'paused',
    'playbackRate': p.rate,
    'updatedAt': p.updatedAtMilliseconds,
    'serverTime': 0,
    'actorId': p.actorId,
    'seq': p.sequence,
    if (p.explicitSeek) 'syncIntent': 'explicit-seek',
    if (p.explicitRateChange) 'syncIntent': 'explicit-ratechange',
    if (p.userInitiated) 'userInitiated': true,
  };

  /// Credentials from `room:created` / `room:joined`.
  SyncCredentials? credentials(SyncRoomMessage message) {
    final p = message.payload;
    final roomCode = _string(p['roomCode']);
    final memberToken = _string(p['memberToken']);
    final memberId = _string(p['memberId']);
    if (roomCode == null || !_roomCode.hasMatch(roomCode)) return null;
    if (memberToken == null || memberId == null) return null;
    final joinToken = _string(p['joinToken']);
    return SyncCredentials(
      roomCode: roomCode,
      memberToken: memberToken,
      memberId: memberId,
      joinToken: joinToken,
    );
  }

  /// Members, shared video and playback from a `room:state` frame. Fields
  /// that fail validation are dropped individually.
  SyncRoomUpdate? roomUpdate(SyncRoomMessage message) {
    final p = message.payload;
    final roomCode = _string(p['roomCode']);
    if (roomCode == null) return null;
    final rawMembers = p['members'];
    final members = <SyncMember>[];
    if (rawMembers is List<Object?>) {
      for (final entry in rawMembers.take(_maxMembers)) {
        if (entry is! Map<String, Object?>) continue;
        final id = _string(entry['id']);
        final name = _string(entry['name']);
        if (id != null && name != null) {
          members.add(SyncMember(id: id, name: name));
        }
      }
    }
    final video = p['sharedVideo'];
    final sharedUrl = video is Map<String, Object?>
        ? _string(video['url'])
        : null;
    final sharedTitle = video is Map<String, Object?>
        ? _clip(_string(video['title']), 128)
        : null;
    return SyncRoomUpdate(
      roomCode: roomCode,
      members: List.unmodifiable(members),
      // Null for "nothing shared". A URL this app cannot play still yields a
      // title, so the dialog can say so instead of implying an empty room.
      shared: sharedUrl == null ? null : SyncVideoRef.parse(sharedUrl),
      sharedUrl: sharedUrl,
      sharedTitle: sharedTitle,
      playback: _playback(p['playback'], _int(p['playbackAgeMs'])),
    );
  }

  /// `{roomCode, member}` of a `room:member-joined` / `room:member-left`.
  ({String roomCode, SyncMember member})? memberEvent(SyncRoomMessage message) {
    final p = message.payload;
    final roomCode = _string(p['roomCode']);
    final member = p['member'];
    if (roomCode == null || member is! Map<String, Object?>) return null;
    final id = _string(member['id']);
    final name = _string(member['name']);
    if (id == null || name == null) return null;
    return (roomCode: roomCode, member: SyncMember(id: id, name: name));
  }

  /// Error code of an `error` frame, or null when it carries none.
  String? errorCode(SyncRoomMessage message) =>
      _clip(_string(message.payload['code']), 64);

  SyncPlayback? _playback(Object? raw, int? ageMs) {
    if (raw is! Map<String, Object?>) return null;
    final url = _string(raw['url']);
    final position = _number(raw['currentTime']);
    final rate = _number(raw['playbackRate']);
    final actorId = _string(raw['actorId']);
    final sequence = _int(raw['seq']);
    final serverTime = _int(raw['serverTime']);
    if (url == null ||
        position == null ||
        rate == null ||
        actorId == null ||
        sequence == null ||
        serverTime == null) {
      return null;
    }
    if (position < 0 || position > _maxPositionSeconds) return null;
    if (rate < _minPlaybackRate || rate > _maxPlaybackRate) return null;
    final intent = _string(raw['syncIntent']);
    return SyncPlayback(
      url: Uri.tryParse(url) ?? Uri(),
      positionSeconds: position,
      playing: raw['playState'] == 'playing',
      rate: rate,
      actorId: actorId,
      sequence: sequence,
      serverTime: serverTime,
      age: Duration(milliseconds: (ageMs ?? 0).clamp(0, 86400000)),
      explicitSeek: intent == 'explicit-seek',
    );
  }

  static const _maxPositionSeconds = 365 * 24 * 3600.0;

  static String? _string(Object? value) =>
      value is String && value.isNotEmpty ? value : null;

  static String? _clip(String? value, int max) => value == null
      ? null
      : value.length <= max
      ? value
      : value.substring(0, max);

  static double? _number(Object? value) =>
      value is num && value.isFinite ? value.toDouble() : null;

  static int? _int(Object? value) => value is int
      ? value
      : value is num && value.isFinite && value == value.roundToDouble()
      ? value.toInt()
      : null;
}

/// What the local player is doing, as sent to the room.
final class SyncOutgoingPlayback {
  const SyncOutgoingPlayback({
    required this.position,
    required this.playing,
    required this.rate,
    required this.actorId,
    required this.sequence,
    required this.updatedAtMilliseconds,
    this.explicitSeek = false,
    this.explicitRateChange = false,
    this.userInitiated = false,
  });

  final Duration position;
  final bool playing;
  final double rate;
  final String actorId;
  final int sequence;
  final int updatedAtMilliseconds;
  final bool explicitSeek;
  final bool explicitRateChange;
  final bool userInitiated;
}

/// Session credentials handed out by the server on create / join.
final class SyncCredentials {
  const SyncCredentials({
    required this.roomCode,
    required this.memberToken,
    required this.memberId,
    this.joinToken,
  });

  final String roomCode;
  final String memberToken;

  /// Our own member id. Used to recognise echoes of our own updates.
  final String memberId;

  /// Only present on `room:created`. This is what other members join with.
  final String? joinToken;
}

/// A decoded `room:state`.
final class SyncRoomUpdate {
  const SyncRoomUpdate({
    required this.roomCode,
    required this.members,
    required this.shared,
    required this.sharedUrl,
    required this.sharedTitle,
    required this.playback,
  });

  final String roomCode;
  final List<SyncMember> members;

  /// Parsed share URL, or null when nothing is shared or it is not playable.
  final SyncVideoRef? shared;

  /// Raw shared URL, kept so "shared but unsupported" is distinguishable.
  final String? sharedUrl;
  final String? sharedTitle;
  final SyncPlayback? playback;
}
