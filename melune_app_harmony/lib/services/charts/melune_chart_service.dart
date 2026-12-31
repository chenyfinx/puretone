import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../../models/music_models.dart';
import '../kugou/kugou_api.dart';

/// 一个平台榜单的静态描述。rankId 就是各平台自己的榜单 id（酷狗 rankid /
/// 网易云 playlist id / QQ topId / 酷我 bangId），platform 用来区分归属。
class ChartPlatform {
  const ChartPlatform(this.id, this.label);

  final String id;
  final String label;
}

/// 多平台真实榜单：直接抓各平台自己的榜单接口，而不是拿「热歌」当关键词去搜索。
///
/// 酷狗侧继续复用 [KugouApi]（带登录态与签名），其余平台走公开接口直连；
/// 曲目统一落成 [Song]（hash 留空），播放时由 app 状态的「按歌名+歌手回查酷狗」
/// 那条支路补 hash，保证点哪首就播哪首、且核对是同一首歌。
class MeluneChartService {
  MeluneChartService._();

  static final MeluneChartService instance = MeluneChartService._();

  static const List<ChartPlatform> platforms = <ChartPlatform>[
    ChartPlatform('kugou', '酷狗'),
    ChartPlatform('netease', '网易云'),
    ChartPlatform('qq', 'QQ音乐'),
    ChartPlatform('kuwo', '酷我'),
    ChartPlatform('migu', '咪咕'),
  ];

  static const String _ua =
      'Mozilla/5.0 (Linux; Android 12; HarmonyOS) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/120.0 Mobile Safari/537.36';

  Future<List<RankChartSummary>> charts(String platform) async {
    switch (platform) {
      case 'kugou':
        return KugouApi.instance.getRankList();
      case 'netease':
        return _neteaseCharts;
      case 'qq':
        return _qqCharts;
      case 'kuwo':
        return _kuwoCharts;
      case 'migu':
        return _miguCharts();
      default:
        return const <RankChartSummary>[];
    }
  }

  Future<List<Song>> tracks(
    RankChartSummary chart, {
    required String platform,
    int page = 1,
    int pageSize = 50,
  }) async {
    switch (platform) {
      case 'kugou':
        return KugouApi.instance
            .getRankSongs(chart.rankId, page: page, pageSize: pageSize);
      case 'netease':
        return _neteaseTracks(chart.rankId, pageSize);
      case 'qq':
        return _qqTracks(chart.rankId, pageSize);
      case 'kuwo':
        return _kuwoTracks(chart.rankId, pageSize);
      case 'migu':
        return _miguTracks(chart.rankId, pageSize);
      default:
        return const <Song>[];
    }
  }

  // ---------------------------------------------------------------------------
  // 网易云：/api/v3/playlist/detail 才回完整 tracks（老接口只剩 trackIds）
  // ---------------------------------------------------------------------------

  static const List<RankChartSummary> _neteaseCharts = <RankChartSummary>[
    RankChartSummary(
      rankId: 3778678,
      name: '网易云热歌榜',
      intro: '网易云音乐官方热歌榜',
      updateFrequency: '每天',
      zone: '热门榜',
      platform: 'netease',
    ),
    RankChartSummary(
      rankId: 3779629,
      name: '网易云新歌榜',
      intro: '网易云音乐官方新歌榜',
      updateFrequency: '每天',
      zone: '热门榜',
      platform: 'netease',
    ),
    RankChartSummary(
      rankId: 19723756,
      name: '网易云飙升榜',
      intro: '网易云音乐官方飙升榜',
      updateFrequency: '每天',
      zone: '热门榜',
      platform: 'netease',
    ),
    RankChartSummary(
      rankId: 2884035,
      name: '网易云原创榜',
      intro: '网易云音乐原创音乐榜',
      updateFrequency: '每周',
      zone: '特色榜',
      platform: 'netease',
    ),
  ];

