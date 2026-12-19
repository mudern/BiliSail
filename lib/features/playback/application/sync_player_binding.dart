import 'dart:async';

import 'package:bili_player/bili_player.dart';

import '../domain/sync_room.dart';
import '../domain/sync_video_ref.dart';
import 'playback_session.dart';

/// What the local player should be doing, as told to the room.
final class LocalPlaybackChange {
  const LocalPlaybackChange({
    required this.video,
    required this.position,
    required this.playing,
    required this.rate,
    required this.seek,
    required this.rateChange,
  });

  final SyncVideoRef video;
  final Duration position;
  final bool playing;
  final double rate;

  /// The user just jumped to another position.
  final bool seek;

  /// The user just picked another speed.
  final bool rateChange;
}

/// Keeps one playback session and one room in step, both ways.
///
/// It knows nothing about sockets. The controller feeds it remote snapshots
/// through [onRemotePlayback] and receives local changes on [onLocalChange].
/// Every rule below exists to stop the two sides from talking over each other:
///
/// * Nothing is reported while a remote command is being applied, so our own
///   echo never becomes a second command.
/// * A remote update this member produced is ignored.
/// * Updates the server resends without a change are ignored.
/// * Local changes only travel while the shared video is the one playing.
final class SyncPlayerBinding {
  SyncPlayerBinding({
    required this.session,
    required this.selfId,
    required this.onLocalChange,
    this.tolerance = const Duration(milliseconds: 1500),
    this.seekTolerance = const Duration(milliseconds: 250),
    Duration Function()? now,
  }) : _now = now ?? _stopwatchClock() {
    session.snapshots.addListener(_onSnapshot);
  }

  final PlaybackSession session;

  /// Our member id, read each time because it changes with every join.
  final String? Function() selfId;
  final void Function(LocalPlaybackChange change) onLocalChange;
  final Duration tolerance;
  final Duration seekTolerance;
  final Duration Function() _now;

  static Duration Function() _stopwatchClock() {
    final clock = Stopwatch()..start();
    return () => clock.elapsed;
  }

  bool _disposed = false;
  bool _applyingRemote = false;

  /// Remote playback we have not applied yet because the player was busy.
  SyncPlayback? _pending;

  /// The last playback another member sent for the shared video, and the
  /// moment it arrived. Kept because a freshly attached page is usually still
  /// loading that video and can only fall in line once it is ready.
  (SyncPlayback, Duration)? _offered;

  /// The local video the player was last in step with the room on. Cleared
  /// whenever it is not on the shared video, so its return is noticed.
  SyncVideoRef? _alignedVideo;

  /// The remote update we last applied, by sender and sequence.
  (String, int, int)? _lastApplied;
  Duration _lastAppliedAt = Duration.zero;

  /// Which shared video the binding is currently tracking.
  SyncVideoRef? _shared;

  bool _seekUnderway = false;
  double _lastRate = 1;
  bool _lastPlaying = false;
  Duration _lastSettledPosition = Duration.zero;

  /// The video the session is playing, when a room could sync it.
  SyncVideoRef? get currentVideo {
    if (session.isLive || session.isResolving) return null;
    final detail = session.detail;
    final part = session.part;
    if (detail == null || part == null) return null;
    final bvid = detail.summary.id.value;
    if (bvid.isEmpty) return null;
    return SyncVideoRef(bvid: bvid, page: part.page, cid: part.cid);
  }

  /// True while the local player is showing the room's shared video.
  bool get followsShared {
    final shared = _shared;
    if (shared == null) return false;
    return currentVideo?.matches(shared) == true;
  }

  /// Tells the binding which video the room shares now. Null unbinds it.
  void sharedVideoChanged(SyncVideoRef? shared) {
    if (_disposed) return;
    if (shared == _shared) return;
    _shared = shared;
    _pending = null;
    _offered = null;
    _lastApplied = null;
    _seekUnderway = false;
    if (followsShared) _remember();
    // Already on the shared video: the room's state is offered right after
    // this, so the next snapshot needs no catch-up.
    _alignedVideo = followsShared ? currentVideo : null;
  }

  /// Offers a remote playback. Applied now if possible, else when ready.
  void onRemotePlayback(SyncPlayback? playback) {
    if (_disposed || playback == null) return;
    final self = selfId();
    if (self != null && playback.actorId == self) return;
    final video = SyncVideoRef.parse(playback.url.toString());
    if (video == null) return;
    _offered = (playback, _now());
    _accept(playback, video);
  }

  /// Takes [playback] as where the room is, unless it is a repeat or is about
  /// another video than the one playing.
  void _accept(SyncPlayback playback, SyncVideoRef video) {
    if (!followsShared || !video.matches(currentVideo!)) return;
    final key = (playback.actorId, playback.sequence, playback.serverTime);
    if (_lastApplied == key) return;
    _pending = playback;
    _lastApplied = key;
    // Counted from when the room sent it, not from when we got around to it.
    _lastAppliedAt = _offered?.$2 ?? _now();
    _applyPending();
  }

  /// The session reports a settled position after a seek we issued.
  void seekSettled() {
    _seekUnderway = false;
  }

