import 'dart:async';

import 'package:bilisail/domain/app_failure.dart';
import 'package:bilisail/domain/video.dart';
import 'package:bilisail/features/playback/application/sync_room_controller.dart';
import 'package:bilisail/features/playback/data/io_sync_room_transport.dart';
import 'package:bilisail/features/playback/domain/content_playback.dart';
import 'package:bilisail/features/playback/domain/sync_room.dart';
import 'package:bilisail/features/playback/domain/sync_room_transport.dart';
import 'package:bilisail/features/playback/domain/sync_video_ref.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/sync_room_fakes.dart';

const _server = 'wss://sync.example.com';
const _url = 'https://www.bilibili.com/video/$syncTestBvid';
const _token = 'tokentokentokentokentokentok';
const _created =
    '{"type":"room:created","payload":{"roomCode":"ABC123",'
    '"memberId":"me","memberToken":"$_token","joinToken":"${_token}jk"}}';

/// Two more videos, as peers share ones we are not watching.
const _secondBvid = 'BV1GJ411x7h7';
const _thirdBvid = 'BV1xx411c7XX';
const _duration = Duration(minutes: 34);

/// One playback page for the tests, with the player behind it. Opening a
/// video through the workspace brings another one like it.
final class _Page {
  _Page([String bvid = syncTestBvid]) {
    final detail = VideoDetail(
      summary: VideoSummary(
        id: VideoId(bvid),
        title: 'A video',
        author: 'UP',
        coverUrl: 'https://example.com/cover.jpg',
        duration: _duration,
      ),
      description: '',
      parts: const [
        VideoPart(cid: syncTestCid, page: 1, title: 'P1', duration: _duration),
      ],
    );
    session = FakeSyncSession()
      ..video = detail
      ..part = detail.parts.first;
    page = SyncRoomPage(
      session: session,
      isLive: () => isLive,
      openVideo: opened.add,
    );
  }

  late final FakeSyncSession session;
  late final SyncRoomPage page;
  final opened = <SyncVideoRef>[];

  /// Whether the user is on the page, as the panel reports it.
  bool isLive = true;
}

final class _SlowCloseConnection extends FakeSyncConnection {
  final finishClose = Completer<void>();

  @override
  Future<void> close() async {
    await finishClose.future;
    await super.close();
  }
}

String _urlOf(String bvid) => 'https://www.bilibili.com/video/$bvid';

Map<String, Object?> _at(
  String url,
  int seconds, {
  int seq = 1,
  bool playing = true,
  double rate = 1,
}) => {
  'url': url,
  'currentTime': seconds,
  'playState': playing ? 'playing' : 'paused',
  'rate': rate,
  'actor': 'peer',
  'seq': seq,
};

String _stateFrame({
  String roomCode = 'ABC123',
  List<(String, String)> members = const [('peer', 'Browser')],
  String? sharedUrl,
  String? title,
  Map<String, Object?>? playback,
}) =>
    '{"type":"room:state","payload":{"roomCode":"$roomCode",'
    '"members":[${members.map((m) => '{"id":"${m.$1}","name":"${m.$2}"}').join(',')}],'
    '"sharedVideo":${sharedUrl == null ? 'null' : '{"url":"$sharedUrl","title":"${title ?? ''}"}'},'
    '"playback":${playback == null ? 'null' : '{"url":"${playback['url']}","currentTime":${playback['currentTime']},'
              '"playState":"${playback['playState']}","playbackRate":${playback['rate']},'
              '"actorId":"${playback['actor']}","seq":${playback['seq']},"serverTime":${playback['seq']}}'}}}';

/// Lets queued microtasks, timers and stream events run without real waiting.
Future<void> _settle() => Future<void>.delayed(Duration.zero);

