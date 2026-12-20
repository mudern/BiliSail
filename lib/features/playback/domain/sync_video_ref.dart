/// A Bilibili video or bangumi episode as the watch-together room identifies it.
///
/// The room protocol keys playback on a page URL. Parts are addressed either by
/// [cid] (exact media) or by [page] number, never both.
final class SyncVideoRef {
  const SyncVideoRef({required String this.bvid, this.page = 1, this.cid})
    : episodeId = null;

  const SyncVideoRef.episode(String this.episodeId)
    : bvid = null,
      page = 1,
      cid = null;

  /// `BV` id without any prefix or query.
  final String? bvid;
  final String? episodeId;

  /// 1-based part number. Only meaningful when [cid] is null.
  final int page;

  /// Exact media id. When present it wins over [page] for identity.
  final String? cid;

  static final RegExp _bvidPattern = RegExp(r'^BV[0-9A-Za-z]{10}$');
  static final episodeIdPattern = RegExp(r'^[1-9][0-9]{0,18}$');
  static final _episodePath = RegExp(r'^/bangumi/play/ep([1-9][0-9]{0,18})$');
  static final RegExp _listPath = RegExp(
    r'^/(?:list|medialist/play)/(?:watchlater|ml[0-9]+|[0-9]+)$',
  );

  Map<String, String>? get _partQuery => switch ((cid, page)) {
    (final cid?, _) => {'cid': cid},
    (_, > 1) => {'p': '$page'},
    _ => null,
  };

  Uri get url => Uri.https(
    'www.bilibili.com',
    episodeId == null ? '/video/$bvid' : '/bangumi/play/ep$episodeId',
    _partQuery,
  );

  String get location => Uri(
    path: episodeId == null ? '/video/$bvid' : '/pgc/episode/$episodeId',
    queryParameters: episodeId == null ? _partQuery ?? {'p': '1'} : null,
  ).toString();

  String get id {
    if (episodeId case final episode?) return 'ep$episode';
    if (cid case final cid?) return '$bvid:$cid';
    return page > 1 ? '$bvid:p$page' : bvid ?? '';
  }

  /// Whether [other] is this same video and same part.
  ///
  /// The local player always knows its [cid]; a share URL from the browser
  /// extension often names only the video and, at most, a page number. So the
  /// two references are matched on whatever they have in common: the same
  /// [cid] settles it, and otherwise both must resolve to the same page.
  bool matches(SyncVideoRef other) {
    if (episodeId != null || other.episodeId != null) {
      return episodeId == other.episodeId;
    }
    if (bvid != other.bvid) return false;
    if (cid != null && other.cid != null) return cid == other.cid;
    return page == other.page;
  }

  /// Parses UGC pages and exact episode links from the room.
  static SyncVideoRef? parse(Object? raw) {
    if (raw is! String || raw.isEmpty || raw.length > 2048) return null;
    final Uri url;
    try {
      url = Uri.parse(raw);
    } on FormatException {
      return null;
    }
    if (url.host.toLowerCase() != 'www.bilibili.com') return null;
    if ((url.scheme != 'https' && url.scheme != 'http') ||
        url.userInfo.isNotEmpty) {
      return null;
    }
    final path = url.path.replaceFirst(RegExp(r'/+$'), '');
    final episode = _episodePath.firstMatch(path)?.group(1);
    if (episode != null) return SyncVideoRef.episode(episode);
    final String? bvid;
    if (path.startsWith('/video/')) {
      bvid = path.substring('/video/'.length);
    } else if (path.startsWith('/festival/') || _listPath.hasMatch(path)) {
      bvid = url.queryParameters['bvid'];
    } else {
      return null;
    }
    if (bvid == null || !_bvidPattern.hasMatch(bvid)) return null;
    final page = url.queryParameters['p'];
    if (page != null) {
      final value = int.tryParse(page);
      if (value == null || value <= 0) return null;
    }
    final cid = url.queryParameters['cid'];
    if (cid != null) {
      final value = int.tryParse(cid);
      if (value == null || value <= 0) return null;
    }
    return SyncVideoRef(
      bvid: bvid,
      page: page == null ? 1 : int.parse(page),
      cid: cid,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is SyncVideoRef &&
      episodeId == other.episodeId &&
      bvid == other.bvid &&
      cid == other.cid &&
      page == other.page;

  @override
  int get hashCode => Object.hash(bvid, cid, page, episodeId);

  @override
  String toString() => url.toString();
}