  void _applyPending() {
    final remote = _pending;
    if (remote == null || _applyingRemote || !followsShared) return;
    final snapshot = session.snapshots.value;
    switch (snapshot.phase) {
      case PlaybackPhase.ready:
      case PlaybackPhase.playing:
      case PlaybackPhase.paused:
      case PlaybackPhase.ended:
        break;
      case PlaybackPhase.idle:
      case PlaybackPhase.opening:
      case PlaybackPhase.buffering:
      case PlaybackPhase.failed:
      case PlaybackPhase.disposed:
        // Not settled enough to trust; keep the command for later.
        return;
    }
    _pending = null;
    final elapsed = _now() - _lastAppliedAt;
    final projected = remote.positionAt(elapsed);
    final duration = snapshot.duration;
    final target = duration > Duration.zero && projected > duration
        ? duration
        : projected;
    final allowed = remote.explicitSeek || !remote.playing
        ? seekTolerance
        : tolerance;
    final drift = (target - snapshot.position).abs();
    _applyingRemote = true;
    try {
      if (drift > allowed) {
        _seekUnderway = true;
        unawaited(session.seek(target));
      }
      if (snapshot.rate != remote.rate) {
        unawaited(session.setRate(remote.rate));
      }
      final ended = snapshot.phase == PlaybackPhase.ended;
      if (remote.playing && snapshot.phase != PlaybackPhase.playing && !ended) {
        unawaited(session.play());
      } else if (!remote.playing && snapshot.phase == PlaybackPhase.playing) {
        unawaited(session.pause());
      }
      // The commands above land asynchronously. Remember the state we asked
      // for so the resulting snapshots read as our own doing, not the user's.
      _lastRate = remote.rate;
      _lastPlaying = remote.playing;
      _lastSettledPosition = target;
    } finally {
      _applyingRemote = false;
    }
  }

  void _remember() {
    final snapshot = session.snapshots.value;
    _lastRate = snapshot.rate;
    _lastPlaying = snapshot.phase == PlaybackPhase.playing;
    _lastSettledPosition = snapshot.position;
  }

  void _onSnapshot() {
    if (_disposed) return;
    final snapshot = session.snapshots.value;
    if (_applyingRemote) return;
    final local = currentVideo;
    if (!followsShared || local == null) {
      _alignedVideo = null;
      _remember();
      return;
    }
    if (_alignedVideo != local) {
      _alignedVideo = local;
      _remember();
      // Just came onto the shared video, most often by finishing loading it:
      // catch up before our own start from zero reads as a seek.
      final offered = _offered;
      if (_pending == null && offered != null) {
        final shared = SyncVideoRef.parse(offered.$1.url.toString());
        if (shared != null) _accept(offered.$1, shared);
      }
    }
    if (_pending != null) {
      _applyPending();
      if (_pending != null) return;
    }
    final phase = snapshot.phase;
    final settled =
        phase == PlaybackPhase.playing || phase == PlaybackPhase.paused;
    if (!settled) return;

    // A seek we issued on the room's behalf: wait for the position to settle,
    // then stop treating further movement as ours.
    if (_seekUnderway) {
      if (snapshot.isSeeking) return;
      _seekUnderway = false;
      _remember();
      return;
    }
    if (snapshot.isSeeking) return;

    final playing = phase == PlaybackPhase.playing;
    final rateChanged = snapshot.rate != _lastRate;
    final playChanged = playing != _lastPlaying;
    // A step larger than two seconds cannot come from ordinary playback, which
    // advances smoothly between snapshots. It is the user scrubbing, an
    // automatic skip, or a buffer catch-up; in every case the room should
    // follow to the same place, so all of them are reported as a seek.
    final step = (snapshot.position - _lastSettledPosition).abs();
    final userSeek = step > const Duration(seconds: 2);
    if (!rateChanged && !playChanged && !userSeek) {
      _lastSettledPosition = snapshot.position;
      return;
    }
    final video = currentVideo;
    if (video == null) return;
    _lastRate = snapshot.rate;
    _lastPlaying = playing;
    _lastSettledPosition = snapshot.position;
    onLocalChange(
      LocalPlaybackChange(
        video: video,
        position: snapshot.position,
        playing: playing,
        rate: snapshot.rate,
        seek: userSeek,
        rateChange: rateChanged,
      ),
    );
  }

  /// Position and state to send as a periodic heartbeat. Null when paused or
  /// not on the shared video, so a paused room stays quiet.
  LocalPlaybackChange? heartbeat() {
    if (_disposed || _applyingRemote || !followsShared) return null;
    final snapshot = session.snapshots.value;
    if (snapshot.phase != PlaybackPhase.playing || snapshot.isSeeking) {
      return null;
    }
    final video = currentVideo;
    if (video == null) return null;
    _lastSettledPosition = snapshot.position;
    return LocalPlaybackChange(
      video: video,
      position: snapshot.position,
      playing: true,
      rate: snapshot.rate,
      seek: false,
      rateChange: false,
    );
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    session.snapshots.removeListener(_onSnapshot);
  }
}