void main() {
  late _Page first;
  late FakeSyncTransport transport;
  late FakeSyncConnection connection;
  late SyncRoomController controller;

  setUp(() {
    first = _Page();
    transport = FakeSyncTransport();
    connection = FakeSyncConnection();
    transport.next = connection;
    controller = SyncRoomController(environment: FakeSyncEnvironment(transport))
      ..attach(first.page);
  });

  tearDown(() => controller.dispose());

  /// Joins a room and lets the server send its first state.
  Future<void> joined({
    List<(String, String)> members = const [
      ('me', 'BiliSail'),
      ('peer', 'Browser'),
    ],
    String? sharedUrl,
    String? title,
    Map<String, Object?>? playback,
  }) async {
    await controller.createRoom(_server);
    connection.receive(_created);
    await _settle();
    connection.receive(
      _stateFrame(
        members: members,
        sharedUrl: sharedUrl,
        title: title,
        playback: playback,
      ),
    );
    await _settle();
  }

  group('SyncRoomController joining', () {
    test('creates a room and reports its invite and members', () async {
      await joined();
      final state = controller.state;
      expect(state.phase, SyncRoomPhase.joined);
      expect(state.roomCode, 'ABC123');
      expect(state.invite, 'ABC123:${_token}jk');
      expect(state.self, 'me');
      expect(state.memberCount, 2);
      expect(state.members.map((m) => m.name), ['BiliSail', 'Browser']);
    });

    test('sends create then asks for state once joined', () async {
      await joined();
      expect(connection.sent, [
        SyncRoomMessage.createRoom,
        SyncRoomMessage.requestState,
      ]);
    });

    test(
      'joins an existing room with a valid invite and offers it again',
      () async {
        await controller.joinRoom(_server, 'ABC123:${_token}jk');
        connection.receive(
          '{"type":"room:joined","payload":{"roomCode":"ABC123",'
          '"memberId":"me","memberToken":"$_token"}}',
        );
        await _settle();
        expect(connection.sent.first, SyncRoomMessage.joinRoom);
        expect(controller.state.invite, 'ABC123:${_token}jk');
      },
    );

    test('rejects a malformed invite without connecting', () async {
      await controller.joinRoom(_server, 'not-an-invite');
      expect(transport.connects, isEmpty);
      expect(controller.state.error, SyncRoomError.invalidInvite);
      expect(controller.state.phase, SyncRoomPhase.idle);
    });

    test('rejects a server address that is not ws or wss', () async {
      for (final bad in [
        '',
        'sync.example.com',
        'https://sync.example.com',
        'wss://user@sync.example.com',
        'wss://sync.example.com#x',
      ]) {
        await controller.createRoom(bad);
        expect(
          controller.state.error,
          SyncRoomError.invalidServer,
          reason: bad,
        );
      }
      expect(transport.connects, isEmpty);
    });

    test('refuses a plaintext address that is not on this device, without '
        'connecting', () async {
      transport.allowRule = const IoSyncRoomTransport().allows;
      for (final plain in ['ws://192.168.1.9:8787', 'ws://sync.example.com']) {
        await controller.createRoom(plain);
        expect(
          controller.state.error,
          SyncRoomError.insecureServer,
          reason: plain,
        );
        await controller.joinRoom(plain, 'ABC123:${_token}jk');
        expect(
          controller.state.error,
          SyncRoomError.insecureServer,
          reason: plain,
        );
      }
      expect(transport.connects, isEmpty);
      // This device's own address is the one place plaintext is fine.
      await controller.createRoom('ws://127.0.0.1:8787');
      expect(transport.connects, [Uri.parse('ws://127.0.0.1:8787')]);
    });

    test('remembers the last server', () async {
      await controller.createRoom(_server);
      expect(controller.environment.lastServer, Uri.parse(_server));
    });

    test('maps a refused Origin and an unreachable server to errors', () async {
      transport.failure = const AppFailure(
        AppFailureKind.permission,
        'originNotAllowed',
      );
      await controller.createRoom(_server);
      expect(controller.state.error, SyncRoomError.originNotAllowed);
      transport.failure = const AppFailure(
        AppFailureKind.network,
        'disconnected',
      );
      await controller.createRoom(_server);
      expect(controller.state.error, SyncRoomError.disconnected);
      expect(controller.state.phase, SyncRoomPhase.idle);
    });

    test('gives up when nothing comes back before the timeout', () async {
      controller.dispose();
      await _settle();
      controller = SyncRoomController(
        environment: FakeSyncEnvironment(transport),
        connectTimeout: const Duration(milliseconds: 30),
      )..attach(first.page);
      await controller.createRoom(_server);
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(controller.state.error, SyncRoomError.disconnected);
      expect(connection.closeCount, greaterThan(0));
    });

    test('a late reply for an abandoned attempt is dropped', () async {
      await controller.createRoom(_server);
      await controller.leave();
      connection.receive(_created);
      await _settle();
      expect(controller.state.phase, SyncRoomPhase.idle);
      expect(connection.closeCount, 1);
    });

    test('a reply for a room whose last page is gone is dropped', () async {
      controller.dispose();
      controller = SyncRoomController(
        environment: FakeSyncEnvironment(transport),
        emptyGrace: const Duration(milliseconds: 20),
      )..attach(first.page);
      await controller.createRoom(_server);
      controller.detach(first.page);
      await Future<void>.delayed(const Duration(milliseconds: 80));
      connection.receive(_created);
      await _settle();
      expect(controller.state.phase, SyncRoomPhase.idle);
      expect(connection.closeCount, 1);
    });
  });

  group('SyncRoomController page handover', () {
    test('keeps the room when the page it was opened on is replaced', () async {
      // Following a shared video replaces the page: the old one is gone
      // before the new one has its first frame and can attach.
      await joined();
      final second = _Page(_secondBvid);
      controller.detach(first.page);
      controller.attach(second.page);
      await _settle();
      expect(controller.state.phase, SyncRoomPhase.joined);
      expect(connection.sent, isNot(contains(SyncRoomMessage.leaveRoom)));
      expect(connection.closeCount, 0);
      expect(controller.currentVideo?.bvid, _secondBvid);
    });

    test('leaves the room once the last page is gone for good', () async {
      controller.dispose();
      controller = SyncRoomController(
        environment: FakeSyncEnvironment(transport),
        emptyGrace: const Duration(milliseconds: 20),
      )..attach(first.page);
      await joined();
      controller.detach(first.page);
      await Future<void>.delayed(const Duration(milliseconds: 80));
      await _settle();
      expect(connection.sent.last, SyncRoomMessage.leaveRoom);
      expect(connection.closeCount, 1);
      expect(controller.state.phase, SyncRoomPhase.idle);
      expect(controller.state.error, isNull);
    });

    test('keeps the room while another page is still attached', () async {
      await joined();
      final second = _Page(_secondBvid);
      controller.attach(second.page);
      controller.detach(second.page);
      await _settle();
      expect(controller.state.phase, SyncRoomPhase.joined);
      expect(connection.closeCount, 0);
      expect(controller.currentVideo?.bvid, syncTestBvid);
    });

    test(
      'brings the player of a newly live page in line with the room',
      () async {
        final url = _urlOf(syncTestBvid);
        await joined(
          sharedUrl: url,
          playback: _at(url, 60, playing: false, rate: 1.5),
        );
        // The same video on another page, still at its start.
        final second = _Page();
        controller.attach(second.page);
        await _settle();
        expect(second.session.calls, containsAll(['seek:60', 'rate:1.5']));
        expect(second.opened, isEmpty);
      },
    );

    test(
      'does not reopen a share already seen when browsing another tab',
      () async {
        await joined(sharedUrl: _url, playback: _at(_url, 30));
        final another = _Page(_secondBvid);
        controller.attach(another.page);
        await _settle();
        expect(another.opened, isEmpty);
        controller.openShared();
        expect(another.opened.single.bvid, syncTestBvid);
      },
    );

    test('follows a share through the page the user is on', () async {
      final secondUrl = _urlOf(_secondBvid);
      await joined(sharedUrl: secondUrl, playback: _at(secondUrl, 10));
      await _settle();
      expect(first.opened.map((v) => v.bvid), [_secondBvid]);

      // The page that share opened attaches, already on the shared video.
      final second = _Page(_secondBvid);
      controller.attach(second.page);
      await _settle();
      expect(second.opened, isEmpty);

      final thirdUrl = _urlOf(_thirdBvid);
      connection.receive(
        _stateFrame(sharedUrl: thirdUrl, playback: _at(thirdUrl, 5, seq: 2)),
      );
      await _settle();
      expect(first.opened, hasLength(1));
      expect(second.opened.map((v) => v.bvid), [_thirdBvid]);
    });

    test('drives only the player of the live page', () async {
      final url = _urlOf(syncTestBvid);
      await joined(sharedUrl: url, playback: _at(url, 30));
      // Another page on the same video stacks on top, as opening a link does.
      final second = _Page();
      controller.attach(second.page);
      await _settle();
      first.session.calls.clear();
      second.session.calls.clear();
      connection.receive(
        _stateFrame(sharedUrl: url, playback: _at(url, 300, seq: 2)),
      );
      await _settle();
      expect(second.session.calls, contains('seek:300'));
      expect(first.session.calls, isEmpty);

      // What happens to the page underneath is not the user's doing any more.
      // The page on top settles on the new position first.
      second.session.report(position: const Duration(seconds: 301));
      connection.sent.clear();
      await first.session.play();
      await second.session.pause();
      expect(connection.sent, [SyncRoomMessage.updatePlayback]);
    });

    test(
      'returns to the page underneath once the one on top is gone',
      () async {
        final url = _urlOf(syncTestBvid);
        await joined(sharedUrl: url, playback: _at(url, 30));
        final second = _Page();
        controller.attach(second.page);
        controller.detach(second.page);
        await _settle();
        first.session.calls.clear();
        connection.receive(
          _stateFrame(sharedUrl: url, playback: _at(url, 120, seq: 2)),
        );
        await _settle();
        expect(first.session.calls, contains('seek:120'));
      },
    );

    test('stops driving a player once its page is hidden', () async {
      final url = _urlOf(syncTestBvid);
      await joined(sharedUrl: url, playback: _at(url, 30));
      first.isLive = false;
      connection.receive(
        _stateFrame(sharedUrl: url, playback: _at(url, 60, seq: 2)),
      );
      await _settle();
      first.session.calls.clear();
      connection.sent.clear();
      await first.session.play();
      await first.session.seek(const Duration(seconds: 200));
      expect(connection.sent, isEmpty);
      expect(controller.currentVideo, isNull);
      expect(controller.followsShared, isFalse);
    });

    test(
      'waits for a live page instead of navigating while there is none',
      () async {
        // The share arrives while the tab is hidden, so there is no page to
        // open the video from until the user comes back.
        await controller.createRoom(_server);
        connection.receive(_created);
        await _settle();
        final sharedUrl = _urlOf(_secondBvid);
        first.isLive = false;
        connection.receive(
          _stateFrame(sharedUrl: sharedUrl, playback: _at(sharedUrl, 10)),
        );
        await _settle();
        expect(first.opened, isEmpty);

        first.isLive = true;
        controller.attach(first.page);
        await _settle();
        expect(first.opened.map((v) => v.bvid), [_secondBvid]);
      },
    );

    test(
      'opens the shared video on request from the page the user is on',
      () async {
        final sharedUrl = _urlOf(_secondBvid);
        await joined(sharedUrl: sharedUrl, playback: _at(sharedUrl, 10));
        await _settle();
        // A later page is on another video; the dialog offers the way back.
        final second = _Page(_thirdBvid);
        controller.attach(second.page);
        controller.openShared();
        expect(first.opened, hasLength(1));
        expect(second.opened.map((v) => v.bvid), [_secondBvid]);
      },
    );

    test(
      'opens the shared video through the fallback when no page is attached',
      () async {
        final fallback = <SyncVideoRef>[];
        controller.dispose();
        controller = SyncRoomController(
          environment: FakeSyncEnvironment(transport),
        );
        await controller.createRoom(_server);
        connection.receive(_created);
        await _settle();
        final sharedUrl = _urlOf(_secondBvid);
        connection.receive(
          _stateFrame(sharedUrl: sharedUrl, playback: _at(sharedUrl, 10)),
        );
        await _settle();
        expect(controller.state.shared?.bvid, _secondBvid);
        controller.openShared(fallback: fallback.add);
        expect(fallback.single.bvid, _secondBvid);
        expect(controller.state.shared?.bvid, _secondBvid);
      },
    );

    test(
      'shares the video of the live page, not the page the room opened on',
      () async {
        await joined();
        final second = _Page(_secondBvid);
        controller.attach(second.page);
        connection.sent.clear();
        controller.shareCurrent();
        expect(connection.sent, [SyncRoomMessage.shareVideo]);
        expect(
          connection.payloads.last['video'].toString(),
          contains(_secondBvid),
        );
      },
    );

    test('ignores a page attaching after the controller is gone', () async {
      await joined();
      controller.dispose();
      controller.attach(_Page(_secondBvid).page);
      controller.detach(first.page);
      await _settle();
      expect(connection.sent.last, SyncRoomMessage.leaveRoom);
      expect(connection.closeCount, 1);
    });
  });

  group('SyncRoomController following and sharing', () {
    test('opens a video another member shared', () async {
      await joined(
        sharedUrl: _urlOf(_secondBvid),
        playback: _at(_urlOf(_secondBvid), 10),
      );
      await _settle();
      expect(first.opened, hasLength(1));
      expect(first.opened.single.bvid, _secondBvid);
    });

    test(
      'does not open the same share twice when the state is resent',
      () async {
        final other = _urlOf(_secondBvid);
        final playback = _at(other, 10);
        await joined(sharedUrl: other, playback: playback);
        await _settle();
        connection.receive(_stateFrame(sharedUrl: other, playback: playback));
        await _settle();
        expect(first.opened, hasLength(1));
      },
    );

    test(
      'does not follow a page this app cannot play but shows its title',
      () async {
        await joined(
          sharedUrl: 'https://www.bilibili.com/bangumi/play/ss1',
          title: 'An episode',
        );
        await _settle();
        expect(first.opened, isEmpty);
        expect(controller.state.shared, isNull);
        expect(controller.state.sharedTitle, 'An episode');
      },
    );

    test(
      'applies playback for the video already playing without navigating',
      () async {
        await joined(
          sharedUrl: _url,
          playback: _at(_url, 60, playing: false, rate: 1.5),
        );
        await _settle();
        expect(first.opened, isEmpty);
        expect(first.session.calls, containsAll(['seek:60', 'rate:1.5']));
      },
    );

    test('sends local controls with the room URL and user intent', () async {
      const shared = '$_url?p=1';
      await joined(sharedUrl: shared);
      await first.session.play();
      await first.session.pause();

      final payload = connection.payloads.last['playback'] as Map;
      expect(payload['url'], shared);
      expect(payload['playState'], 'paused');
      expect(payload['userInitiated'], isTrue);
    });

    test('shares an exact episode without requiring UGC metadata', () async {
      await joined();
      first.session
        ..target = const PgcPlaybackTarget('123', cid: '9')
        ..video = null
        ..part = null;
      controller.shareCurrent();
      final video = connection.payloads.last['video'] as Map;
      expect(video['url'], 'https://www.bilibili.com/bangumi/play/ep123');
      expect(video['videoId'], 'ep123');
    });

    test('follows a peer to an exact episode', () async {
      const url = 'https://www.bilibili.com/bangumi/play/ep123';
      await joined(sharedUrl: url, playback: _at(url, 12, playing: false));
      expect(first.opened.single.location, '/pgc/episode/123');
    });

    test(
      'stops reporting from an inactive page before the next room frame',
      () async {
        await joined(sharedUrl: _url);
        first.isLive = false;
        connection.sent.clear();
        await first.session.play();
        expect(connection.sent, isEmpty);
        controller.refreshPlaybackPage();
        expect(controller.currentVideo, isNull);
      },
    );

    test('shareCurrent sends the video with the present position', () async {
      first.session.report(position: const Duration(seconds: 12));
      await joined();
      connection.sent.clear();
      controller.shareCurrent();
      expect(connection.sent, [SyncRoomMessage.shareVideo]);
      expect(controller.state.phase, SyncRoomPhase.joined);
    });

    test('shareCurrent does nothing when not joined', () async {
      controller.shareCurrent();
      expect(connection.sent, isEmpty);
    });

    test('ends the room when the server reports it gone', () async {
      await joined();
      connection.receive(
        '{"type":"error","payload":{"code":"room_not_found","message":"gone"}}',
      );
      await _settle();
      expect(controller.state.phase, SyncRoomPhase.idle);
      expect(controller.state.error, SyncRoomError.roomNotFound);
    });

    test('ends the room when the socket drops', () async {
      await joined();
      connection.drop();
      await _settle();
      expect(controller.state.phase, SyncRoomPhase.idle);
      expect(controller.state.error, SyncRoomError.disconnected);
    });
  });

  group('canWatchTogether', () {
    test('is offered for a video and for an episode', () {
      expect(canWatchTogether(first.session), isTrue);
      first.session.target = const PgcPlaybackTarget('12', cid: '123');
      expect(canWatchTogether(first.session), isTrue);
    });

    test('is withheld for a live stream, a download and a remote cast', () {
      first.session.target = const LivePlaybackTarget('12');
      expect(canWatchTogether(first.session), isFalse);
      first.session.target = const OfflinePlaybackTarget('local-task');
      expect(canWatchTogether(first.session), isFalse);
      first.session.target = null;
      first.session.casting = true;
      expect(canWatchTogether(first.session), isFalse);
    });
  });

  group('SyncRoomController leaving', () {
    test('tells the server and closes the connection once', () async {
      await joined();
      await controller.leave();
      expect(connection.sent.last, SyncRoomMessage.leaveRoom);
      expect(connection.closeCount, 1);
      expect(controller.state.phase, SyncRoomPhase.idle);
      expect(controller.state.error, isNull);
    });

    test('a late close cannot clear a newer room', () async {
      final old = _SlowCloseConnection();
      connection = old;
      transport.next = old;
      await joined();

      final closing = controller.leave();
      final replacement = FakeSyncConnection();
      transport.next = replacement;
      await controller.createRoom(_server);
      replacement.receive(_created.replaceAll('ABC123', 'ABC456'));
      await _settle();
      expect(controller.state.roomCode, 'ABC456');

      old.finishClose.complete();
      await closing;
      expect(controller.state.roomCode, 'ABC456');
    });

    test('stops reporting player changes after leaving', () async {
      await joined(sharedUrl: _url);
      await controller.leave();
      connection.sent.clear();
      await first.session.play();
      await first.session.setRate(2);
      expect(connection.sent, isEmpty);
    });

    test('dispose leaves the room', () async {
      await joined();
      controller.dispose();
      await _settle();
      expect(connection.sent.last, SyncRoomMessage.leaveRoom);
      expect(connection.closeCount, 1);
    });
  });
}