  Future<List<Song>> _neteaseTracks(int playlistId, int limit) async {
    final uri = Uri.parse(
      'https://music.163.com/api/v3/playlist/detail'
      '?id=$playlistId&n=$limit&s=0',
    );
    final body = await _get(uri, headers: <String, String>{
      'User-Agent': _ua,
      'Referer': 'https://music.163.com/',
      'Cookie': 'appver=8.10.90; os=pc',
    });
    if (body.isEmpty) return const <Song>[];
    final decoded = _decode(body);
    final playlist = decoded is Map ? decoded['playlist'] : null;
    final tracks = playlist is Map ? playlist['tracks'] : null;
    if (tracks is! List) return const <Song>[];
    final out = <Song>[];
    for (var i = 0; i < tracks.length; i++) {
      final raw = tracks[i];
      if (raw is! Map) continue;
      final title = (raw['name'] ?? '').toString().trim();
      if (title.isEmpty) continue;
      final ar = raw['ar'] ?? raw['artists'];
      final artist = _joinedNames(ar);
      final al = raw['al'] ?? raw['album'];
      final cover = al is Map ? (al['picUrl'] ?? '').toString() : '';
      final albumName = al is Map ? (al['name'] ?? '').toString() : '';
      final dt = raw['dt'] ?? raw['duration'];
      final durMs = dt is num ? dt.toInt() : int.tryParse('$dt') ?? 0;
      out.add(
        Song(
          id: 'ne_${raw['id'] ?? i}',
          hash: '',
          title: title,
          artist: artist.isEmpty ? '未知歌手' : artist,
          album: albumName,
          durationSec: durMs > 1000 ? durMs ~/ 1000 : durMs,
          coverUrl: cover,
          sourcePlatform: '网易云',
        ),
      );
    }
    return out;
  }

  // ---------------------------------------------------------------------------
  // QQ 音乐：musicu.fcg + ToplistInfoServer.GetDetail，数据在 topList.data.data
  // ---------------------------------------------------------------------------

  static const List<RankChartSummary> _qqCharts = <RankChartSummary>[
    RankChartSummary(
      rankId: 26,
      name: 'QQ热歌榜',
      intro: 'QQ 音乐官方热歌榜',
      updateFrequency: '每天',
      zone: '热门榜',
      platform: 'qq',
    ),
    RankChartSummary(
      rankId: 62,
      name: 'QQ飙升榜',
      intro: 'QQ 音乐官方飙升榜',
      updateFrequency: '每天',
      zone: '热门榜',
      platform: 'qq',
    ),
    RankChartSummary(
      rankId: 27,
      name: 'QQ新歌榜',
      intro: 'QQ 音乐官方新歌榜',
      updateFrequency: '每天',
      zone: '热门榜',
      platform: 'qq',
    ),
    RankChartSummary(
      rankId: 4,
      name: 'QQ流行指数榜',
      intro: 'QQ 音乐流行指数',
      updateFrequency: '每天',
      zone: '热门榜',
      platform: 'qq',
    ),
    RankChartSummary(
      rankId: 58,
      name: 'QQ说唱榜',
      intro: 'QQ 音乐说唱榜',
      updateFrequency: '每周',
      zone: '曲风榜',
      platform: 'qq',
    ),
  ];

  Future<List<Song>> _qqTracks(int topId, int limit) async {
    final payload = <String, dynamic>{
      'comm': <String, dynamic>{'ct': 24, 'cv': 0},
      'topList': <String, dynamic>{
        'module': 'musicToplist.ToplistInfoServer',
        'method': 'GetDetail',
        'param': <String, dynamic>{
          'topId': topId,
          'offset': 0,
          'num': limit,
          'period': '',
        },
      },
    };
    final body = await _post(
      Uri.parse('https://u.y.qq.com/cgi-bin/musicu.fcg'),
      jsonEncode(payload),
      headers: <String, String>{
        'User-Agent': _ua,
        'Referer': 'https://y.qq.com/',
        'Content-Type': 'application/json',
      },
    );
    if (body.isEmpty) return const <Song>[];
    final decoded = _decode(body);
    if (decoded is! Map) return const <Song>[];
    final node = decoded['topList'];
    final data1 = node is Map ? node['data'] : null;
    final data2 = data1 is Map ? data1['data'] : null;
    // 实测：ToplistInfoServer.GetDetail 的曲目在 data.data.song（不是 songInfoList）
    final rawList = data2 is Map ? (data2['song'] ?? data2['songInfoList']) : null;
    if (rawList is! List) return const <Song>[];
    final out = <Song>[];
    for (var i = 0; i < rawList.length; i++) {
      final raw = rawList[i];
      if (raw is! Map) continue;
      final title = _stripExt((raw['title'] ?? raw['name'] ?? '').toString());
      if (title.isEmpty) continue;
      // 实测曲目是扁平结构：singerName 直接是字符串；老结构才是 singer 列表
      final singerList = _joinedNames(raw['singer']);
      final singerFlat = (raw['singerName'] ?? '').toString().trim();
      final singer = singerFlat.isNotEmpty ? singerFlat : singerList;
      final albumMid = (raw['albumMid'] ?? '').toString();
      final albumName = raw['album'] is Map
          ? (raw['album']['name'] ?? '').toString()
          : '';
      final interval = raw['interval'] ?? raw['songInterval'];
      final dur = interval is num
          ? interval.toInt()
          : int.tryParse('$interval') ?? 0;
      out.add(
        Song(
          id: 'qq_${raw['mid'] ?? raw['songId'] ?? i}',
          hash: '',
          title: title,
          artist: singer.isEmpty ? '未知歌手' : singer,
          album: albumName,
          durationSec: dur,
          coverUrl: albumMid.isEmpty
              ? ''
              : 'https://y.gtimg.cn/music/photo_new/T002R300x300M000$albumMid.jpg',
          sourcePlatform: 'QQ音乐',
        ),
      );
    }
    return out;
  }

