import 'dart:async';

import 'package:bili_player/bili_player.dart';
import 'package:bilisail/domain/video.dart';
import 'package:bilisail/features/playback/application/playback_session.dart';
import 'package:bilisail/features/playback/application/sync_room_controller.dart';
import 'package:bilisail/features/playback/data/sync_room_codec.dart';
import 'package:bilisail/features/playback/domain/content_playback.dart';
import 'package:bilisail/features/playback/domain/sync_room_transport.dart';
import 'package:flutter/foundation.dart';

const syncTestBvid = 'BV1xx411c7mD';
const syncTestCid = '42';

const _duration = Duration(minutes: 34);

VideoDetail syncTestDetail() => VideoDetail(
  summary: VideoSummary(
    id: const VideoId(syncTestBvid),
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

/// Stands in for a [PlaybackSession]. Tests move the player by calling
/// [play], [pause], [seek] and [setRate], which record the command and, for
/// seek, publish the new position like a settled engine would.
class FakeSyncSession extends ChangeNotifier implements PlaybackSession {
  FakeSyncSession() {
    snapshots.value = PlaybackSnapshot(
      phase: PlaybackPhase.paused,
      generation: 1,
      position: Duration.zero,
      duration: _duration,
    );
  }

  final calls = <String>[];
  bool current = true;
  VideoDetail? video = syncTestDetail();
  VideoPart? _part = syncTestDetail().parts.first;

  /// What the page is playing and whether it is only casting elsewhere.
  ContentPlaybackTarget? target;
  bool casting = false;

  @override
  final snapshots = ValueNotifier<PlaybackSnapshot>(
    const PlaybackSnapshot(phase: PlaybackPhase.idle, generation: 1),
  );

  @override
  VideoDetail? get detail => video;

  @override
  VideoPart? get part => _part;
  @override
  set part(VideoPart? value) => _part = value;

  @override
  String? get contentTitle => null;
  @override
  ContentPlaybackTarget? get contentTarget => target;
  @override
  bool get isLive => target is LivePlaybackTarget;
  @override
  bool get isResolving => false;
  @override
  bool get isCastingRemotely => casting;

  /// Puts the player in a given state, as the engine would report it.
  void report({
    PlaybackPhase? phase,
    Duration? position,
    double? rate,
    bool isSeeking = false,
    bool desiredPlaying = false,
  }) {
    final before = snapshots.value;
    snapshots.value = PlaybackSnapshot(
      phase: phase ?? before.phase,
      generation: before.generation,
      position: position ?? before.position,
      duration: _duration,
      rate: rate ?? before.rate,
      isSeeking: isSeeking,
      desiredPlaying: desiredPlaying || phase == PlaybackPhase.playing,
    );
  }

  void _run(String name) {
    calls.add(name);
    notifyListeners();
  }

  @override
  Future<void> play() async {
    _run('play');
    report(phase: PlaybackPhase.playing);
  }

  @override
  Future<void> pause() async {
    _run('pause');
    report(phase: PlaybackPhase.paused);
  }

  @override
  Future<void> setRate(double rate) async {
    _run('rate:$rate');
    report(rate: rate);
  }

  @override
  Future<void> seek(Duration target) async {
    _run('seek:${target.inSeconds}');
    report(position: target, isSeeking: false);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// One fake connection. The test drives it through [receive] and [drop].
class FakeSyncConnection implements SyncRoomConnection {
  final _messages = StreamController<SyncRoomMessage>.broadcast();
  final sent = <String>[];

  /// Payload of every sent frame, in step with [sent].
  final payloads = <Map<String, Object?>>[];
  int closeCount = 0;

  @override
  Stream<SyncRoomMessage> get messages => _messages.stream;

  @override
  void send(SyncRoomMessage message) {
    sent.add(message.type);
    payloads.add(message.payload);
  }

  @override
  Future<void> close() async {
    closeCount++;
    await _messages.close();
  }

  /// Delivers a raw server frame, exactly as it would arrive off the wire.
  void receive(String frame) {
    if (_messages.isClosed) return;
    final message = const SyncRoomCodec().decode(frame);
    if (message != null) _messages.add(message);
  }

  void drop() {
    if (!_messages.isClosed) unawaited(_messages.close());
  }
}

/// Fake transport handing out connections the test created.
class FakeSyncTransport implements SyncRoomTransport {
  final connects = <Uri>[];
  FakeSyncConnection? next;
  Object? failure;

  /// Decides which addresses may be used. Null allows everything, so a test
  /// that cares sets the real rule.
  bool Function(Uri server)? allowRule;

  @override
  bool allows(Uri server) => allowRule?.call(server) ?? true;

  @override
  Future<SyncRoomConnection> connect(Uri server, Duration timeout) async {
    connects.add(server);
    final error = failure;
    if (error != null) throw error;
    return next ?? (next = FakeSyncConnection());
  }
}

/// In-memory environment.
class FakeSyncEnvironment implements SyncRoomEnvironment {
  FakeSyncEnvironment(this.transport);
  @override
  SyncRoomTransport transport;
  @override
  Uri? lastServer;
}

/// Manual clock for the binding, advanced by the test.
class FakeClock {
  Duration _elapsed = Duration.zero;
  Duration call() {
    _elapsed += const Duration(milliseconds: 1);
    return _elapsed;
  }

  void advance(Duration by) => _elapsed += by;
  Duration get now => _elapsed;
}
