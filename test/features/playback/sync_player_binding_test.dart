import 'package:bili_player/bili_player.dart';
import 'package:bilisail/features/playback/application/sync_player_binding.dart';
import 'package:bilisail/features/playback/domain/sync_room.dart';
import 'package:bilisail/features/playback/domain/sync_video_ref.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/sync_room_fakes.dart';

const _url = 'https://www.bilibili.com/video/$syncTestBvid';

SyncPlayback _remote({
  double position = 0,
  bool playing = false,
  double rate = 1,
  String actor = 'peer',
  int sequence = 1,
  bool seek = false,
}) => SyncPlayback(
  url: Uri.parse(_url),
  positionSeconds: position,
  playing: playing,
  rate: rate,
  actorId: actor,
  sequence: sequence,
  serverTime: sequence,
  age: Duration.zero,
  explicitSeek: seek,
);

void main() {
  late FakeSyncSession session;
  late FakeClock clock;
  late List<LocalPlaybackChange> reported;
  late SyncPlayerBinding binding;

  SyncPlayerBinding create({String? self = 'me'}) =>
      binding = SyncPlayerBinding(
        session: session,
        selfId: () => self,
        onLocalChange: reported.add,
        now: clock.call,
      )..sharedVideoChanged(SyncVideoRef.parse(_url));

  setUp(() {
    session = FakeSyncSession();
    clock = FakeClock();
    reported = [];
  });

  tearDown(() => binding.dispose());

  group('SyncPlayerBinding local to room', () {
    test('reports play and pause as user changes', () async {
      create();
      await session.play();
      await session.pause();
      expect(reported.map((c) => c.playing), [true, false]);
      expect(reported.every((c) => !c.seek && !c.rateChange), isTrue);
    });

    test('reports a rate change on its own', () async {
      create();
      await session.setRate(1.5);
      expect(reported, hasLength(1));
      expect(reported.single.rate, 1.5);
      expect(reported.single.rateChange, isTrue);
      expect(reported.single.seek, isFalse);
    });

    test('reports a jump in position as a seek', () async {
      create();
      await session.seek(const Duration(seconds: 600));
      expect(reported, hasLength(1));
      expect(reported.single.seek, isTrue);
      expect(reported.single.position, const Duration(seconds: 600));
    });

    test('stays quiet while ordinary playback advances', () {
      create();
      for (var second = 1; second <= 30; second++) {
        session.report(
          phase: PlaybackPhase.playing,
          position: Duration(seconds: second),
        );
      }
      expect(reported, [
        isA<LocalPlaybackChange>().having((c) => c.playing, 'playing', true),
      ]);
    });

    test(
      'reports nothing while the shared video is not the one playing',
      () async {
        create();
        binding.sharedVideoChanged(null);
        await session.play();
        await session.setRate(2);
        expect(reported, isEmpty);
      },
    );

    test('heartbeat reads the position and is null while paused', () async {
      create();
      expect(binding.heartbeat(), isNull);
      await session.play();
      reported.clear();
      final beat = binding.heartbeat();
      expect(beat?.playing, isTrue);
      expect(beat?.position, Duration.zero);
      expect(reported, isEmpty);
    });
  });

  group('SyncPlayerBinding room to local', () {
    test('seeks to the remote position and takes its state', () async {
      create();
      binding.onRemotePlayback(
        _remote(position: 60, playing: true, rate: 1.5, seek: true),
      );
      await Future<void>.delayed(Duration.zero);
      expect(session.calls, contains('seek:60'));
      expect(session.calls, contains('rate:1.5'));
      expect(session.calls, contains('play'));
    });

    test('pauses a playing player when the room pauses', () async {
      create();
      await session.play();
      session.calls.clear();
      binding.onRemotePlayback(_remote(position: 0, sequence: 2));
      await Future<void>.delayed(Duration.zero);
      expect(session.calls, contains('pause'));
      expect(session.calls.any((c) => c.startsWith('seek')), isFalse);
    });

    test('does not report its own echo back to the room', () async {
      create();
      binding.onRemotePlayback(
        _remote(position: 300, playing: true, seek: true, sequence: 3),
      );
      await Future<void>.delayed(Duration.zero);
      expect(reported, isEmpty);
    });

    test('ignores an update this member produced', () async {
      create();
      binding.onRemotePlayback(
        _remote(position: 500, seek: true, actor: 'me', sequence: 4),
      );
      await Future<void>.delayed(Duration.zero);
      expect(session.calls, isEmpty);
    });

    test('ignores a resent identical update', () async {
      create();
      binding.onRemotePlayback(_remote(position: 60, seek: true));
      await Future<void>.delayed(Duration.zero);
      session.calls.clear();
      binding.onRemotePlayback(_remote(position: 60, seek: true));
      await Future<void>.delayed(Duration.zero);
      expect(session.calls, isEmpty);
    });

    test('leaves the player alone when it is already in step', () async {
      create();
      session.report(position: const Duration(seconds: 60));
      binding.onRemotePlayback(_remote(position: 60));
      await Future<void>.delayed(Duration.zero);
      expect(session.calls, isEmpty);
    });

    test('ignores playback for a different video', () async {
      create();
      binding.onRemotePlayback(
        _remote(position: 60, seek: true).copyWith(
          url: Uri.parse('https://www.bilibili.com/video/BV1GJ411x7h7'),
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(session.calls, isEmpty);
    });

    test('waits for the player to settle before applying', () async {
      create();
      session.report(phase: PlaybackPhase.buffering);
      binding.onRemotePlayback(_remote(position: 90, seek: true));
      await Future<void>.delayed(Duration.zero);
      expect(session.calls, isEmpty);
      session.report(phase: PlaybackPhase.paused);
      await Future<void>.delayed(Duration.zero);
      expect(session.calls, contains('seek:90'));
    });

    test('a remote seek is not mistaken for a local one afterwards', () async {
      create();
      binding.onRemotePlayback(_remote(position: 700, seek: true));
      await Future<void>.delayed(Duration.zero);
      session.report(
        phase: PlaybackPhase.playing,
        position: const Duration(seconds: 701),
      );
      expect(reported, isEmpty);
    });

    test(
      'brings a player in step once it has loaded the shared video',
      () async {
        // A page that just opened the shared video has nothing to match it
        // against yet, so the room's playback has to wait for the video.
        session
          ..video = null
          ..part = null;
        create();
        binding.onRemotePlayback(_remote(position: 120, seek: true));
        await Future<void>.delayed(Duration.zero);
        expect(session.calls, isEmpty);
        session
          ..video = syncTestDetail()
          ..part = syncTestDetail().parts.first;
        session.report(phase: PlaybackPhase.playing);
        await Future<void>.delayed(Duration.zero);
        expect(session.calls, contains('seek:120'));
        expect(reported, isEmpty);
      },
    );

    test('counts a waiting playback from when the room sent it', () async {
      session
        ..video = null
        ..part = null;
      create();
      binding.onRemotePlayback(
        _remote(position: 60, playing: true, seek: true),
      );
      clock.advance(const Duration(seconds: 10));
      session
        ..video = syncTestDetail()
        ..part = syncTestDetail().parts.first;
      session.report(phase: PlaybackPhase.playing);
      await Future<void>.delayed(Duration.zero);
      expect(session.calls, contains('seek:70'));
    });

    test(
      'leaves a late player alone when the playback is for another video',
      () async {
        session
          ..video = null
          ..part = null;
        create();
        binding.onRemotePlayback(
          _remote(position: 60, seek: true).copyWith(
            url: Uri.parse('https://www.bilibili.com/video/BV1GJ411x7h7'),
          ),
        );
        session
          ..video = syncTestDetail()
          ..part = syncTestDetail().parts.first;
        session.report(phase: PlaybackPhase.playing);
        await Future<void>.delayed(Duration.zero);
        expect(session.calls, isEmpty);
      },
    );

    test('pauses ahead of an autoplay that has not started yet', () async {
      create();
      // Ready, and about to play, but not playing yet.
      session.report(phase: PlaybackPhase.ready, desiredPlaying: true);
      binding.onRemotePlayback(_remote(position: 0, sequence: 2));
      await Future<void>.delayed(Duration.zero);
      expect(session.calls, contains('pause'));
    });

    test('holds the pause when autoplay wins the race', () async {
      create();
      binding.onRemotePlayback(_remote(position: 60, seek: true));
      await Future<void>.delayed(Duration.zero);
      session.calls.clear();
      // The engine started anyway while our pause was still on its way.
      session.report(
        phase: PlaybackPhase.playing,
        position: const Duration(seconds: 60),
      );
      await Future<void>.delayed(Duration.zero);
      expect(session.calls, contains('pause'));
      expect(reported, isEmpty);
    });

    test(
      'does not report the seek it asked for when the engine starts late',
      () async {
        create();
        binding.onRemotePlayback(_remote(position: 120, seek: true));
        await Future<void>.delayed(Duration.zero);
        // A quiet snapshot before the engine gets going must not read as the
        // seek having finished.
        session.report(position: Duration.zero);
        session.report(position: const Duration(seconds: 120));
        await Future<void>.delayed(Duration.zero);
        expect(reported, isEmpty);
      },
    );

    test('stops waiting for a seek that never lands', () async {
      create();
      binding.onRemotePlayback(_remote(position: 120, seek: true));
      await Future<void>.delayed(Duration.zero);
      clock.advance(const Duration(seconds: 6));
      session.report(position: Duration.zero);
      await session.play();
      expect(reported.map((c) => c.playing), [true]);
    });
  });
}
