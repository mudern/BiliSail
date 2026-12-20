import 'package:bilisail/features/playback/data/io_sync_room_transport.dart';
import 'package:bilisail/features/playback/data/sync_room_codec.dart';
import 'package:bilisail/features/playback/domain/sync_room_transport.dart';
import 'package:bilisail/features/playback/domain/sync_video_ref.dart';
import 'package:flutter_test/flutter_test.dart';

const _bvid = 'BV1xx411c7mD';
const _videoUrl = 'https://www.bilibili.com/video/$_bvid';

void main() {
  const codec = SyncRoomCodec();

  group('SyncRoomCodec.parseInvite', () {
    test('splits a room code and join token', () {
      final invite = SyncRoomCodec.parseInvite('ABC123:token_token-1234567890');
      expect(invite?.code, 'ABC123');
      expect(invite?.token, 'token_token-1234567890');
    });

    test('uppercases the room code and trims surrounding space', () {
      expect(
        SyncRoomCodec.parseInvite(' abc123 : token_token-1234567890 ')?.code,
        'ABC123',
      );
    });

    test('rejects anything that is not ROOMCODE:JOINTOKEN', () {
      expect(SyncRoomCodec.parseInvite(''), isNull);
      expect(SyncRoomCodec.parseInvite('ABC123'), isNull);
      expect(SyncRoomCodec.parseInvite('ABC123:'), isNull);
      expect(SyncRoomCodec.parseInvite(':token_token-1234567890'), isNull);
      expect(SyncRoomCodec.parseInvite('AB12:token_token-1234567890'), isNull);
      expect(SyncRoomCodec.parseInvite('ABC123:short'), isNull);
      expect(SyncRoomCodec.parseInvite('ABC123:${'t' * 129}'), isNull);
      expect(
        SyncRoomCodec.parseInvite('ABC123:has space in itxxxxxxxx'),
        isNull,
      );
    });
  });

  group('SyncRoomCodec.decode', () {
    test('returns type and payload for a well-formed frame', () {
      final message = codec.decode('{"type":"room:state","payload":{"a":1}}');
      expect(message?.type, 'room:state');
      expect(message?.payload, {'a': 1});
    });

    test('accepts a frame without an object payload', () {
      final message = codec.decode('{"type":"ping"}');
      expect(message?.type, 'ping');
      expect(message?.payload, isEmpty);
    });

    test('returns null for malformed frames instead of throwing', () {
      for (final frame in [
        '',
        'not json',
        '[]',
        '"string"',
        '{"payload":{}}',
        '{"type":42}',
        'x' * (64 * 1024 + 1),
      ]) {
        expect(
          codec.decode(frame),
          isNull,
          reason: frame.length <= 20 ? frame : '${frame.substring(0, 20)}…',
        );
      }
    });

    test('rejects a number that is not valid JSON', () {
      // `NaN` and `Infinity` are not JSON, so the whole frame is refused
      // before any field is looked at.
      expect(codec.decode('{"type":"room:state","payload":{"x":NaN}}'), isNull);
      expect(
        codec.decode('{"type":"room:state","payload":{"x":Infinity}}'),
        isNull,
      );
    });

    test('round-trips through encode', () {
      final sent = codec.createRoom();
      final received = codec.decode(codec.encode(sent));
      expect(received?.type, SyncRoomMessage.createRoom);
      expect(received?.payload['protocolVersion'], 6);
      expect(received?.payload['displayName'], 'BiliSail');
    });
  });

  group('SyncRoomCodec credentials', () {
    test('reads room, member and join tokens', () {
      final credentials = codec.credentials(
        codec.decode(
          '{"type":"room:created","payload":{"roomCode":"ABC123",'
          '"memberId":"m1","memberToken":"mt","joinToken":"jtjtjtjtjtjtjtjt"}}',
        )!,
      );
      expect(credentials?.roomCode, 'ABC123');
      expect(credentials?.memberId, 'm1');
      expect(credentials?.memberToken, 'mt');
      expect(credentials?.joinToken, 'jtjtjtjtjtjtjtjt');
    });

    test('omits joinToken on a joined frame', () {
      final credentials = codec.credentials(
        codec.decode(
          '{"type":"room:joined","payload":{"roomCode":"ABC123",'
          '"memberId":"m1","memberToken":"mt"}}',
        )!,
      );
      expect(credentials?.joinToken, isNull);
    });

    test('rejects credentials missing a required field', () {
      expect(
        codec.credentials(
          codec.decode(
            '{"type":"room:created","payload":{"roomCode":"ABC123"}}',
          )!,
        ),
        isNull,
      );
      expect(
        codec.credentials(
          codec.decode(
            '{"type":"room:created","payload":{"roomCode":"bad",'
            '"memberId":"m1","memberToken":"mt"}}',
          )!,
        ),
        isNull,
      );
    });
  });

  group('SyncRoomCodec.roomUpdate', () {
    SyncRoomUpdate? update(String payload) => codec.roomUpdate(
      codec.decode('{"type":"room:state","payload":$payload}')!,
    );

    test('reads members, the shared video and playback', () {
      final state = update(
        '{"roomCode":"ABC123","members":[{"id":"a","name":"BiliSail"},'
        '{"id":"b","name":"Browser"}],'
        '"sharedVideo":{"url":"$_videoUrl","title":"A video"},'
        '"playbackAgeMs":1350,"playback":{"url":"$_videoUrl","currentTime":12.5,'
        '"playState":"playing","playbackRate":1.25,"actorId":"b","seq":3,'
        '"serverTime":9,"syncIntent":"explicit-seek"}}',
      );
      expect(state?.roomCode, 'ABC123');
      expect(state?.members.map((m) => m.name), ['BiliSail', 'Browser']);
      expect(state?.shared, const SyncVideoRef(bvid: _bvid));
      expect(state?.sharedTitle, 'A video');
      final playback = state!.playback!;
      expect(playback.positionSeconds, 12.5);
      expect(playback.playing, isTrue);
      expect(playback.rate, 1.25);
      expect(playback.actorId, 'b');
      expect(playback.sequence, 3);
      expect(playback.serverTime, 9);
      expect(playback.age, const Duration(milliseconds: 1350));
      expect(playback.explicitSeek, isTrue);
    });

    test('treats an empty room as nothing shared', () {
      final state = update('{"roomCode":"ABC123","members":[]}');
      expect(state?.shared, isNull);
      expect(state?.sharedUrl, isNull);
      expect(state?.sharedTitle, isNull);
      expect(state?.playback, isNull);
    });

    test('keeps the title of a share this app cannot play', () {
      final state = update(
        '{"roomCode":"ABC123","members":[],'
        '"sharedVideo":{"url":"https://www.bilibili.com/bangumi/play/ss1",'
        '"title":"An episode"}}',
      );
      expect(state?.shared, isNull);
      expect(state?.sharedUrl, 'https://www.bilibili.com/bangumi/play/ss1');
      expect(state?.sharedTitle, 'An episode');
    });

    test('drops malformed members and playback one field at a time', () {
      final state = update(
        '{"roomCode":"ABC123","members":[{"id":"a"},42,{"name":"x"},'
        '{"id":"b","name":"Browser"}],'
        '"playback":{"url":"$_videoUrl","currentTime":-1,'
        '"playState":"playing","playbackRate":1,"actorId":"b","seq":1,'
        '"serverTime":1}}',
      );
      expect(state?.members.length, 1);
      expect(state?.members.single.id, 'b');
      expect(state?.playback, isNull);
    });

    test('rejects playback with an out-of-range rate or a missing field', () {
      expect(
        update(
          '{"roomCode":"ABC123","playback":{"url":"$_videoUrl","currentTime":1,'
          '"playbackRate":32,"actorId":"b","seq":1,"serverTime":1}}',
        )?.playback,
        isNull,
      );
      expect(
        update(
          '{"roomCode":"ABC123","playback":{"url":"$_videoUrl","currentTime":1,'
          '"playbackRate":1,"seq":1,"serverTime":1}}',
        )?.playback,
        isNull,
      );
      // A whole year is past any real video; such a position would slam the
      // player to its end.
      expect(
        update(
          '{"roomCode":"ABC123","playback":{"url":"$_videoUrl",'
          '"currentTime":99999999999,'
          '"playbackRate":1,"actorId":"b","seq":1,"serverTime":1}}',
        )?.playback,
        isNull,
      );
    });

    test('returns null when the room code is missing', () {
      expect(update('{"members":[]}'), isNull);
    });
  });

  group('SyncRoomCodec outgoing frames', () {
    const video = SyncVideoRef(bvid: _bvid, page: 2);
    const playback = SyncOutgoingPlayback(
      position: Duration(milliseconds: 1500),
      playing: false,
      rate: 1.5,
      actorId: 'me',
      sequence: 7,
      updatedAtMilliseconds: 1000,
      explicitSeek: true,
      userInitiated: true,
    );

    test('shares a video with its starting playback', () {
      final frame = codec.decode(
        codec.encode(
          codec.shareVideo(
            memberToken: 'mt',
            video: video,
            title: 'Title',
            playback: playback,
          ),
        ),
      );
      expect(frame?.type, SyncRoomMessage.shareVideo);
      final p = frame!.payload;
      expect(p['memberToken'], 'mt');
      expect((p['video'] as Map)['videoId'], '$_bvid:p2');
      expect((p['video'] as Map)['url'], '$_videoUrl?p=2');
      final sent = p['playback'] as Map;
      expect(sent['currentTime'], 1.5);
      expect(sent['playState'], 'paused');
      expect(sent['playbackRate'], 1.5);
      expect(sent['actorId'], 'me');
      expect(sent['seq'], 7);
      expect(sent['syncIntent'], 'explicit-seek');
      expect(sent['userInitiated'], isTrue);
    });

    test('sends a rate change with its own intent and nothing else', () {
      final frame = codec.decode(
        codec.encode(
          codec.updatePlayback(
            memberToken: 'mt',
            sharedUrl: '$_videoUrl?p=1',
            playback: playback.copyWith(
              explicitSeek: false,
              explicitRateChange: true,
            ),
          ),
        ),
      );
      final sent = frame!.payload['playback'] as Map;
      expect(sent['url'], '$_videoUrl?p=1');
      expect(sent['syncIntent'], 'explicit-ratechange');
      expect(sent.containsKey('userInitiated'), isTrue);
    });

    test('sends a heartbeat without intents', () {
      final frame = codec.decode(
        codec.encode(
          codec.updatePlayback(
            memberToken: 'mt',
            sharedUrl: '$_videoUrl?p=1',
            playback: playback.copyWith(
              explicitSeek: false,
              userInitiated: false,
            ),
          ),
        ),
      );
      final sent = frame!.payload['playback'] as Map;
      expect(sent.containsKey('syncIntent'), isFalse);
      expect(sent.containsKey('userInitiated'), isFalse);
    });

    test('labels leave and state requests with the member token', () {
      expect(codec.decode(codec.encode(codec.leaveRoom('mt')))?.payload, {
        'memberToken': 'mt',
      });
      expect(
        codec.decode(codec.encode(codec.requestState('mt')))?.type,
        SyncRoomMessage.requestState,
      );
    });
  });

  group('IoSyncRoomTransport.allows', () {
    const transport = IoSyncRoomTransport();

    test('accepts any wss endpoint', () {
      expect(
        transport.allows(Uri.parse('wss://sync.example.com/room')),
        isTrue,
      );
      expect(transport.allows(Uri.parse('wss://10.0.2.2:8787')), isTrue);
    });

    test(
      'limits plaintext ws to loopback so a join token never travels in clear',
      () {
        expect(transport.allows(Uri.parse('ws://127.0.0.1:8787')), isTrue);
        expect(transport.allows(Uri.parse('ws://localhost:8787')), isTrue);
        expect(transport.allows(Uri.parse('ws://192.168.1.9:8787')), isFalse);
        expect(transport.allows(Uri.parse('ws://sync.example.com')), isFalse);
        expect(
          transport.allows(Uri.parse('https://sync.example.com')),
          isFalse,
        );
        expect(transport.allows(Uri.parse('sync.example.com')), isFalse);
      },
    );
  });
}

extension on SyncOutgoingPlayback {
  SyncOutgoingPlayback copyWith({
    bool? explicitSeek,
    bool? explicitRateChange,
    bool? userInitiated,
  }) => SyncOutgoingPlayback(
    position: position,
    playing: playing,
    rate: rate,
    actorId: actorId,
    sequence: sequence,
    updatedAtMilliseconds: updatedAtMilliseconds,
    explicitSeek: explicitSeek ?? this.explicitSeek,
    explicitRateChange: explicitRateChange ?? this.explicitRateChange,
    userInitiated: userInitiated ?? this.userInitiated,
  );
}