  // ---------------------------------------------------------------------------
  // 酷我：ksong.s 不是合法 JSON（单引号 + ks_data= 前缀），只能按段剖
  // ---------------------------------------------------------------------------

  static const List<RankChartSummary> _kuwoCharts = <RankChartSummary>[
    RankChartSummary(
      rankId: 3,
      name: '酷我热歌榜',
      intro: '酷我音乐季度热歌',
      updateFrequency: '每天',
      zone: '热门榜',
      platform: 'kuwo',
    ),
    RankChartSummary(
      rankId: 5,
      name: '酷我新歌榜',
      intro: '酷我音乐新歌抢先',
      updateFrequency: '每天',
      zone: '热门榜',
      platform: 'kuwo',
    ),
    RankChartSummary(
      rankId: 98,
      name: '酷我流行金曲榜',
      intro: '酷我音乐流行金曲',
      updateFrequency: '每周',
      zone: '热门榜',
      platform: 'kuwo',
    ),
    RankChartSummary(
      rankId: 104,
      name: '酷我网络热歌榜',
      intro: '酷我音乐网络热歌',
      updateFrequency: '每周',
      zone: '特色榜',
      platform: 'kuwo',
    ),
    RankChartSummary(
      rankId: 11,
      name: '酷我情歌榜',
      intro: '酷我音乐情歌榜',
      updateFrequency: '每周',
      zone: '曲风榜',
      platform: 'kuwo',
    ),
    RankChartSummary(
      rankId: 6,
      name: '酷我经典金曲榜',
      intro: '酷我音乐经典金曲',
      updateFrequency: '每周',
      zone: '特色榜',
      platform: 'kuwo',
    ),
  ];

  Future<List<Song>> _kuwoTracks(int bangId, int limit) async {
    final uri = Uri.parse(
      'http://kbangserver.kuwo.cn/ksong.s?f=json&type=bang&data=content'
      '&bangid=$bangId&pn=0&rn=$limit&show_copyright_off=0',
    );
    final body = await _get(uri, headers: <String, String>{'User-Agent': _ua});
    if (body.isEmpty) return const <Song>[];
    final out = <Song>[];
    final itemRe = RegExp(r'\{[^{}]*\}');
    for (final m in itemRe.allMatches(body)) {
      final seg = m.group(0);
      if (seg == null) continue;
      final title = _stripExt(_kuwoField(seg, 'name'));
      if (title.isEmpty) continue;
      final artist = _kuwoField(seg, 'artist');
      if (artist.isEmpty) continue;
      final album = _kuwoField(seg, 'album');
      final id = _kuwoField(seg, 'id');
      final dur = int.tryParse(_kuwoField(seg, 'duration')) ?? 0;
      final cover = _kuwoField(seg, 'albumcover');
      out.add(
        Song(
          id: 'kuwo_${id.isEmpty ? out.length : id}',
          hash: '',
          title: title,
          artist: artist,
          album: album,
          durationSec: dur,
          coverUrl: cover.isEmpty
              ? ''
              : cover.replaceFirst('http://', 'https://'),
          sourcePlatform: '酷我',
        ),
      );
    }
    return out;
  }

  static String _kuwoField(String seg, String key) {
    final re = RegExp(
      "['\"]$key['\"]\\s*:\\s*['\"]([^'\"]*)['\"]",
      caseSensitive: false,
    );
    final m = re.firstMatch(seg);
    final v = m?.group(1) ?? '';
    return v.replaceAll(r'\/', '/').trim();
  }

