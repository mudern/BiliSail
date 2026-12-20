import 'package:bilisail/features/playback/domain/sync_room.dart';
import 'package:bilisail/features/playback/domain/sync_video_ref.dart';
import 'package:flutter_test/flutter_test.dart';

const _bvid = 'BV1xx411c7mD';

void main() {
  group('SyncVideoRef.parse', () {
    test('accepts plain, multi-part and cid-addressed video pages', () {
      final plain = SyncVideoRef.parse('https://www.bilibili.com/video/$_bvid');
      expect(plain, const SyncVideoRef(bvid: _bvid));
      expect(plain!.url.toString(), 'https://www.bilibili.com/video/$_bvid');
      expect(plain.id, _bvid);

      final part = SyncVideoRef.parse(
        'https://www.bilibili.com/video/$_bvid/?p=2&t=20',
      );
      expect(part, const SyncVideoRef(bvid: _bvid, page: 2));
      expect(part!.url.toString(), 'https://www.bilibili.com/video/$_bvid?p=2');
      expect(part.id, '$_bvid:p2');

      final byCid = SyncVideoRef.parse(
        'https://www.bilibili.com/video/$_bvid?cid=42',
      );
      expect(byCid, const SyncVideoRef(bvid: _bvid, cid: '42'));
      expect(byCid!.id, '$_bvid:42');
    });

    test('accepts list and festival pages that carry a bvid', () {
      expect(
        SyncVideoRef.parse(
          'https://www.bilibili.com/list/watchlater?bvid=$_bvid&cid=42',
        ),
        const SyncVideoRef(bvid: _bvid, cid: '42'),
      );
      expect(
        SyncVideoRef.parse(
          'https://www.bilibili.com/medialist/play/ml123?bvid=$_bvid',
        ),
        const SyncVideoRef(bvid: _bvid),
      );
    });

    test('maps an exact episode link to the episode route', () {
      const episode = SyncVideoRef.episode('123');
      expect(
        SyncVideoRef.parse('https://www.bilibili.com/bangumi/play/ep123/?t=5'),
        episode,
      );
      expect(episode.location, '/pgc/episode/123');
      expect(episode.id, 'ep123');
      expect(episode.matches(const SyncVideoRef.episode('124')), isFalse);
      expect(episode.matches(const SyncVideoRef(bvid: _bvid)), isFalse);
    });

    test('rejects foreign hosts, lookalikes and non-video pages', () {
      expect(
        SyncVideoRef.parse('https://www.bilibili.com.example.com/video/$_bvid'),
        isNull,
      );
      expect(SyncVideoRef.parse('https://m.bilibili.com/video/$_bvid'), isNull);
      expect(
        SyncVideoRef.parse('https://user@www.bilibili.com/video/$_bvid'),
        isNull,
      );
      expect(
        SyncVideoRef.parse('https://www.bilibili.com/bangumi/play/ss1'),
        isNull,
      );
      expect(SyncVideoRef.parse('https://live.bilibili.com/123'), isNull);
      expect(
        SyncVideoRef.parse('https://www.bilibili.com/list/watchlater'),
        isNull,
      );
    });

    test('rejects malformed ids and query values', () {
      expect(
        SyncVideoRef.parse('https://www.bilibili.com/video/BV123'),
        isNull,
      );
      expect(
        SyncVideoRef.parse('https://www.bilibili.com/video/$_bvid?p=0'),
        isNull,
      );
      expect(
        SyncVideoRef.parse('https://www.bilibili.com/video/$_bvid?p=x'),
        isNull,
      );
      expect(
        SyncVideoRef.parse('https://www.bilibili.com/video/$_bvid?cid=-1'),
        isNull,
      );
    });

    test('rejects non-string and oversized input without throwing', () {
      expect(SyncVideoRef.parse(null), isNull);
      expect(SyncVideoRef.parse(42), isNull);
      expect(SyncVideoRef.parse(''), isNull);
      expect(SyncVideoRef.parse('https://['), isNull);
      expect(SyncVideoRef.parse('a' * 2049), isNull);
    });

    test('matches only the same video and part', () {
      const current = SyncVideoRef(bvid: _bvid, page: 2, cid: '42');
      expect(
        SyncVideoRef.parse('https://www.bilibili.com/video/$_bvid?p=2')!
            .matches(current),
        isTrue,
      );
      expect(
        SyncVideoRef.parse(
          'https://www.bilibili.com/list/watchlater?bvid=$_bvid&cid=42',
        )!.matches(current),
        isTrue,
      );
      expect(
        SyncVideoRef.parse('https://www.bilibili.com/video/$_bvid')!
            .matches(current),
        isFalse,
      );
      expect(
        SyncVideoRef.parse('https://www.bilibili.com/video/$_bvid?p=3')!
            .matches(current),
        isFalse,
      );
    });

    test('matches a plain share URL against the first part played locally', () {
      // The local player knows the cid; a share from the browser extension
      // names only the video. Both are the first part, so they are the same.
      const local = SyncVideoRef(bvid: _bvid, page: 1, cid: '42');
      expect(
        SyncVideoRef.parse('https://www.bilibili.com/video/$_bvid')!
            .matches(local),
        isTrue,
      );
      expect(local.matches(const SyncVideoRef(bvid: _bvid)), isTrue);
      expect(
        SyncVideoRef.parse('https://www.bilibili.com/video/$_bvid?p=2')!
            .matches(local),
        isFalse,
      );
      expect(
        SyncVideoRef.parse('https://www.bilibili.com/video/$_bvid?cid=43')!
            .matches(local),
        isFalse,
      );
    });
  });

  group('SyncPlayback', () {
    // `Uri.https` is not a const expression, so this cannot be `const`.
    final base = SyncPlayback(
      url: Uri.https('www.bilibili.com', '/video/$_bvid'),
      positionSeconds: 20,
      playing: true,
      rate: 1.5,
      actorId: 'member',
      sequence: 1,
      serverTime: 42,
      age: Duration(milliseconds: 200),
      explicitSeek: false,
    );

    test('projects a playing position by elapsed time and rate', () {
      expect(
        base.positionAt(Duration.zero),
        const Duration(milliseconds: 20300),
      );
      expect(
        base.positionAt(const Duration(milliseconds: 200)),
        const Duration(milliseconds: 20600),
      );
    });

    test('holds a paused position in place', () {
      final paused = base.copyWith(playing: false);
      expect(
        paused.positionAt(const Duration(seconds: 30)),
        const Duration(seconds: 20),
      );
    });

    test('isSameUpdate ignores position drift within one update', () {
      final resent = base.copyWith(positionSeconds: 20.4);
      expect(resent.isSameUpdate(base), isTrue);
      expect(base.copyWith(sequence: 2).isSameUpdate(base), isFalse);
      expect(base.copyWith(actorId: 'other').isSameUpdate(base), isFalse);
    });
  });

  group('SyncRoomState', () {
    final server = Uri.parse('wss://sync.example.com');

    test('connectingTo keeps nothing from a previous room', () {
      final joined = const SyncRoomState.idle()
          .connectingTo(server)
          .joinedAs(roomCode: 'ABC123', invite: 'ABC123:token', self: 'me')
          .withRoomUpdate(
            members: const [SyncMember(id: 'me', name: 'BiliSail')],
            shared: const SyncVideoRef(bvid: _bvid),
            sharedTitle: 'title',
            playback: null,
          );
      final again = joined.endedWith(null).connectingTo(server);
      expect(again.phase, SyncRoomPhase.connecting);
      expect(again.roomCode, isNull);
      expect(again.invite, isNull);
      expect(again.members, isEmpty);
      expect(again.shared, isNull);
      expect(again.error, isNull);
      expect(again.server, server);
    });

    test('withRoomUpdate can clear a shared video and an error', () {
      final joined = const SyncRoomState.idle()
          .connectingTo(server)
          .joinedAs(roomCode: 'ABC123', invite: 'ABC123:token', self: 'me')
          .withRoomUpdate(
            members: const [SyncMember(id: 'me', name: 'BiliSail')],
            shared: const SyncVideoRef(bvid: _bvid),
            sharedTitle: 'title',
            playback: null,
          )
          .withError(SyncRoomError.disconnected);
      final cleared = joined.withRoomUpdate(
        members: const [SyncMember(id: 'me', name: 'BiliSail')],
        shared: null,
        sharedTitle: null,
        playback: null,
      );
      expect(cleared.shared, isNull);
      expect(cleared.sharedTitle, isNull);
      expect(cleared.error, isNull);
      expect(cleared.roomCode, 'ABC123');
      expect(cleared.isJoined, isTrue);
      expect(cleared.memberCount, 1);
    });

    test('endedWith drops the room but remembers the server', () {
      final ended = const SyncRoomState.idle()
          .connectingTo(server)
          .joinedAs(roomCode: 'ABC123', invite: 'ABC123:token', self: 'me')
          .endedWith(SyncRoomError.roomNotFound);
      expect(ended.phase, SyncRoomPhase.idle);
      expect(ended.roomCode, isNull);
      expect(ended.server, server);
      expect(ended.error, SyncRoomError.roomNotFound);
    });
  });
}
