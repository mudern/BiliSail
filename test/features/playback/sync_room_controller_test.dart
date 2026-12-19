import 'package:bilisail/domain/app_failure.dart';
import 'package:bilisail/features/playback/application/sync_room_controller.dart';
import 'package:bilisail/features/playback/domain/content_playback.dart';
import 'package:bilisail/features/playback/domain/sync_room.dart';
import 'package:bilisail/features/playback/domain/sync_room_transport.dart';
import 'package:bilisail/features/playback/domain/sync_video_ref.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/sync_room_fakes.dart';

const _server = 'wss://sync.example.com';
const _url = 'https://www.bilibili.com/video/$syncTestBvid';
const _token = 'tokentokentokentokentokentok';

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
  late FakeSyncSession session;
  late FakeSyncTransport transport;
  late FakeSyncConnection connection;
  late List<SyncVideoRef> opened;
  late SyncRoomController controller;
  bool pageCurrent = true;

  setUp(() {
    session = FakeSyncSession();
    transport = FakeSyncTransport();
    connection = FakeSyncConnection();
    transport.next = connection;
    opened = [];
    pageCurrent = true;
    controller = SyncRoomController(
      environment: FakeSyncEnvironment(transport),
      session: session,
      isCurrent: () => pageCurrent,
      openVideo: opened.add,
    );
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
    connection.receive(
      '{"type":"room:created","payload":{"roomCode":"ABC123",'
      '"memberId":"me","memberToken":"$_token","joinToken":"${_token}jk"}}',
    );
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
        session: session,
        isCurrent: () => pageCurrent,
        openVideo: opened.add,
        connectTimeout: const Duration(milliseconds: 30),
      );
      await controller.createRoom(_server);
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(controller.state.error, SyncRoomError.disconnected);
      expect(connection.closeCount, greaterThan(0));
    });

    test('a late reply for an abandoned attempt is dropped', () async {
      await controller.createRoom(_server);
      await controller.leave();
      connection.receive(
        '{"type":"room:created","payload":{"roomCode":"ABC123",'
        '"memberId":"me","memberToken":"$_token","joinToken":"${_token}jk"}}',
      );
      await _settle();
      expect(controller.state.phase, SyncRoomPhase.idle);
      expect(connection.closeCount, 1);
    });

    test('a reply arriving after the page went away is dropped', () async {
      await controller.createRoom(_server);
      pageCurrent = false;
      connection.receive(
        '{"type":"room:created","payload":{"roomCode":"ABC123",'
        '"memberId":"me","memberToken":"$_token","joinToken":"${_token}jk"}}',
      );
      await _settle();
      expect(controller.state.phase, SyncRoomPhase.connecting);
      await controller.leave();
    });
  });

  group('SyncRoomController following and sharing', () {
    test('opens a video another member shared', () async {
      await joined(
        sharedUrl: 'https://www.bilibili.com/video/BV1GJ411x7h7',
        playback: {
          'url': 'https://www.bilibili.com/video/BV1GJ411x7h7',
          'currentTime': 10,
          'playState': 'playing',
          'rate': 1,
          'actor': 'peer',
          'seq': 1,
        },
      );
      await _settle();
      expect(opened, hasLength(1));
      expect(opened.single.bvid, 'BV1GJ411x7h7');
    });

    test(
      'does not open the same share twice when the state is resent',
      () async {
        final other = 'https://www.bilibili.com/video/BV1GJ411x7h7';
        final playback = {
          'url': other,
          'currentTime': 10,
          'playState': 'playing',
          'rate': 1,
          'actor': 'peer',
          'seq': 1,
        };
        await joined(sharedUrl: other, playback: playback);
        await _settle();
        connection.receive(_stateFrame(sharedUrl: other, playback: playback));
        await _settle();
        expect(opened, hasLength(1));
      },
    );

    test('does not navigate once the page is gone', () async {
      // Join while the page is still current, then leave the page before the
      // shared video arrives: the navigation must never be issued.
      await controller.createRoom(_server);
      connection.receive(
        '{"type":"room:created","payload":{"roomCode":"ABC123",'
        '"memberId":"me","memberToken":"$_token","joinToken":"${_token}jk"}}',
      );
      await _settle();
      pageCurrent = false;
      connection.receive(
        _stateFrame(
          sharedUrl: 'https://www.bilibili.com/video/BV1GJ411x7h7',
          playback: {
            'url': 'https://www.bilibili.com/video/BV1GJ411x7h7',
            'currentTime': 0,
            'playState': 'paused',
            'rate': 1,
            'actor': 'peer',
            'seq': 1,
          },
        ),
      );
      await _settle();
      expect(opened, isEmpty);
      pageCurrent = true;
    });

    test(
      'does not follow a page this app cannot play but shows its title',
      () async {
        await joined(
          sharedUrl: 'https://www.bilibili.com/bangumi/play/ep1',
          title: 'An episode',
        );
        await _settle();
        expect(opened, isEmpty);
        expect(controller.state.shared, isNull);
        expect(controller.state.sharedTitle, 'An episode');
      },
    );

    test(
      'applies playback for the video already playing without navigating',
      () async {
        await joined(
          sharedUrl: _url,
          playback: {
            'url': _url,
            'currentTime': 60,
            'playState': 'paused',
            'rate': 1.5,
            'actor': 'peer',
            'seq': 1,
          },
        );
        await _settle();
        expect(opened, isEmpty);
        expect(session.calls, containsAll(['seek:60', 'rate:1.5']));
      },
    );

    test('shareCurrent sends the video with the present position', () async {
      session.report(position: const Duration(seconds: 12));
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

  group('SyncRoomController validity', () {
    test('stays valid when the page moves on to another video', () async {
      // Following a shared video is the point of the feature, so a source
      // change must not make the page discard the room.
      await joined();
      expect(controller.isValid, isTrue);
      session.video = null;
      session.part = null;
      session.notifyListeners();
      expect(controller.isValid, isTrue);
      expect(controller.state.phase, SyncRoomPhase.joined);
    });

    test('becomes invalid once the page is gone', () async {
      await joined();
      pageCurrent = false;
      expect(controller.isValid, isFalse);
      pageCurrent = true;
    });

    test('becomes invalid once disposed', () async {
      await joined();
      controller.dispose();
      expect(controller.isValid, isFalse);
    });
  });

  group('canWatchTogether', () {
    test('is offered for a video and for an episode', () {
      expect(canWatchTogether(session), isTrue);
      session.target = const PgcPlaybackTarget('12', cid: '123');
      expect(canWatchTogether(session), isTrue);
    });

    test('is withheld for a live stream, a download and a remote cast', () {
      session.target = const LivePlaybackTarget('12');
      expect(canWatchTogether(session), isFalse);
      session.target = const OfflinePlaybackTarget('local-task');
      expect(canWatchTogether(session), isFalse);
      session.target = null;
      session.casting = true;
      expect(canWatchTogether(session), isFalse);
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

    test('stops reporting player changes after leaving', () async {
      await joined(sharedUrl: _url);
      await controller.leave();
      connection.sent.clear();
      await session.play();
      await session.setRate(2);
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