  // ---------------------------------------------------------------------------
  // 咪咕：目录走 rank-index v2.0（特色榜/尖叫榜/精选榜单），曲目走 rank-info v1.0，
  // 每页 50 或 100 首、无需登录；曲目本体是 contents[].songData 的 JSON 字符串。
  // ---------------------------------------------------------------------------

  static const String _miguIndexUrl =
      'https://app.u.nf.migu.cn/bmw/rank/rank-index/v2.0';
  static const String _miguSongsUrl =
      'https://app.c.nf.migu.cn/bmw/rank/rank-info/v1.0';

  /// 目录接口不可用时的兜底（真机首屏不至于空）——这些 rankId 都已实测可出曲。
  static const List<RankChartSummary> _miguFallbackCharts =
      <RankChartSummary>[
        RankChartSummary(
          rankId: 83048887,
          name: '咪咕全网热歌榜',
          intro: '咪咕音乐 · 全网热歌',
          updateFrequency: '每天',
          zone: '特色榜',
          platform: 'migu',
        ),
        RankChartSummary(
          rankId: 83049014,
          name: '咪咕抖音热歌榜',
          intro: '咪咕音乐 · 抖音热歌',
          updateFrequency: '每天',
          zone: '特色榜',
          platform: 'migu',
        ),
        RankChartSummary(
          rankId: 83048867,
          name: '咪咕免费热歌榜',
          intro: '咪咕音乐 · 免费热歌',
          updateFrequency: '每天',
          zone: '特色榜',
          platform: 'migu',
        ),
        RankChartSummary(
          rankId: 83049056,
          name: '咪咕收藏人气榜',
          intro: '咪咕音乐 · 收藏人气',
          updateFrequency: '每天',
          zone: '特色榜',
          platform: 'migu',
        ),
        RankChartSummary(
          rankId: 76557745,
          name: '咪咕会员臻爱榜',
          intro: '咪咕音乐 · 会员臻爱',
          updateFrequency: '每天',
          zone: '特色榜',
          platform: 'migu',
        ),
        RankChartSummary(
          rankId: 83176390,
          name: '咪咕国风热歌榜',
          intro: '咪咕音乐 · 国风热歌',
          updateFrequency: '每天',
          zone: '尖叫榜',
          platform: 'migu',
        ),
        RankChartSummary(
          rankId: 23189399,
          name: '咪咕内地榜',
          intro: '咪咕音乐 · 内地榜',
          updateFrequency: '每天',
          zone: '尖叫榜',
          platform: 'migu',
        ),
      ];

  Future<List<RankChartSummary>> _miguCharts() async {
    final body = await _get(
      Uri.parse(_miguIndexUrl),
      headers: <String, String>{'User-Agent': _ua},
    );
    if (body.isEmpty) return _miguFallbackCharts;
    final decoded = _decode(body);
    if (decoded is! Map) return _miguFallbackCharts;
    final data = decoded['data'];
    final groups = data is Map ? data['contents'] : null;
    if (groups is! List) return _miguFallbackCharts;

    final out = <RankChartSummary>[];
    final seen = <int>{};
    for (final group in groups) {
      if (group is! Map) continue;
      final style = (group['style'] ?? '').toString().trim();
      final zoneRaw = style.replaceFirst('咪咕', '');
      final zone = zoneRaw.isEmpty ? '热门榜' : zoneRaw;
      final items = group['contents'];
      if (items is! List) continue;
      for (final item in items) {
        if (item is! Map) continue;
        final id = int.tryParse((item['rankId'] ?? '').toString());
        final name = (item['rankName'] ?? '').toString().trim();
        if (id == null || name.isEmpty || !seen.add(id)) continue;
        // 尖叫榜/精选榜分组里会带几条曲目预览（txt=歌名、txt2=歌手）
        final previews = <String>[];
        final inner = item['contents'];
        if (inner is List) {
          for (final p in inner) {
            if (p is! Map) continue;
            final t = (p['txt'] ?? '').toString().trim();
            if (t.isEmpty) continue;
            final a = (p['txt2'] ?? '').toString().trim();
            previews.add(a.isEmpty ? t : '$t - $a');
            if (previews.length >= 3) break;
          }
        }
        out.add(
          RankChartSummary(
            rankId: id,
            name: name,
            intro: '咪咕音乐 · ${style.isEmpty ? '榜单' : style}',
            updateFrequency: '每天',
            coverUrl: (item['imageUrl'] ?? '').toString(),
            zone: zone,
            previewSongs: previews,
            platform: 'migu',
          ),
        );
      }
    }
    return out.isEmpty ? _miguFallbackCharts : out;
  }

  Future<List<Song>> _miguTracks(int rankId, int limit) async {
    final out = <Song>[];
    for (var page = 1; page <= 4; page++) {
      final body = await _get(
        Uri.parse('$_miguSongsUrl?pageNo=$page&rankId=$rankId'),
        headers: <String, String>{'User-Agent': _ua},
      );
      if (body.isEmpty) break;
      final decoded = _decode(body);
      if (decoded is! Map) break;
      final data = decoded['data'];
      final items = data is Map ? data['contents'] : null;
      if (items is! List || items.isEmpty) break;

      for (final item in items) {
        if (item is! Map) continue;
        final rawSong = item['songData'];
        final songRaw = rawSong is String ? _decode(rawSong) : rawSong;
        if (songRaw is! Map) continue;
        final title = (songRaw['songName'] ?? '').toString().trim();
        if (title.isEmpty) continue;
        final artist = _joinedNames(songRaw['singerList']);
        final contentId = (songRaw['contentId'] ??
                songRaw['copyrightId'] ??
                songRaw['songId'] ??
                '')
            .toString();
        final durRaw = songRaw['duration'];
        var dur = durRaw is num ? durRaw.toInt() : int.tryParse('$durRaw') ?? 0;
        // 咪咕 duration 单位是秒；个别字段会给毫秒，超过 9999 就按毫秒折回。
        if (dur > 9999) dur = dur ~/ 1000;
        final cover = (songRaw['img1'] ??
                songRaw['img2'] ??
                songRaw['img3'] ??
                songRaw['albumImg'] ??
                '')
            .toString();
        out.add(
          Song(
            id: 'migu_${contentId.isEmpty ? '${rankId}_${out.length}' : contentId}',
            hash: '',
            title: _stripExt(title),
            artist: artist.isEmpty ? '未知歌手' : artist,
            album: (songRaw['album'] ?? '').toString(),
            durationSec: dur,
            coverUrl: cover,
            sourcePlatform: '咪咕',
          ),
        );
        if (out.length >= limit) return out;
      }

      final hasNext = data is Map && data['hasNextPage'] == true;
      if (!hasNext) break;
    }
    return out;
  }

  // ---------------------------------------------------------------------------
  // 公共小工具
  // ---------------------------------------------------------------------------

  static Future<String> _get(
    Uri uri, {
    required Map<String, String> headers,
    int timeoutSec = 12,
  }) async {
    final client = HttpClient()..connectionTimeout = Duration(seconds: timeoutSec);
    try {
      final req = await client.getUrl(uri);
      headers.forEach(req.headers.set);
      final res = await req.close().timeout(Duration(seconds: timeoutSec));
      if (res.statusCode < 200 || res.statusCode >= 300) {
        await res.drain<void>();
        return '';
      }
      return await res.transform(utf8.decoder).join();
    } catch (_) {
      return '';
    } finally {
      client.close(force: true);
    }
  }

  static Future<String> _post(
    Uri uri,
    String body, {
    required Map<String, String> headers,
    int timeoutSec = 12,
  }) async {
    final client = HttpClient()..connectionTimeout = Duration(seconds: timeoutSec);
    try {
      final req = await client.postUrl(uri);
      headers.forEach(req.headers.set);
      req.add(utf8.encode(body));
      final res = await req.close().timeout(Duration(seconds: timeoutSec));
      if (res.statusCode < 200 || res.statusCode >= 300) {
        await res.drain<void>();
        return '';
      }
      return await res.transform(utf8.decoder).join();
    } catch (_) {
      return '';
    } finally {
      client.close(force: true);
    }
  }

  static dynamic _decode(String body) {
    try {
      return jsonDecode(body);
    } catch (_) {
      return null;
    }
  }

  static String _joinedNames(dynamic raw) {
    if (raw is! List) return '';
    final names = <String>[];
    for (final item in raw) {
      if (item is Map) {
        final n = (item['name'] ?? item['singerName'] ?? '').toString().trim();
        if (n.isNotEmpty) names.add(n);
      } else if (item != null) {
        final n = item.toString().trim();
        if (n.isNotEmpty) names.add(n);
      }
    }
    return names.join('/');
  }

  static String _stripExt(String raw) {
    var s = raw.trim();
    s = s.replaceAll(RegExp(r'\.(mp3|flac|m4a|wav|ape|ogg|aac)$', caseSensitive: false), '');
    return s.trim();
  }
}
