import { MethodCall, MethodChannel, EventChannel, EventSink, StreamHandler, FlutterEngine } from '@ohos/flutter_ohos';
import { MethodResult } from '@ohos/flutter_ohos/src/main/ets/plugin/common/MethodChannel';
import { MethodCallHandler } from '@ohos/flutter_ohos/src/main/ets/plugin/common/MethodChannel';
import { common } from '@kit.AbilityKit';
import { audio } from '@kit.AudioKit';
import { fileIo } from '@kit.CoreFileKit';
import { BusinessError, batteryInfo } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { MeluneAudioPlayer, MelunePlaybackSnapshot } from './MeluneAudioPlayer';
import { MelunePlaybackSession, MeluneMediaCommands } from './MelunePlaybackSession';
import { MeluneCardBridge, MeluneCardHost } from '../card/MeluneCardBridge';
import { MeluneLiveView } from './MeluneLiveView';
import { AudioFx, BakeOutcome, LocalEffectItem } from '../audio/MeluneAudioFx';
import { FxResult } from 'libmelune_audio.so';

/**
 * 自建实况窗（状态栏胶囊 + 锁屏卡片）默认**开**，对齐 2.9 的歌词体验。
 *
 * 两种呈现都保留，由这个开关挑：
 *  - 开：LiveViewKit 实况窗，卡片=歌名/当前歌词/播放态，胶囊=图标+歌名+歌词，
 *    锁屏顶部也是同一张卡；歌词逐句由原生按时间轴算出来写进 content/capsule。
 *  - 关：只剩系统媒体胶囊，歌词靠 AVMetadata.subtitle（胶囊副行）与 lyric（锁屏滚动）。
 * 开的时候状态栏可能出现两枚胶囊（系统 ♪ + 实况窗），设置页可随时切回单枚。
 */
const DEFAULT_LYRIC_CAPSULE: boolean = true;

const TAG: string = 'MeluneChannel';

/** 成品缓存上限：攒到这么大就按时间从旧到新清，免得吃满用户存储 */
const EQ_CACHE_LIMIT_BYTES: number = 320 * 1024 * 1024;

const METHOD_CHANNEL: string = 'com.xhd2005.puretone.v3/player';
const EVENT_CHANNEL: string = 'com.xhd2005.puretone.v3/player_events';

interface CommandEvent {
  type: string;
  command: string;
}

/** 上一次真正喂给播放器的地址与进度：卡片冷启动时原生可以直接拿它出声，不用等 Dart 引擎起来 */
interface LastStream {
  url?: string;
  cacheKey?: string;
  headers?: Record<string, string>;
  title?: string;
  artist?: string;
  album?: string;
  coverUrl?: string;
  durationMs?: number;
  positionMs?: number;
  playing?: boolean;
  /** 上次起播用的是哪份音效成品（整首已渲完的 WAV），冷启直接拿它起播就不用再换源 */
  fxPath?: string;
  ts?: number;
}

/** Dart 推来的「接下来要放的曲目」：地址已经换好，就等起播 */
interface UpcomingTrack {
  url: string;
  cacheKey: string;
  headers: Record<string, string>;
  /** Dart 给的这首时长：预热烘头段时用它撑满整首，免得退回「整首处理」白烧几秒 CPU */
  durationMs: number;
}

/** 预热就位的一份成品：cacheKey + 成品路径 + 本地源（整首补齐要用） */
interface PreparedBake {
  key: string;
  dst: string;
  src: string;
}

const LAST_STREAM_FILE: string = 'melune_v3_last_stream.json';
/** 音效渲染用本地音源的索引条目：已下载的文件路径 + 大小（防止被 cache 清掉后误用半截文件） */
interface FxSrcEntry {
  path: string;
  size: number;
  ts: number;
}
/** 音效渲染用本地音源的索引：cacheKey -> 已下载文件（避免每次重新下整首） */
const FXSRC_FILE: string = 'melune_v3_fxsrc.json';
/** 音效参数的落盘：冷启第一件事就要恢复它，否则渲染签名与上次不一致（会多换一次源、也听不到音效） */
const FXSTATE_FILE: string = 'melune_v3_fxstate.json';
interface FxStateFile {
  bands?: number[];
  wet?: number;
  id?: string;
  name?: string;
  source?: string;
  path?: string;
}
/** 各平台直链带签名，一般 6 小时内有效；更早的地址宁可让 Dart 重新取址 */
const LAST_STREAM_TTL_MS: number = 6 * 60 * 60 * 1000;

/**
 * Dart 侧 MeluneNativePlayer 的鸿蒙落地：
 * - `.../player` 收 29+ 个方法（核心是 loadAndPlay / 播控 / seek / 音量速度）；
 * - `.../player_events` 回 timeUpdate / stateChange / mediaCommand。
 *
 * 与安卓 Media3 实现相比，鸿蒙这版刻意只做播放链路必需的能力：
 * EQ / 空间音效 / DLNA / 独占音频 / 音效变轨全部返回“不支持”，让 Dart 侧
 * 走它自己的降级分支，先把能放歌、能锁屏、能后台这一步做实。
 */
export class MelunePlayerChannel {
  private engine: FlutterEngine;
  private ctx: common.UIAbilityContext;
  private player: MeluneAudioPlayer = new MeluneAudioPlayer();
  private session: MelunePlaybackSession = new MelunePlaybackSession();
  private sink: EventSink | undefined = undefined;
  private methodChannel: MethodChannel | undefined = undefined;
  private eventChannel: EventChannel | undefined = undefined;
  private currentTitle: string = '';
  private currentArtist: string = '';
  private currentAlbum: string = '';
  private liveLyric: string = '';
  private lyricLineCount: number = 0;
  private currentCoverUrl: string = '';
  private favoriteState: boolean = false;
  private cardBridge: MeluneCardBridge | undefined = undefined;
  /** 状态栏实况窗（胶囊 + 锁屏卡片）：歌名 / 当前歌词 / 服务按钮 */
  private liveView: MeluneLiveView = new MeluneLiveView();
  /** 歌词胶囊开关：Dart 设置页可切（false 时只剩系统媒体胶囊，只有歌名没有歌词） */
  private lyricCapsule: boolean = DEFAULT_LYRIC_CAPSULE;
  /**
   * 逐句歌词：Dart 只把整条时间轴（setLyricsTimeline）给我，并不逐句推「现在唱到哪」，
   * 所以当前句由这里按播放进度自己算，再同时喂给锁屏（singleLyricText）和实况窗。
   */
  private lyricStarts: number[] = [];
  private lyricTexts: string[] = [];
  private lyricOffsetMs: number = 0;
  private lyricTick: number = -1;
  private lyricShown: string = '';
  /**
   * 均衡器：系统 AVPlayer 不交出采样数据，所以在 native 内核里把整首重渲成无损 WAV 再换源。
   * 口径（用户拍板）：一律 WAV 不降采样；只在当前播放位置往后先渲一段（头段）就换源，
   * 用户不用等整首处理完；整首由 native 线程在后台补齐。
   */
  private fx: AudioFx = new AudioFx();
  private fxReady: boolean = false;
  /** 当前曲目的原始地址与本地化后的路径（网络音频要先落盘才能解） */
  private srcRaw: string = '';
  private srcLocal: string = '';
  /** 成品缓存的稳定身份：优先用 Dart 送的 cacheKey，没有才退回播放地址 */
  private fxCacheKey: string = '';
  private trackSeqCur: number = 0;
  /** 这一首有没有已经排过渲染（避免每条 timeUpdate 都重排） */
  private eqTriedSeq: number = -1;
  /** 头段渲完、等暂停/播完再补整首（播放中不跑重活） */
  private pendingRestSrc: string = '';
  private pendingRestDst: string = '';
  /** 正在播放的成品路径（EQ 生效时非空）；关掉 EQ 要退回原声 */
  private bakedPath: string = '';
  /**
   * 播放器「现在真正在放的那个文件」。bakedPath 只是「我们打算用哪份成品」，
   * 会随着 Dart 重下参数（setBands / applySpatialEffect）被清掉；
   * 冷启卡片已经在放的那份成品不能因为 bakedPath 被清而再换一次源。
   */
  private playingPath: string = '';
  private baking: boolean = false;
  /** 每次换歌/改参数都 ++，旧的任务回来就对不上号，直接丢弃 */
  private fxToken: number = 0;
  private eqTimer: number = -1;
  /** 已排队的那次渲染是不是「渲完要换源」。后台补渲不能把这种任务顶掉 */
  private eqPendingSwap: boolean = false;
  private eqNotice: string = '';
  /**
   * 头段预热失败、只好先放原声的那一首：等缓过来的头段渲完要自动补换一次，
   * 否则这一整首都是干的、用户得手动再点一次音效才听得到效果。
   */
  private fallbackDrySeq: number = -1;
  /** 变轨（歌曲音效 / 人声伴奏切换）前的原始地址与缓存身份，用来「恢复原声」 */
  private baseRawUrl: string = '';
  private baseCacheKey: string = '';
  /** 上一次 loadAndPlay 带的请求头（变轨音源要沿用，否则鉴权源会 403） */
  private lastHeaders: Record<string, string> = {};
  /** Dart eventChannel 还没订阅时先排队的卡片命令 */
  private pendingCommands: string[] = [];
  /** 上次落盘「当前地址/进度」的时刻与播放态（卡片冷启动直接从这份文件起播） */
  private lastStreamWriteAt: number = 0;
  private lastStreamPlaying: boolean = false;
  /** 上一个有效时长：播完瞬间 duration 会归零，靠它判断「上次是不是放到结尾」 */
  private lastKnownDuration: number = 0;
  /** Dart 随 loadAndPlay 给的这首时长（毫秒）：头段渲染用它撑满整首，避免退回「整首处理」 */
  private trackDurationMs: number = 0;
  /**
   * 冷启「上次那首」的展示位置与时长：播放器里还没有音源时，卡片要显示这首歌停在原处，
   * 而不是 0:00。真起播（loadAndPlay）后立刻清掉，交还给播放器快照。
   */
  private restoredPositionMs: number = 0;
  private restoredDurationMs: number = 0;
  /**
   * 下一首预热：Dart 每次起播后会推来「接下来两首的可播地址」（syncUpcomingTracks）。
   * 原生这边趁当前这首在放，把下一首的源先下好、头段先烘好 —— 切歌时直接以成品起播，
   * 既没有「式样先干声再换源」，也没有那 300~1700ms 的头段渲染等待。
   */
  private upcoming: UpcomingTrack[] = [];
  private prefetchingUpcoming: boolean = false;
  /** 已经预热好的成品（最多两首）：切歌时按 cacheKey 命中就直接以它起播 */
  private prepared: PreparedBake[] = [];
  /**
   * 预热时源地址可能已经过期（酷狗/咪咕的直链带时效，暂停十几分钟后就不能下了）。
   * 原生这边没法重新签名，只能回头求 Dart 重新取一次址；同一个 key 20s 内不重复求。
   */
  private staleAskedKey: string = '';
  private staleAskedAt: number = 0;

  constructor(engine: FlutterEngine, ctx: common.UIAbilityContext) {
    this.engine = engine;
    this.ctx = ctx;
  }

  register(): void {
    // 冷启动先清一次上个版本/上个进程留在系统里的自建实况窗，避免状态栏出现「双胶囊」
    this.liveView.purgeResidual();
    const messenger = this.engine.getDartExecutor().getBinaryMessenger();
    this.player.setEmitter((event: Object) => {
      this.onPlayerEvent(event);
    });

    const handler: MethodCallHandler = {
      onMethodCall: (call: MethodCall, result: MethodResult) => {
        this.dispatch(call, result);
      }
    };
    this.methodChannel = new MethodChannel(messenger, METHOD_CHANNEL);
    this.methodChannel.setMethodCallHandler(handler);

    const streamHandler: StreamHandler = {
      onListen: (args: ESObject, events: EventSink) => {
        this.sink = events;
        // 补发订阅之前就到的卡片命令（冷启动点卡片播放最常见）
        const queued: string[] = this.pendingCommands;
        this.pendingCommands = [];
        for (let i = 0; i < queued.length; i++) {
          const ev: CommandEvent = { type: 'mediaCommand', command: queued[i] };
          this.emit(ev);
        }
      },
      onCancel: (args: ESObject) => {
        this.sink = undefined;
      }
    };
    this.eventChannel = new EventChannel(messenger, EVENT_CHANNEL);
    this.eventChannel.setStreamHandler(streamHandler);

    // 锁屏/播控中心/耳机按键 -> 播放器或 Dart
    const commands: MeluneMediaCommands = {
      play: () => {
        this.player.play();
      },
      pause: () => {
        this.player.pause();
      },
      next: () => {
        this.emitCommand('next');
      },
      prev: () => {
        this.emitCommand('previous');
      },
      seek: (ms: number) => {
        this.player.seekTo(ms);
      }
    };
    this.session.setCommands(commands);
    this.session.init(this.ctx);

    // 均衡器内核（native）：缓存目录先建好，后面换源要用
    try {
      this.fx.init(this.ctx);
      this.fxReady = true;
      hilog.info(0x0D00, TAG, 'audiofx ready');
      // 参数必须早于任何一次渲染：否则冷启会先按「干声」渲一份成品，
      // Dart 恢复音效后又算出另一个签名，白白再换一次源（也听着没音效）
      this.restoreFxState();
    } catch (e) {
      const err = e as BusinessError;
      hilog.error(0x0D00, TAG, 'audiofx init failed %{public}s', `${err.code}`);
    }

    // 冷启先把「上次那首」的歌名/歌手/封面/时长补上，再让卡片桥开工：
    // 播放器里这时还没有音源，但上次是暂停着退出的，卡片不该显示「未在播放」。
    // 必须在 cardBridge.start() 之前做，否则第一拍推出去的就是空快照。
    this.hydrateLastStreamMeta();

    // 桌面卡片：每秒把播放态落盘并推给已放置的卡片（卡片进程读同一份沙箱文件）
    try {
      this.cardBridge = new MeluneCardBridge(this.ctx, new PlayerCardHost(this));
      this.cardBridge.start();
    } catch (e) {
      hilog.error(0x0D00, TAG, 'card bridge start failed');
    }
    hilog.info(0x0D00, TAG, 'channels registered');
  }

  // ---- 供卡片宿主（PlayerCardHost）调用的窄接口：卡片不需要碰私有状态 ----

  cardIsPlaying(): boolean {
    return this.player.isPlaying();
  }

  cardPlay(): void {
    this.player.play();
  }

  /** 播放器里挂着音源才算「能直接播」；冷启动是空的，得让 Dart 去续播上次会话 */
  cardCanPlay(): boolean {
    return this.player.hasSource() && this.currentTitle.length > 0;
  }

  cardRequestTogglePlay(): void {
    // 冷启动（播放器里还没音源）：不等 Dart 引擎起来，也不等 EQ 头段渲完，
    // 直接拿上次落盘的直链原声起播 —— 卡片点下去就是一声响。
    this.diag('card intent');
    if (this.tryCardFastStart()) {
      return;
    }
    this.emitCommand('togglePlay');
  }

  cardPause(): void {
    this.player.pause();
  }

  cardNext(): void {
    this.emitCommand('next');
  }

  cardPrevious(): void {
    this.emitCommand('previous');
  }

  cardFavorite(): void {
    this.emitCommand('toggleFavorite');
  }

  cardOpenNowPlaying(): void {
    this.emitOpenNowPlaying();
  }

  cardTitle(): string {
    return this.currentTitle;
  }

  cardArtist(): string {
    return this.currentArtist;
  }

  cardCoverUrl(): string {
    return this.currentCoverUrl;
  }

  cardDurationMs(): number {
    if (!this.player.hasSource() && this.restoredDurationMs > 0) {
      return this.restoredDurationMs;
    }
    return this.player.snapshot().durationMs;
  }

  cardPositionMs(): number {
    if (!this.player.hasSource() && this.restoredDurationMs > 0) {
      return this.restoredPositionMs;
    }
    return this.player.snapshot().positionMs;
  }

  cardLyric(): string {
    return this.liveLyric;
  }

  cardFavoriteState(): boolean {
    return this.favoriteState;
  }

  // ---- 卡片冷启动快速起播 ----
  // 冷启动时 Dart 引擎要几秒才起来，起来后才取址、起播；用户看到的就是「点了播放半天没声」。
  // 这里把「上次真正喂给播放器的地址 + 进度」落盘，卡片一点就直接原声出声，
  // Dart 起来后只接管状态、不再重载（音效由头段渲完自动补换一次接上）。

  /** 落盘当前音源与进度：节流 5 秒，播放态一变立刻写 */
  private saveLastStream(): void {
    const url: string = this.srcRaw;
    if (url.length === 0) {
      return;
    }
    const snap: MelunePlaybackSnapshot = this.player.snapshot();
    // 播完那一刻 snapshot 的 duration 会归零，若直接落盘就丢了时长，
    // 冷启时判断不出「已经放到结尾」——所以记住上一个有效时长。
    let dur: number = snap.durationMs;
    if (dur > 0) {
      this.lastKnownDuration = dur;
    } else {
      dur = this.lastKnownDuration;
    }
    const now: number = Date.now();
    if (now - this.lastStreamWriteAt < 5000 && snap.playing === this.lastStreamPlaying) {
      return;
    }
    this.lastStreamWriteAt = now;
    this.lastStreamPlaying = snap.playing;
    const data: LastStream = {
      url: url,
      cacheKey: this.fxCacheKey,
      headers: this.lastHeaders,
      title: this.currentTitle,
      artist: this.currentArtist,
      album: this.currentAlbum,
      coverUrl: this.currentCoverUrl,
      durationMs: dur,
      positionMs: snap.positionMs,
      playing: snap.playing,
      fxPath: this.bakedPath,
      ts: now
    };
    const path: string = `${this.ctx.filesDir}/${LAST_STREAM_FILE}`;
    try {
      const file = fileIo.openSync(path, fileIo.OpenMode.CREATE | fileIo.OpenMode.READ_WRITE
        | fileIo.OpenMode.TRUNC);
      fileIo.writeSync(file.fd, JSON.stringify(data));
      fileIo.closeSync(file);
    } catch (e) {
      const err = e as BusinessError;
      hilog.warn(0x0D00, TAG, `last stream write failed %{public}s`, err.message);
    }
  }

  /** 只留文件名，diag 里看谁是谁 */
  private baseName(path: string): string {
    if (path.length === 0) {
      return '-';
    }
    const i: number = path.lastIndexOf('/');
    return i >= 0 ? path.substring(i + 1) : path;
  }

  /** 真机 hilog 会被 LOGLIMIT 丢行，关键链路另写一份文件，验收时直接看这个 */
  private diag(line: string): void {
    const path: string = `${this.ctx.filesDir}/melune_v3_diag.log`;
    try {
      const stamp: string = new Date().toISOString().substring(11, 23);
      const file = fileIo.openSync(path, fileIo.OpenMode.CREATE | fileIo.OpenMode.READ_WRITE
        | fileIo.OpenMode.APPEND);
      fileIo.writeSync(file.fd, `${stamp} ${line}\n`);
      fileIo.closeSync(file);
    } catch (e) {
    }
  }

  /**
   * 音效渲染要用的本地音源：命中「按 cacheKey 记的 src 索引」就直接复用，
   * 别每次都把整首 FLAC 重新下一遍（真机上一首 25~30MB，重新下载要一两分钟，用户只会觉得音效没用）。
   */
  private async ensureFxSrc(url: string): Promise<string> {
    if (this.srcLocal.length > 0) {
      return this.srcLocal;
    }
    const cached: string = this.findCachedFxSrc(this.fxCacheKey);
    if (cached.length > 0) {
      this.srcLocal = cached;
      hilog.info(0x0D00, TAG, `eq src reuse cached file ${cached}`);
      this.diag(`src reuse ${cached}`);
      return cached;
    }
    this.diag('src miss -> download');
    const src: string = await this.fx.ensureLocalFile(url);
    if (src.length > 0) {
      this.srcLocal = src;
      this.rememberFxSrc(this.fxCacheKey, src);
      this.diag(`src downloaded ${src}`);
    }
    return src;
  }

  /** 参数一变就落盘：只记元数据（均衡 band、干湿比、脉冲文件路径），不碰 native */
  private saveFxState(): void {
    if (!this.fxReady) {
      return;
    }
    const spatial = this.fx.activeSpatial();
    const data: FxStateFile = {
      bands: this.fx.bands(),
      wet: this.fx.wetMix(),
      id: spatial === null ? '' : spatial.id,
      name: spatial === null ? '' : spatial.name,
      source: spatial === null ? '' : spatial.source,
      path: spatial === null ? '' : spatial.path
    };
    try {
      const path: string = `${this.ctx.filesDir}/${FXSTATE_FILE}`;
      const file = fileIo.openSync(path, fileIo.OpenMode.CREATE | fileIo.OpenMode.READ_WRITE
        | fileIo.OpenMode.TRUNC);
      fileIo.writeSync(file.fd, JSON.stringify(data));
      fileIo.closeSync(file);
    } catch (e) {
      hilog.warn(0x0D00, TAG, 'fx state write failed');
    }
  }

  /** 冷启恢复上次的均衡与空间音效参数（脉冲文件不在就不启用，免得渲染报错） */
  private restoreFxState(): void {
    const path: string = `${this.ctx.filesDir}/${FXSTATE_FILE}`;
    let data: FxStateFile | undefined = undefined;
    try {
      const raw: string = fileIo.readTextSync(path);
      if (raw.length === 0) {
        return;
      }
      data = JSON.parse(raw) as FxStateFile;
    } catch (e) {
      return;
    }
    if (data === undefined || data === null) {
      return;
    }
    const bands: number[] = data.bands === undefined ? [] : data.bands;
    if (bands.length > 0) {
      this.fx.setBands(bands);
    }
    const wet: number = data.wet === undefined ? 1 : data.wet;
    this.fx.setWet(wet);
    const irPath: string = data.path === undefined ? '' : `${data.path}`;
    if (irPath.length > 0) {
      let exists: boolean = false;
      try {
        exists = fileIo.accessSync(irPath);
      } catch (e) {
        exists = false;
      }
      if (exists) {
        this.fx.setSpatial(data.id === undefined ? '' : `${data.id}`,
          data.name === undefined ? '' : `${data.name}`,
          data.source === undefined ? '' : `${data.source}`, irPath);
      } else {
        this.diag(`fxstate ir missing ${irPath}`);
      }
    }
    this.diag(`fxstate restored bands=${bands.length} ir=${irPath.length > 0 ? 1 : 0} wet=${wet}`);
  }

  private readFxSrcMap(): Record<string, FxSrcEntry> {
    const path: string = `${this.ctx.filesDir}/${FXSRC_FILE}`;
    try {
      const raw: string = fileIo.readTextSync(path);
      if (raw.length === 0) {
        return {} as Record<string, FxSrcEntry>;
      }
      const parsed: Record<string, FxSrcEntry> = JSON.parse(raw) as Record<string, FxSrcEntry>;
      return parsed !== null && parsed !== undefined ? parsed : {} as Record<string, FxSrcEntry>;
    } catch (e) {
      return {} as Record<string, FxSrcEntry>;
    }
  }

  /** 索引里的文件还在、且大小没变（没被 cache 清掉/截断）才算命中 */
  private findCachedFxSrc(key: string): string {
    if (key.length === 0) {
      return '';
    }
    const map: Record<string, FxSrcEntry> = this.readFxSrcMap();
    const entry: FxSrcEntry | undefined = map[key];
    if (entry === undefined || entry === null || entry.path === undefined || entry.path.length === 0) {
      return '';
    }
    try {
      const stat: fileIo.Stat = fileIo.statSync(entry.path);
      if (stat.size > 1024 && stat.size === entry.size) {
        return entry.path;
      }
    } catch (e) {
      // 文件不在了：当作未命中
    }
    return '';
  }

  private rememberFxSrc(key: string, path: string): void {
    if (key.length === 0 || path.length === 0) {
      return;
    }
    try {
      const stat: fileIo.Stat = fileIo.statSync(path);
      let map: Record<string, FxSrcEntry> = this.readFxSrcMap();
      map[key] = { path: path, size: stat.size, ts: Date.now() } as FxSrcEntry;
      // 只留最近 40 条，避免索引无限长
      const keys: string[] = Object.keys(map);
      if (keys.length > 40) {
        keys.sort((a: string, b: string) => (map[a].ts - map[b].ts));
        const kept: Record<string, FxSrcEntry> = {} as Record<string, FxSrcEntry>;
        for (let i = keys.length - 40; i < keys.length; i++) {
          const k: string = keys[i];
          kept[k] = map[k];
        }
        map = kept;
      }
      const out: string = `${this.ctx.filesDir}/${FXSRC_FILE}`;
      const file = fileIo.openSync(out, fileIo.OpenMode.CREATE | fileIo.OpenMode.READ_WRITE
        | fileIo.OpenMode.TRUNC);
      fileIo.writeSync(file.fd, JSON.stringify(map));
      fileIo.closeSync(file);
    } catch (e) {
      const err = e as BusinessError;
      hilog.warn(0x0D00, TAG, `fx src index write failed %{public}s`, err.message);
    }
  }

  private readLastStream(): LastStream | undefined {
    const path: string = `${this.ctx.filesDir}/${LAST_STREAM_FILE}`;
    try {
      if (!fileIo.accessSync(path)) {
        return undefined;
      }
      const raw: string = fileIo.readTextSync(path);
      if (raw.length === 0) {
        return undefined;
      }
      const parsed: LastStream = JSON.parse(raw) as LastStream;
      if (parsed === undefined || parsed === null) {
        return undefined;
      }
      return parsed;
    } catch (e) {
      return undefined;
    }
  }

  /**
   * 冷启时只补「上次那首」的展示信息，不碰播放器：
   * 上次是暂停/被杀时停在那首歌上，卡片、锁屏、状态栏都应该继续显示它，
   * 而不是一句「未在播放」。地址过期（TTL）就不补，避免挂一首早就放不了的旧歌。
   * 注意这里绝不能设音源 —— 设了卡片就会认为「能直接播」，可 EQ 成品还没烘，
   * 点下去先出干声再换源，正是要消掉的那次多余换源。
   */
  private hydrateLastStreamMeta(): void {
    if (this.currentTitle.length > 0) {
      return;
    }
    const data: LastStream | undefined = this.readLastStream();
    if (data === undefined) {
      return;
    }
    const title: string = data.title === undefined ? '' : `${data.title}`;
    const url: string = data.url === undefined ? '' : `${data.url}`;
    if (title.length === 0 || url.length === 0) {
      return;
    }
    const ts: number = data.ts === undefined ? 0 : data.ts;
    if (ts > 0 && Date.now() - ts > LAST_STREAM_TTL_MS) {
      this.diag('last stream meta skipped: stale');
      return;
    }
    const durationMs: number = data.durationMs === undefined ? 0 : data.durationMs;
    this.currentTitle = title;
    this.currentArtist = data.artist === undefined ? '' : `${data.artist}`;
    this.currentAlbum = data.album === undefined ? '' : `${data.album}`;
    this.currentCoverUrl = data.coverUrl === undefined ? '' : `${data.coverUrl}`;
    this.lastKnownDuration = durationMs;
    const posMs: number = data.positionMs === undefined ? 0 : data.positionMs;
    this.restoredDurationMs = durationMs;
    // 上次已经贴到结尾（放完才退出）：位置给 0，跟 tryCardFastStart 的从头播保持一致
    this.restoredPositionMs = durationMs > 0 && posMs > durationMs - 2000 ? 0 : posMs;
    this.session.updateMetadata(this.currentTitle, this.currentArtist, this.currentAlbum, durationMs);
    this.session.setCoverUrl(this.currentCoverUrl);
    this.diag(`last stream meta title=${this.currentTitle} dur=${durationMs}`);
  }

  /**
   * 卡片冷启动点播放：拿上次的地址与进度直接起播。
   * 返回 true 表示已经由原生接住（不再让 Dart 去重载）。
   */
  private tryCardFastStart(): boolean {
    if (this.player.hasSource()) {
      return false;
    }
    const data: LastStream | undefined = this.readLastStream();
    if (data === undefined) {
      return false;
    }
    const url: string = data.url === undefined ? '' : `${data.url}`;
    if (url.length === 0) {
      return false;
    }
    const ts: number = data.ts === undefined ? 0 : data.ts;
    if (ts > 0 && Date.now() - ts > LAST_STREAM_TTL_MS) {
      hilog.info(0x0D00, TAG, 'card fast start skipped: stale address');
      return false;
    }
    const headers: Record<string, string> = data.headers === undefined ? {} : data.headers;
    const cacheKey: string = data.cacheKey === undefined ? '' : `${data.cacheKey}`;
    const durationMs: number = data.durationMs === undefined ? 0 : data.durationMs;
    const wasPlaying: boolean = data.playing === true;
    let startMs: number = data.positionMs === undefined ? 0 : data.positionMs;
    // 上次落盘的进度如果已经贴到结尾（那首歌放完了才被杀/退出），冷启就该从头放，
    // 否则卡片一点就是「刚出声就跳下一首」。
    // 播完那一帧 snapshot 的 duration 会归零，所以「没有时长 + 不在播放 + 有进度」也算放完了。
    if (durationMs > 0 && startMs > durationMs - 2000) {
      startMs = 0;
    } else if (durationMs <= 0 && !wasPlaying && startMs > 0) {
      startMs = 0;
    }
    this.currentTitle = data.title === undefined ? '' : `${data.title}`;
    this.currentArtist = data.artist === undefined ? '' : `${data.artist}`;
    this.currentAlbum = data.album === undefined ? '' : `${data.album}`;
    this.currentCoverUrl = data.coverUrl === undefined ? '' : `${data.coverUrl}`;
    this.liveLyric = '';
    this.lyricShown = '';
    this.session.updateMetadata(this.currentTitle, this.currentArtist, this.currentAlbum, durationMs);
    this.session.setCoverUrl(this.currentCoverUrl);
    if (this.lyricCapsule) {
      this.liveView.onTrack(this.currentTitle, this.currentArtist, true);
    }
    this.srcRaw = url;
    this.srcLocal = this.localPathOf(url);
    this.lastHeaders = headers;
    this.fxCacheKey = cacheKey.length > 0 ? cacheKey : url;
    this.baseRawUrl = url;
    this.baseCacheKey = this.fxCacheKey;
    this.pendingRestSrc = '';
    this.pendingRestDst = '';
    this.eqTriedSeq = -1;
    this.fallbackDrySeq = -1;
    this.bakedPath = '';
    this.fxToken += 1;
    this.trackSeqCur += 1;
    const seq: number = this.trackSeqCur;
    let cached: string = this.cachedBakeFor(this.fxCacheKey);
    let via: string = 'canonical';
    if (cached.length === 0) {
      // 冷启时音效内核还没起来，cachedBakeFor 会被 fxReady 挡住；
      // 先用落盘的 fxstate 算「这套参数」的 canonical 成品（和后台 bake 的 dst 同名，免得二次换源）。
      const predicted: string = this.predictedBakedPath(this.fxCacheKey);
      if (predicted.length > 0) {
        cached = predicted;
        via = 'fxstate';
      }
    }
    if (cached.length === 0) {
      // 最后才退回 last_stream 里的 bakedPath（可能是旧参数渲的，bake 时通常会再校正一次）
      const fxPath: string = data.fxPath === undefined ? '' : `${data.fxPath}`;
      if (fxPath.length > 0 && this.isFxFileFilled(fxPath)) {
        cached = fxPath;
        via = 'last';
      }
    }
    hilog.info(0x0D00, TAG,
      `card fast start seq=${seq} start=${startMs} cached=${cached.length > 0 ? 1 : 0} via=${via} ` +
      `age=${ts > 0 ? Math.round((Date.now() - ts) / 1000) : -1}s`);
    this.diag(`fast start seq=${seq} start=${startMs} cached=${cached.length > 0 ? 1 : 0} via=${via}`);
    this.diag(`fast sig=${this.fx.signature()} ready=${this.fxReady ? 1 : 0} picked=${this.baseName(cached)}`);
    if (cached.length > 0) {
      // 这首以前渲过成品：直接放带音效的版本，又快又不干
      this.bakedPath = cached;
      this.playingPath = cached;
      this.player.load(cached, {}, startMs, true, seq).catch((e: Object) => {
        hilog.warn(0x0D00, TAG, 'card fast start (cached) failed');
      });
    } else {
      // 没成品就别等渲染：先原声出声，头段渲完自动补换一次（用户不用再点一次音效）
      this.player.load(url, headers, startMs, true, seq).then((ok: boolean) => {
        if (ok) {
          this.scheduleBake(true, 1200);
        } else {
          hilog.warn(0x0D00, TAG, 'card fast start: load returned false');
        }
      }).catch((e: Object) => {
        hilog.warn(0x0D00, TAG, 'card fast start (raw) failed');
      });
    }
    // Dart 起来后只接管、不重载：带上 cacheKey 与 seq，让 Dart 能核对是不是同一首
    this.emitCommand(`togglePlayNative:${this.fxCacheKey}:${seq}`);
    return true;
  }

  /** 卡片被点「正在播放」：让 Dart 侧把播放页推上来 */
  private emitOpenNowPlaying(): void {
    const ev: CommandEvent = { type: 'openNowPlaying', command: 'openNowPlaying' };
    this.emit(ev);
  }

  /** 卡片带参拉起 App 时由 EntryAbility 调用 */
  handleCardAction(action: string): void {
    const bridge = this.cardBridge;
    if (bridge !== undefined) {
      bridge.handleCardAction(action);
    }
  }

  requestOpenNowPlaying(): void {
    const bridge = this.cardBridge;
    if (bridge !== undefined) {
      bridge.requestOpenNowPlaying();
    }
  }

  private emitCommand(command: string): void {
    // 冷启动时卡片事件往往早于 Dart 的 eventChannel 订阅（sink 还是空的），
    // 直接 emit 会丢 —— 先排队，等 onListen 再补发。
    if (this.sink === undefined) {
      if (this.pendingCommands.length < 8) {
        this.pendingCommands.push(command);
      }
      hilog.info(0x0D00, TAG, `mediaCommand queued ${command}`);
      return;
    }
    const ev: CommandEvent = { type: 'mediaCommand', command: command };
    this.emit(ev);
  }

  private emit(event: Object): void {
    const s = this.sink;
    if (s !== undefined) {
      s.success(event);
    }
  }

  private onPlayerEvent(event: Object): void {
    this.emit(event);
    const snap = this.player.snapshot();
    this.syncSession(snap);
    // 顺便把「当前地址 + 进度」记下来：卡片冷启动要拿它直接出声（节流 5s，播放态一变立刻写）
    this.saveLastStream();
    // 播完/暂停：把这首先前只渲了头段的成品补齐，下次再放就能直接命中缓存、无感换源
    this.flushPendingRest();
    // 兜底：loadAndPlay 那一刻时长还没报出来（bake 被跳过），等有进度了再排一次后台缓存
    if (this.fxReady && this.fx.isActive() && !this.baking && this.bakedPath.length === 0
      && this.eqTimer < 0 && snap.durationMs > 0 && this.eqTriedSeq !== this.trackSeqCur) {
      this.eqTriedSeq = this.trackSeqCur;
      this.scheduleBake(false, 2500);
    }
  }

  private syncSession(snap: MelunePlaybackSnapshot): void {
    if (snap.playing) {
      this.session.updateState(true, snap.positionMs, snap.durationMs);
    } else {
      this.session.pushPosition(snap.positionMs, snap.durationMs, false);
    }
    // 实况窗的「播放中 / 已暂停」辅助区和按钮文字都跟这里走
    if (this.lyricCapsule) {
      // 先兜底对一次歌名：冷启恢复、迷你条续播、卡片点播放都不走 loadAndPlay，
      // 不在这里补，胶囊会一直停在更早那首歌上（串台）
      if (this.currentTitle.length > 0) {
        this.liveView.ensureTrack(this.currentTitle, this.currentArtist);
      }
      this.liveView.onPlayState(snap.playing);
    }
    this.syncLyricTick(snap.playing);
  }

  /** 播起来开表、停下去表——不能常驻，否则后台白耗电 */
  private syncLyricTick(playing: boolean): void {
    if (playing) {
      if (this.lyricTick !== -1) {
        return;
      }
      // 250ms 跟播放器的 position tick 同频：500ms 会让锁屏那句平均晚半拍，
      // 用户体感就是「歌词跟进度不同步」。
      this.lyricTick = setInterval(() => {
        this.pickLyricLine();
      }, 250);
      return;
    }
    if (this.lyricTick !== -1) {
      clearInterval(this.lyricTick);
      this.lyricTick = -1;
    }
  }

  private cacheLyricTimeline(lines: Array<Object>, offsetMs: number): void {
    this.lyricStarts = [];
    this.lyricTexts = [];
    this.lyricOffsetMs = offsetMs;
    this.lyricShown = '';
    for (let i = 0; i < lines.length; i++) {
      const raw: Object = lines[i];
      if (!(raw instanceof Map)) {
        continue;
      }
      const item = raw as Map<Object, Object>;
      const t: Object | undefined = item.get('text');
      if (t === undefined || t === null) {
        continue;
      }
      const text: string = `${t}`.trim();
      if (text.length === 0) {
        continue;
      }
      const s: Object | undefined = item.get('startMs');
      const startMs: number = typeof s === 'number' ? (s as number) : 0;
      this.lyricStarts.push(startMs);
      this.lyricTexts.push(text);
    }
  }

  /** 按播放进度取当前句（时间轴里的 startMs 是「音频时间」，要减 offset） */
  private pickLyricLine(): void {
    if (this.lyricTexts.length === 0) {
      return;
    }
    const snap: MelunePlaybackSnapshot = this.player.snapshot();
    const pos: number = snap.positionMs;
    let text: string = '';
    for (let i = 0; i < this.lyricStarts.length; i++) {
      const at: number = this.lyricStarts[i] - this.lyricOffsetMs;
      if (at <= pos) {
        text = this.lyricTexts[i];
      } else {
        break;
      }
    }
    if (text === this.lyricShown) {
      return;
    }
    this.lyricShown = text;
    if (text.length === 0) {
      return;
    }
    this.liveLyric = text;
    hilog.info(0x0D00, TAG, `lyric line ${text}`);
    this.session.setLyricLine(text);
    if (this.lyricCapsule) {
      this.liveView.onLyric(text);
    }
  }

  private strArg(call: MethodCall, key: string, fallback: string): string {
    const v: ESObject = call.argument(key);
    if (v === null || v === undefined) {
      return fallback;
    }
    return `${v}`;
  }

  private numArg(call: MethodCall, key: string, fallback: number): number {
    const v: ESObject = call.argument(key);
    if (typeof v === 'number') {
      return v as number;
    }
    return fallback;
  }

  private boolArg(call: MethodCall, key: string, fallback: boolean): boolean {
    const v: ESObject = call.argument(key);
    if (typeof v === 'boolean') {
      return v as boolean;
    }
    return fallback;
  }

  private headerRecord(call: MethodCall): Record<string, string> {
    const out: Record<string, string> = {};
    const raw: ESObject = call.argument('headers');
    if (raw instanceof Map) {
      (raw as Map<Object, Object>).forEach((value: Object, key: Object) => {
        out[`${key}`] = `${value}`;
      });
    }
    return out;
  }

  private readMetadata(call: MethodCall): void {
    const meta: ESObject = call.argument('metadata');
    if (meta instanceof Map) {
      const m = meta as Map<Object, Object>;
      const t = m.get('title');
      const a = m.get('artist');
      const al = m.get('album');
      this.currentTitle = t === undefined || t === null ? '' : `${t}`;
      this.currentArtist = a === undefined || a === null ? '' : `${a}`;
      this.currentAlbum = al === undefined || al === null ? '' : `${al}`;
      const cov = m.get('coverUrl');
      this.currentCoverUrl = cov === undefined || cov === null ? '' : `${cov}`;
      const d = m.get('durationMs');
      const durationMs = typeof d === 'number' ? (d as number) : 0;
      if (durationMs > 0) {
        // 交给头段渲染撑满整首：解封装器对部分酷狗 FLAC 给不出时长，
        // 拿不到就会退回「整首处理」（实测 2.8s 白等），有 Dart 给的时长就不会。
        this.trackDurationMs = durationMs;
      }
      this.session.updateMetadata(this.currentTitle, this.currentArtist, this.currentAlbum, durationMs);
      // 锁屏/播控中心的封面也走会话：这里把封面地址交给它，解码成 PixelMap 再推
      this.session.setCoverUrl(this.currentCoverUrl);
      // 实况窗：切歌即重建卡片/胶囊内容（歌名 + 歌手兜底），已在播就沿用播放态
      if (this.lyricCapsule) {
        this.liveView.onTrack(this.currentTitle, this.currentArtist, this.player.isPlaying());
      }
      // 换歌：上一首的歌词行和当前句都作废，等新的时间轴到来
      this.lyricShown = '';
      this.liveLyric = '';
    }
  }

  /** 真正放歌：Dart 已经把可播地址换好了，这里只负责喂给 AVPlayer。 */
  private loadAndPlay(call: MethodCall, result: MethodResult): void {
    const url = this.strArg(call, 'url', '');
    if (url.length === 0) {
      result.success(false);
      return;
    }
    const startPositionMs = this.numArg(call, 'startPositionMs', 0);
    const autoPlay = this.boolArg(call, 'autoPlay', true);
    const trackSeq = this.numArg(call, 'trackSeq', 0);
    // Dart 给的稳定缓存身份（酷狗是 kg_<hash>）。播放地址里带时间戳/签名，每次取址都不一样，
    // 拿 URL 当缓存键等于永不命中，切歌就必然重渲 —— 有 cacheKey 就优先用它。
    const cacheKeyArg = this.strArg(call, 'cacheKey', '');
    this.fxCacheKey = cacheKeyArg.length > 0 ? cacheKeyArg : url;
    this.readMetadata(call);
    // 真音源进来了：冷启补的那份「上次那首」展示位置交还给播放器快照
    this.restoredPositionMs = 0;
    this.restoredDurationMs = 0;
    const headers = this.headerRecord(call);
    // 换歌：上一首的渲染任务作废，成品缓存留着（同一首再放就能直接用）
    this.trackSeqCur = trackSeq;
    this.srcRaw = url;
    this.srcLocal = this.localPathOf(url);
    this.lastHeaders = this.headerRecord(call);
    // 记住「原声」的地址与缓存身份：变轨后要能一字不差地还原回来
    this.baseRawUrl = url;
    this.baseCacheKey = this.fxCacheKey;
    this.pendingRestSrc = '';
    this.pendingRestDst = '';
    this.eqTriedSeq = -1;
    this.fallbackDrySeq = -1;
    this.fxToken += 1;
    // 无感过渡的关键：命中成品缓存就直接放处理版，压根不换源
    const cached = this.cachedBakeFor(this.fxCacheKey);
    const fxOn = this.fxReady && this.fx.isActive();
    hilog.info(0x0D00, TAG,
      `loadAndPlay seq=${trackSeq} url=${url.substring(0, 72)} start=${startPositionMs} auto=${autoPlay} ` +
      `eq=${fxOn ? 1 : 0} cached=${cached.length > 0 ? 1 : 0}`);
    if (cached.length > 0) {
      this.bakedPath = cached;
      this.playingPath = cached;
      this.player.load(cached, {}, startPositionMs, autoPlay, trackSeq)
        .then((ok: boolean) => {
          result.success(ok);
        })
        .catch((e: Object) => {
          hilog.error(0x0D00, TAG, 'loadAndPlay (cached) threw');
          result.success(false);
        });
      return;
    }
    // 上一首播放期间已经把这首的源下好、头段烘好：直接以成品起播，
    // 既不「先干声再换源」，也不用现场等 300~1700ms 的头段渲染。
    const pref = this.prefetchFor(this.fxCacheKey, startPositionMs);
    if (fxOn && pref !== undefined) {
      this.bakedPath = pref.dst;
      this.playingPath = pref.dst;
      this.pendingRestSrc = pref.src;
      this.pendingRestDst = pref.dst;
      this.diag(`fast start via=prefetch dst=${this.baseName(pref.dst)}`);
      // 预热的只有头段：起播稳下来就把整首补齐，否则下次冷启点卡还是一样得重烘
      this.flushPendingRest(2500);
      this.player.load(pref.dst, {}, startPositionMs, autoPlay, trackSeq)
        .then((ok: boolean) => {
          result.success(ok);
        })
        .catch((e: Object) => {
          hilog.error(0x0D00, TAG, 'loadAndPlay (prefetch) threw');
          result.success(false);
        });
      return;
    }
    this.bakedPath = '';
    this.playingPath = '';
    if (fxOn) {
      // 音效开着但这一首还没成品：起播前先把头段渲出来，直接「以成品起播」（全程只 load 一次）。
      // 之前是「先播原声、后台渲、不换源」，代价就是切歌后音效听着失效、必须手动再选一次音效 ——
      // 现在把这几百毫秒挪到起播前（用户看到的是加载中），播放过程中依旧一次都不换源。
      this.prebakeThenPlay(url, headers, startPositionMs, autoPlay, trackSeq, result);
      return;
    }
    this.player.load(url, headers, startPositionMs, autoPlay, trackSeq)
      .then((ok: boolean) => {
        result.success(ok);
      })
      .catch((e: Object) => {
        hilog.error(0x0D00, TAG, 'loadAndPlay threw');
        result.success(false);
      });
  }

  /**
   * 起播前先渲头段（音效开着且这首没有成品时走这里）。
   * 成功 → 以成品起播，一次 load 搞定；失败/超时 → 退回原声起播 + 后台渲（绝不卡住起播）。
   */
  private async prebakeThenPlay(url: string, headers: Record<string, string>, startPositionMs: number,
    autoPlay: boolean, trackSeq: number, result: MethodResult): Promise<void> {
    const token = this.fxToken;
    const dst = this.fx.cachePath(this.fx.cacheNameFor(this.fxCacheKey));
    const startedAt = Date.now();
    let src = this.srcLocal;
    this.baking = true;
    try {
      if (src.length === 0) {
        src = await this.ensureFxSrc(url);
      }
      if (src.length === 0) {
        throw new Error('source not localizable');
      }
      const res: BakeOutcome = await this.fx.bakeHeadFor(src, dst, startPositionMs, 45000, this.trackDurationMs);
      if (token !== this.fxToken) {
        result.success(false);
        return;
      }
      if (!res.ok) {
        throw new Error(res.error);
      }
      const headMs = res.sampleRate > 0 ? Math.round((res.toFrame - res.fromFrame) / res.sampleRate * 1000) : 0;
      hilog.info(0x0D00, TAG,
        `eq prebake ${Date.now() - startedAt}ms head=${headMs}ms seq=${trackSeq} -> play baked`);
      this.bakedPath = dst;
      this.playingPath = dst;
      this.pendingRestSrc = src;
      this.pendingRestDst = dst;
      const ok = await this.player.load(dst, {}, startPositionMs, autoPlay, trackSeq);
      result.success(ok);
      this.emitEqState(true, false, '');
      // 起播稳下来就把整首补齐（只写缓存不换源），下次冷启/再放直接命中成品
      if (ok) {
        this.flushPendingRest(2500);
      }
    } catch (e) {
      const err = e as BusinessError;
      hilog.warn(0x0D00, TAG, `eq prebake failed, fallback raw %{public}s`, `${err.message}`);
      if (token !== this.fxToken) {
        result.success(false);
        return;
      }
      this.fx.removeQuiet(dst);
      this.bakedPath = '';
      this.playingPath = '';
      this.player.load(url, headers, startPositionMs, autoPlay, trackSeq)
        .then((ok: boolean) => {
          result.success(ok);
          // 退回原声也别放弃：流稳住后再渲头段进缓存，下次这首就能直接以成品起播
          if (ok) {
            // 这一首现在是「干的」：渲完头段就自动补换一次，别让音效一直失效到用户手动重选
            this.fallbackDrySeq = trackSeq;
            this.scheduleBake(false, 4000);
          }
        })
        .catch((e2: Object) => {
          hilog.error(0x0D00, TAG, 'loadAndPlay (fallback) threw');
          result.success(false);
        });
    } finally {
      this.baking = false;
    }
  }

  /** 本地可直接解码的路径（file:// 或绝对路径）才留下，网络地址要另外落盘 */
  private localPathOf(url: string): string {
    if (url.startsWith('file://')) {
      return url.substring(7);
    }
    if (url.startsWith('/')) {
      return url;
    }
    return '';
  }

  /** 成品文件是否整首渲完（只看文件与 .full 戳，不依赖音效内核是否已初始化） */
  private isFxFileFilled(path: string): boolean {
    if (path.length === 0) {
      return false;
    }
    try {
      if (!fileIo.accessSync(path)) {
        return false;
      }
      return fileIo.accessSync(`${path}.full`);
    } catch (e) {
      return false;
    }
  }

  /**
   * 后台烘培（下一首预热 / 整曲补齐）值不值得干：低电又没充电就先省电，
   * 播放本身不受影响，等用户回到主界面或充上电，下一次推 upcoming 会重新排上。
   */
  private powerOkForBake(): boolean {
    try {
      const soc: number = batteryInfo.batterySOC;
      if (soc < 0) {
        return true;
      }
      const status: number = batteryInfo.chargingStatus;
      // ChargingStatus: 0 NONE / 1 ENABLE / 2 DISABLE / 3 FULL（这个 SDK 没导出枚举，只能比数字）
      const charging: boolean = status === 1 || status === 3;
      return charging || soc >= 20;
    } catch (e) {
      return true;
    }
  }

  /** 同一首歌 + 同一套参数是否已有完整成品（有就直接拿起播，不用换源） */
  private cachedBakeFor(cacheKey: string): string {
    if (!this.fxReady || cacheKey.length === 0 || !this.fx.isActive()) {
      return '';
    }
    try {
      const path = this.fx.cachePath(this.fx.cacheNameFor(cacheKey));
      return this.fx.isFilled(path) ? path : '';
    } catch (e) {
      return '';
    }
  }

  /** 读 syncUpcomingTracks 送来的 entries（Flutter 侧传 List<Map>，到这边是 Array of Map） */
  private parseUpcoming(call: MethodCall): UpcomingTrack[] {
    const out: UpcomingTrack[] = [];
    const raw: ESObject = call.argument('entries');
    if (!(raw instanceof Array)) {
      return out;
    }
    const list = raw as Array<Object>;
    for (let i = 0; i < list.length; i++) {
      const item = list[i];
      if (!(item instanceof Map)) {
        continue;
      }
      const m = item as Map<Object, Object>;
      const urlValue: Object | undefined = m.get('url');
      const url = urlValue === undefined || urlValue === null ? '' : `${urlValue}`;
      if (url.length === 0) {
        continue;
      }
      const keyValue: Object | undefined = m.get('cacheKey');
      const cacheKey = keyValue === undefined || keyValue === null ? '' : `${keyValue}`;
      const headers: Record<string, string> = {};
      const h = m.get('headers');
      if (h instanceof Map) {
        (h as Map<Object, Object>).forEach((value: Object, key: Object) => {
          headers[`${key}`] = `${value}`;
        });
      }
      let durationMs = 0;
      const meta = m.get('metadata');
      if (meta instanceof Map) {
        const d = (meta as Map<Object, Object>).get('durationMs');
        if (typeof d === 'number') {
          durationMs = d as number;
        }
      }
      out.push({ url: url, cacheKey: cacheKey, headers: headers, durationMs: durationMs } as UpcomingTrack);
      if (out.length >= 2) {
        break;
      }
    }
    return out;
  }

  private schedulePrefetch(delayMs: number): void {
    setTimeout(() => {
      this.runPrefetch().catch((e: Object) => {
        hilog.warn(0x0D00, TAG, 'prefetch threw');
      });
    }, delayMs);
  }

  /**
   * 下一首（以及第二首）预热：把本地源下好、头段（前 45s）先烘到成品缓存里。
   * 全程只写缓存和索引表，不碰当前播放的 srcLocal / fxCacheKey / bakedPath。
   * 两首串行做：先保证真正的下一首就位，再做后面那首——连点两次「下一首」也能立刻出声。
   */
  private async runPrefetch(): Promise<void> {
    if (this.prefetchingUpcoming || !this.fxReady || !this.fx.isActive() || this.upcoming.length === 0) {
      return;
    }
    if (!this.powerOkForBake()) {
      this.diag('prefetch skip power');
      return;
    }
    this.prefetchingUpcoming = true;
    try {
      for (let i = 0; i < this.upcoming.length; i++) {
        const item: UpcomingTrack = this.upcoming[i];
        if (item.cacheKey.length === 0 || item.cacheKey === this.fxCacheKey) {
          continue;
        }
        if (this.findPrepared(item.cacheKey) !== undefined) {
          continue;
        }
        if (this.prepared.length >= 2) {
          // 只留两首：切了歌之后旧的就没用了
          this.prepared.splice(0, this.prepared.length - 1);
        }
        await this.prefetchOne(item);
      }
    } finally {
      this.prefetchingUpcoming = false;
    }
  }

  /** 预热单首：最多试两次（第一次多是网络/CDN 抖动），成功或判定不用再试就返回 */
  private async prefetchOne(item: UpcomingTrack): Promise<void> {
    const token = this.fxToken;
    for (let attempt = 0; attempt < 2; attempt++) {
      if (attempt > 0) {
        if (!this.powerOkForBake() || token !== this.fxToken) {
          return;
        }
        await new Promise<void>((resolve: () => void) => {
          setTimeout(resolve, 1200);
        });
      }
      const done: boolean = await this.prefetchAttempt(item, token);
      if (done) {
        return;
      }
    }
  }

  /** 一次预热尝试：源（优先复用索引）→ 45s 头段成品；返回 true = 不用再试 */
  private async prefetchAttempt(item: UpcomingTrack, token: number): Promise<boolean> {
    let dst = '';
    try {
      dst = this.fx.cachePath(this.fx.cacheNameFor(item.cacheKey));
      if (this.fx.isFilled(dst)) {
        this.prepared.push({ key: item.cacheKey, dst: dst, src: this.findCachedFxSrc(item.cacheKey) } as PreparedBake);
        this.diag(`prefetch hit filled ${this.baseName(dst)}`);
        return true;
      }
    } catch (e) {
      return true;
    }
    const startedAt = Date.now();
    try {
      // 源优先复用索引里已经下过的（同一首再切回来就不用重下 25MB）
      let src = this.findCachedFxSrc(item.cacheKey);
      if (src.length === 0) {
        this.diag(`prefetch src download ${item.cacheKey}`);
        src = await this.fx.ensureLocalFile(item.url, item.headers);
      }
      if (src.length === 0) {
        throw new Error('source not localizable');
      }
      if (token !== this.fxToken) {
        return true;
      }
      this.rememberFxSrc(item.cacheKey, src);
      const res: BakeOutcome = await this.fx.bakeHeadFor(src, dst, 0, 45000, item.durationMs);
      if (token !== this.fxToken) {
        return true;
      }
      if (!res.ok) {
        throw new Error(res.error);
      }
      this.prepared.push({ key: item.cacheKey, dst: dst, src: src } as PreparedBake);
      this.diag(`prefetch ok ${Date.now() - startedAt}ms key=${item.cacheKey} dst=${this.baseName(dst)} n=${this.prepared.length}`);
      return true;
    } catch (e) {
      const err = e as BusinessError;
      this.diag(`prefetch failed ${item.cacheKey} code=${err.code} ${err.message}`);
      this.fx.removeQuiet(dst);
      // 下不下来的最常见原因是直链过期（不是网络抖动），本地重试同一个 URL 没意义，
      // 让 Dart 重新取一次址再推 upcoming，下一次预热才有活路。
      // 真发出去就不用本地再试了：Dart 那边 3s 后会带新地址重推，重新排一轮预热。
      return this.askUpcomingRefresh(item.cacheKey);
    }
  }

  /** 求 Dart 重新取址：同一首 20s 内只求一次，避免坏源把通道刷爆；返回 true = 这次真发出去了 */
  private askUpcomingRefresh(cacheKey: string): boolean {
    const now = Date.now();
    if (cacheKey === this.staleAskedKey && now - this.staleAskedAt < 20000) {
      return false;
    }
    this.staleAskedKey = cacheKey;
    this.staleAskedAt = now;
    try {
      const channel = this.methodChannel;
      if (channel === undefined) {
        return false;
      }
      this.diag(`prefetch stale ask key=${cacheKey}`);
      channel.invokeMethod('upcomingStale', { 'cacheKey': cacheKey });
      return true;
    } catch (e) {
      hilog.warn(0x0D00, TAG, 'upcomingStale threw');
      return false;
    }
  }

  private findPrepared(cacheKey: string): PreparedBake | undefined {
    for (let i = 0; i < this.prepared.length; i++) {
      if (this.prepared[i].key === cacheKey) {
        return this.prepared[i];
      }
    }
    return undefined;
  }

  /**
   * 切歌时能不能直接用预热的成品：cacheKey 对上、算出来的成品名也必须是同一个文件
   * （用户中途改了音效参数 → 名字变了 → 这里自然落空，退回现场渲染）。
   * 头段是从 0 开始烘的，所以只允许「从头起播」用。命中后从表里摘掉，不重复用。
   */
  private prefetchFor(cacheKey: string, startPositionMs: number): PreparedBake | undefined {
    if (startPositionMs > 800) {
      return undefined;
    }
    const hit = this.findPrepared(cacheKey);
    if (hit === undefined) {
      return undefined;
    }
    try {
      const canonical = this.fx.cachePath(this.fx.cacheNameFor(cacheKey));
      if (canonical !== hit.dst) {
        return undefined;
      }
      fileIo.accessSync(hit.dst);
    } catch (e) {
      return undefined;
    }
    this.prepared = this.prepared.filter((p: PreparedBake) => p.key !== cacheKey);
    return hit;
  }

  /**
   * 冷启（fx.init() 还没跑完）时用：从落盘的 fxstate 推出「当前参数签名」，
   * 算出这套参数对应的 canonical 成品名，文件齐就返回。
   *
   * 为什么需要它：卡片冷启比音效内核就绪更早，cachedBakeFor 会被 fxReady 挡住，
   * 老代码只能退回 last_stream 里记的上一个 bakedPath——那可能是「另一套参数」渲出来的文件，
   * 于是后台 bake 又算出一个 canonical dst（same=0），起播 0.6~0.8s 后又换一次源。
   * 这里提前对齐成同一个文件，bake 时 same=1，就不会多换一次。
   */
  private predictedBakedPath(cacheKey: string): string {
    if (cacheKey.length === 0) {
      return '';
    }
    try {
      const raw: string = fileIo.readTextSync(`${this.ctx.filesDir}/${FXSTATE_FILE}`);
      if (raw.length === 0) {
        return '';
      }
      const data: FxStateFile = JSON.parse(raw) as FxStateFile;
      if (data === undefined || data === null) {
        return '';
      }
      const bands: number[] = data.bands === undefined ? [] : data.bands;
      const wet: number = data.wet === undefined ? 1 : data.wet;
      let irPath: string = data.path === undefined ? '' : `${data.path}`;
      if (irPath.length > 0) {
        // 和 restoreFxState 保持一致：脉冲文件没了就当没开空间音效
        let exists: boolean = false;
        try {
          exists = fileIo.accessSync(irPath);
        } catch (e) {
          exists = false;
        }
        if (!exists) {
          irPath = '';
        }
      }
      if (bands.length === 0 && irPath.length === 0) {
        // 干声（没开音效）不需要成品，走原声更省事
        return '';
      }
      const sig: string = `${bands.join(',')}|${irPath}|${Math.round(wet * 100)}`;
      const path: string = this.fx.cachePath(this.fx.nameWithSig(cacheKey, sig));
      return this.fx.isFilled(path) ? path : '';
    } catch (e) {
      return '';
    }
  }

  /**
   * 后台渲成品。
   * allowSwap=false（切歌场景）：只写缓存、绝不重建播放器 —— 否则就是「每切一首先顿一下」。
   * allowSwap=true（用户主动改参数）：渲完头段换一次源，让当前这首立刻听得到。
   */
  private scheduleBake(allowSwap: boolean, delayMs: number): void {
    const token = this.fxToken;
    if (this.eqTimer >= 0) {
      // 已经排了一次「渲完换源」（用户刚调了音效/空间音效），别让后台补渲把它顶掉：
      // 否则换了参数却听不到效果，用户只能再点一次。
      if (!allowSwap && this.eqPendingSwap) {
        hilog.info(0x0D00, TAG, 'eq bake keep pending swap, skip background bake');
        return;
      }
      clearTimeout(this.eqTimer);
      this.eqTimer = -1;
    }
    this.eqPendingSwap = allowSwap;
    this.eqTimer = setTimeout(() => {
      this.eqTimer = -1;
      this.eqPendingSwap = false;
      if (token !== this.fxToken) {
        hilog.info(0x0D00, TAG, `eq bake dropped stale token=${token} cur=${this.fxToken}`);
        return;
      }
      this.bakeCurrent(allowSwap);
    }, delayMs);
    hilog.info(0x0D00, TAG, `eq bake scheduled swap=${allowSwap ? 1 : 0} in=${delayMs}ms token=${token}`);
  }

  private async bakeCurrent(allowSwap: boolean): Promise<void> {
    hilog.info(0x0D00, TAG, `eq bake enter swap=${allowSwap ? 1 : 0} token=${this.fxToken}`);
    this.diag(`bake enter swap=${allowSwap ? 1 : 0}`);
    if (this.baking || !this.fxReady || this.srcRaw.length === 0) {
      hilog.info(0x0D00, TAG,
        `eq bake skip busy=${this.baking ? 1 : 0} ready=${this.fxReady ? 1 : 0} src=${this.srcRaw.length}`);
      return;
    }
    if (!this.fx.isActive()) {
      await this.revertToOriginal();
      return;
    }
    const snap: MelunePlaybackSnapshot = this.player.snapshot();
    if (snap.durationMs <= 0) {
      // 还没进入可播状态，等下一次 timeUpdate 再试
      hilog.info(0x0D00, TAG, `eq bake skip: duration not ready pos=${snap.positionMs}`);
      return;
    }
    const dst = this.fx.cachePath(this.fx.cacheNameFor(this.fxCacheKey));
    // 「现在放的就是这个成品」就先归零：不管它是整首成品还是刚渲的头段，
    // 都不该为了同一套参数再渲一遍、再换一次源（冷启卡片就是踩的这条）。
    const sameNow: boolean = this.bakedPath === dst || this.player.sourceUrl() === dst;
    if (sameNow) {
      this.diag(`bake skip same ${this.baseName(dst)}`);
      this.bakedPath = dst;
      this.pendingRestDst = this.fx.isFilled(dst) ? '' : dst;
      return;
    }
    if (this.fx.isFilled(dst)) {
      this.diag(`bake dst filled swap=${allowSwap ? 1 : 0} ` +
        `sig=${this.fx.signature()} baked=${this.baseName(this.bakedPath)} ` +
        `dst=${this.baseName(dst)}`);
      if (allowSwap) {
        await this.swapTo(dst, snap.positionMs, 'cached');
      }
      return;
    }
    const token = this.fxToken;
    this.baking = true;
    const startedAt = Date.now();
    let src = this.srcLocal;
    try {
      if (src.length === 0) {
        src = await this.ensureFxSrc(this.srcRaw);
      }
      if (src.length === 0) {
        hilog.warn(0x0D00, TAG, 'eq: source not localizable');
        return;
      }
      // 45 秒头段足够盖住整首补齐的等待（三分钟的歌实测 20~40 秒补完）
      const res: BakeOutcome = await this.fx.bakeHeadFor(src, dst, snap.positionMs, 45000, snap.durationMs);
      if (token !== this.fxToken) {
        return;
      }
      if (!res.ok) {
        hilog.warn(0x0D00, TAG, `eq head failed ${res.error}`);
        this.fx.removeQuiet(dst);
        this.eqNotice = res.error;
        this.emitEqState(false, false, res.error);
        return;
      }
      const headMs = res.sampleRate > 0 ? Math.round((res.toFrame - res.fromFrame) / res.sampleRate * 1000) : 0;
      hilog.info(0x0D00, TAG,
        `eq head ok ${Date.now() - startedAt}ms head=${headMs}ms frames=[${res.fromFrame},${res.toFrame})/${res.totalFrames} swap=${allowSwap ? 1 : 0}`);
      this.diag(`head ok ${Date.now() - startedAt}ms head=${headMs}ms`);
      // 整首留给「不打扰播放」的时候补：正在放歌时不跑重活，免得抢 CPU 又卡一下
      this.pendingRestSrc = src;
      this.pendingRestDst = dst;
      this.emitEqState(allowSwap, !allowSwap, '');
      if (allowSwap) {
        await this.swapTo(dst, snap.positionMs, 'head');
      }
      if (!allowSwap && this.fallbackDrySeq === this.trackSeqCur && this.bakedPath.length === 0) {
        // 起播时头段没来得及渲、这一首正放着原声：这里补换一次，让音效自动接上（只补一次）
        this.fallbackDrySeq = -1;
        const snapNow: MelunePlaybackSnapshot = this.player.snapshot();
        await this.swapTo(dst, snapNow.positionMs, 'head-fallback');
      }
      // 整首立刻排队补：晚 2.5s 动手，等这次换源/起播彻底稳下来，别跟解码抢第一秒
      this.flushPendingRest(2500);
    } catch (e) {
      const err = e as BusinessError;
      hilog.error(0x0D00, TAG, 'eq bake threw %{public}s', `${err.code}`);
      this.fx.removeQuiet(dst);
    } finally {
      this.baking = false;
    }
  }

  /** 换成成品文件：位置对齐着换，只用于用户主动改参数/命中缓存这两种场合 */
  private async swapTo(dst: string, positionMs: number, why: string): Promise<void> {
    const previous = this.bakedPath;
    this.bakedPath = dst;
    this.playingPath = dst;
    try {
      await this.player.load(dst, {}, positionMs, true, this.trackSeqCur);
      if (previous.length > 0 && previous !== dst) {
        this.fx.removeQuiet(previous);
      }
      hilog.info(0x0D00, TAG, `eq swap -> ${why} pos=${positionMs}`);
      this.diag(`swap -> ${why} pos=${positionMs}`);
    } catch (e) {
      const err = e as BusinessError;
      hilog.error(0x0D00, TAG, `eq swap failed ${err.code}`);
      this.diag(`swap failed ${err.code}`);
      this.bakedPath = previous;
      this.playingPath = previous;
    }
  }

  /**
   * 补齐整首（只写缓存文件，不换源）。
   * 以前只在暂停/播完才补，结果「暂停一下就退出」根本等不到整曲渲完，
   * 下次冷启点卡只能重烘头段，又变成先干声 1s 再换源。
   * 现在改成分两档：暂停/播完立刻补；正在播也补，但要等换源稳定（`restDelayMs`）后再动手 ——
   * 实测整曲渲染只吃几秒 CPU（45s 头段 267~1016ms），比一次 0.8s 干声换源划算得多。
   */
  private flushPendingRest(restDelayMs: number = 0): void {
    if (this.pendingRestSrc.length === 0 || this.pendingRestDst.length === 0) {
      return;
    }
    if (this.baking || !this.fxReady) {
      return;
    }
    if (!this.powerOkForBake()) {
      this.diag('rest skip power');
      return;
    }
    if (restDelayMs > 0) {
      setTimeout(() => {
        this.flushPendingRest();
      }, restDelayMs);
      return;
    }
    const src = this.pendingRestSrc;
    const dst = this.pendingRestDst;
    this.pendingRestSrc = '';
    this.pendingRestDst = '';
    const token = this.fxToken;
    this.baking = true;
    this.fx.renderRest(src, dst).then((res: FxResult) => {
      if (token === this.fxToken && res.ok) {
        this.fx.markFilled(dst);
        hilog.info(0x0D00, TAG, `eq rest done -> cache filled ${dst}`);
        this.fx.pruneCacheToLimit(EQ_CACHE_LIMIT_BYTES);
      }
      this.baking = false;
    }).catch((e: Object) => {
      hilog.warn(0x0D00, TAG, 'eq rest failed');
      this.baking = false;
    });
  }

  /** 关掉均衡器：回原声，从当前进度接着放 */
  private async revertToOriginal(): Promise<void> {
    const previous = this.bakedPath;
    const raw = this.srcRaw;
    if (raw.length === 0) {
      return;
    }
    if (previous.length === 0 && this.bakedPath.length === 0 && this.srcLocal.length > 0) {
      return;
    }
    this.bakedPath = '';
    this.pendingRestSrc = '';
    this.pendingRestDst = '';
    const snap: MelunePlaybackSnapshot = this.player.snapshot();
    try {
      await this.player.load(raw, {}, snap.positionMs, this.player.isPlaying(), this.trackSeqCur);
      if (previous.length > 0) {
        this.fx.removeQuiet(previous);
      }
      hilog.info(0x0D00, TAG, 'eq off -> back to original');
      this.emitEqState(false, false, '');
    } catch (e) {
      const err = e as BusinessError;
      hilog.error(0x0D00, TAG, 'eq revert failed %{public}s', `${err.code}`);
    }
  }

  /**
   * 歌曲音效变轨：Dart 已经把这版音效的音源地址换好了（酷狗 magic_acappella 等），
   * 这里就着当前进度原地换源，换完再按 audioTrackIndex 选轨（0 伴奏 / 1 人声）。
   * 变轨后缓存身份改成 `<原曲 key>#<variant>`，避免和原声成品互相顶掉。
   */
  private async swapVariantStream(call: MethodCall, result: MethodResult): Promise<void> {
    const url = this.strArg(call, 'url', '');
    const variantId = this.strArg(call, 'variantId', '');
    const audioIndex = this.numArg(call, 'audioTrackIndex', -1);
    if (url.length === 0) {
      result.success(this.failReply('这个音效暂时拿不到音源'));
      return;
    }
    if (this.baseRawUrl.length === 0) {
      this.baseRawUrl = this.srcRaw;
    }
    if (this.baseCacheKey.length === 0) {
      this.baseCacheKey = this.fxCacheKey;
    }
    const snap: MelunePlaybackSnapshot = this.player.snapshot();
    const playing = this.player.isPlaying();
    // 变轨是另一路音源，原曲的成品不能再顶着播，任务序号也推进一格作废旧渲染
    this.fxToken += 1;
    this.pendingRestSrc = '';
    this.pendingRestDst = '';
    this.eqTriedSeq = -1;
    this.fallbackDrySeq = -1;
    const previousBaked = this.bakedPath;
    this.bakedPath = '';
    this.srcRaw = url;
    this.srcLocal = this.localPathOf(url);
    this.fxCacheKey = this.baseCacheKey.length > 0 ? `${this.baseCacheKey}#${variantId}` : variantId;
    hilog.info(0x0D00, TAG,
      `variant swap id=${variantId} track=${audioIndex} pos=${snap.positionMs} play=${playing ? 1 : 0}`);
    try {
      const ok = await this.player.load(url, this.lastHeaders, snap.positionMs, playing, this.trackSeqCur);
      if (!ok) {
        result.success(this.failReply('这个音效的音源播不了，已保留原声'));
        return;
      }
      if (audioIndex >= 0) {
        const picked = await this.player.selectAudioTrack(audioIndex);
        if (!picked) {
          hilog.warn(0x0D00, TAG, `variant track ${audioIndex} not found, keep default`);
        }
      }
      // 变轨前的原声成品留着（同一首恢复原声时还能直接吃缓存）
      if (previousBaked.length > 0) {
        hilog.info(0x0D00, TAG, 'variant swap keep baked cache for restore');
      }
      const res = new Map<string, Object>();
      res.set('ok', true);
      res.set('error', '');
      result.success(res);
    } catch (e) {
      const err = e as BusinessError;
      hilog.error(0x0D00, TAG, `variant swap failed ${err.code}`);
      result.success(this.failReply('这个音效的音源播不了，已保留原声'));
    }
  }

  /** 音效切回「原声」：回到上一首原始地址（或它的成品）同进度续播 */
  private async restoreVariantStream(call: MethodCall, result: MethodResult): Promise<void> {
    const raw = this.baseRawUrl.length > 0 ? this.baseRawUrl : this.srcRaw;
    if (raw.length === 0) {
      result.success(false);
      return;
    }
    const snap: MelunePlaybackSnapshot = this.player.snapshot();
    const playing = this.player.isPlaying();
    this.fxToken += 1;
    this.pendingRestSrc = '';
    this.pendingRestDst = '';
    this.eqTriedSeq = -1;
    this.fallbackDrySeq = -1;
    this.bakedPath = '';
    this.srcRaw = raw;
    this.srcLocal = this.localPathOf(raw);
    this.fxCacheKey = this.baseCacheKey.length > 0 ? this.baseCacheKey : raw;
    const cached = this.cachedBakeFor(this.fxCacheKey);
    const target = cached.length > 0 ? cached : raw;
    try {
      const ok = await this.player.load(target, this.lastHeaders, snap.positionMs, playing, this.trackSeqCur);
      if (ok && cached.length > 0) {
        this.bakedPath = cached;
      }
      hilog.info(0x0D00, TAG, `variant restore pos=${snap.positionMs} baked=${cached.length > 0 ? 1 : 0}`);
      result.success(ok);
    } catch (e) {
      const err = e as BusinessError;
      hilog.error(0x0D00, TAG, `variant restore failed ${err.code}`);
      result.success(false);
    }
  }

  /** 给 Dart 的状态回执：已生效 / 已缓存待下次播放 / 失败了，音效面板据此提示 */
  private emitEqState(applied: boolean, pending: boolean, error: string): void {
    const payload = new Map<string, Object>();
    payload.set('type', 'eqState');
    payload.set('applied', applied);
    payload.set('pending', pending);
    payload.set('baked', this.bakedPath.length > 0);
    payload.set('error', error);
    this.emit(payload);
  }


  /** 空间音效落地：拿到脉冲文件 → 存进「我的」库 → 按新参数重渲 */
  private async applySpatial(id: string, name: string, irsUrl: string, source: string,
    wet: number): Promise<Map<string, Object>> {
    if (!this.fxReady) {
      return this.failReply('音效内核还没就绪，稍后再试');
    }
    // 本地条目的脉冲地址为空：它的 id 本身就是「我的」库里那份文件的绝对路径
    const raw = irsUrl.length > 0 ? irsUrl : id;
    let resolved = '';
    if (raw.startsWith('http://') || raw.startsWith('https://')) {
      resolved = await this.fx.resolveImpulse(raw);
    } else {
      resolved = this.localPathOf(raw);
      if (resolved.length === 0) {
        resolved = await this.fx.resolveImpulse(raw);
      }
    }
    if (resolved.length === 0) {
      return this.failReply('拿不到这个音效的脉冲文件');
    }
    const display = name.trim().length > 0 ? name.trim() : '空间音效';
    const stored = this.fx.storeImpulse(resolved, display);
    this.fx.setSpatial(id.length > 0 ? id : stored, display, source, stored);
    this.fx.setWet(wet);
    this.saveFxState();
    hilog.info(0x0D00, TAG, `spatial on ${display} -> ${stored} wet=${wet}`);
    // 参数变了，旧成品不再代表当前效果；在播就渲完头段换一次源，立刻能听出来
    this.bakedPath = '';
    this.fxToken += 1;
    this.scheduleBake(true, 300);
    const res = new Map<string, Object>();
    res.set('ok', true);
    res.set('error', '');
    return res;
  }

  private failReply(error: string): Map<string, Object> {
    const res = new Map<string, Object>();
    res.set('ok', false);
    res.set('id', '');
    res.set('name', '');
    res.set('error', error);
    return res;
  }

  private baseNameOf(path: string): string {
    const slash = path.lastIndexOf('/');
    return slash >= 0 ? path.substring(slash + 1) : path;
  }

  private dispatch(call: MethodCall, result: MethodResult): void {
    const method = call.method;
    hilog.info(0x0D00, TAG, `call ${method}`);
    switch (method) {
      case 'loadAndPlay':
      case 'loadTrackWithCrossfade':
        this.loadAndPlay(call, result);
        return;
      case 'play':
        this.player.play().then(() => result.success(true)).catch(() => result.success(false));
        return;
      case 'pause':
        this.player.pause().then(() => result.success(true)).catch(() => result.success(false));
        // 停了才补整首：播放中跑完会跟解码抢 CPU
        setTimeout(() => this.flushPendingRest(), 600);
        return;
      case 'stop':
        // 停播就把实况窗/系统媒体胶囊一起收掉，别让胶囊挂在状态栏上一直显示上一首
        this.liveView.stop();
        this.session.clearNowPlaying();
        this.player.stop().then(() => result.success(true)).catch(() => result.success(false));
        return;
      case 'seekTo': {
        this.player.seekTo(this.numArg(call, 'positionMs', 0));
        result.success(true);
        return;
      }
      case 'setVolume': {
        this.player.setVolume(this.numArg(call, 'volume', 1));
        result.success(true);
        return;
      }
      case 'setSpeed': {
        this.player.setSpeed(this.numArg(call, 'speed', 1));
        result.success(true);
        return;
      }
      case 'setRepeatOne': {
        this.player.setRepeatOne(this.boolArg(call, 'enabled', false));
        result.success(true);
        return;
      }
      case 'setLiveLyric': {
        this.liveLyric = this.strArg(call, 'line', '');
        // 顺手写进系统锁屏歌词（AVMetadata.singleLyricText）
        this.session.setLyricLine(this.liveLyric);
        // 实况窗的卡片第二行 / 胶囊内容就是这一句，跟着逐句滚
        if (this.lyricCapsule) {
          this.liveView.onLyric(this.liveLyric);
        }
        result.success(true);
        return;
      }
      case 'setLyricsTimeline': {
        const lines: ESObject = call.argument('lines');
        const offset: ESObject = call.argument('offsetMs');
        let offsetMs = 0;
        if (typeof offset === 'number') {
          offsetMs = offset as number;
        }
        if (lines instanceof Array) {
          const arr = lines as Array<Object>;
          this.lyricLineCount = arr.length;
          // 整曲 LRC 文档给系统，锁屏/播控中心按播放进度自己滚
          this.session.setLyricLines(arr, offsetMs);
          // 同一份时间轴自己留一份：锁屏的当前句和实况窗的那一行都要它
          this.cacheLyricTimeline(arr, offsetMs);
        }
        result.success(true);
        return;
      }
      case 'setFavoriteState':
        // 卡片红心要它：这个态以前被和 DSP 一起吞掉了，卡片的收藏永远是空心
        this.favoriteState = this.boolArg(call, 'favorite', false);
        result.success(true);
        return;
      case 'setEqPreset': {
        const preset = this.strArg(call, 'preset', '');
        if (this.fxReady) {
          this.fx.applyPreset(preset);
          hilog.info(0x0D00, TAG, `eq preset=${preset} bands=${this.fx.bands().join(',')}`);
          this.fxToken += 1;
          if (this.fx.isActive()) {
            // 用户主动改：渲完头段换一次源，立刻能听出来
            this.scheduleBake(true, 700);
          } else {
            this.revertToOriginal();
          }
        }
        result.success(true);
        return;
      }
      case 'setEqBands': {
        const raw: ESObject = call.argument('bands');
        const bands: number[] = [];
        if (raw instanceof Array) {
          const arr = raw as Array<Object>;
          for (let i = 0; i < arr.length; i++) {
            bands.push(Number(arr[i]));
          }
        }
        if (this.fxReady) {
          this.fx.setBands(bands);
          this.saveFxState();
          hilog.info(0x0D00, TAG, `eq bands=${this.fx.bands().join(',')} active=${this.fx.isActive()}`);
          this.fxToken += 1;
          if (this.fx.isActive()) {
            this.scheduleBake(true, 700);
          } else {
            this.revertToOriginal();
          }
        }
        result.success(true);
        return;
      }
      case 'setPlayModeState':
      case 'setLoudnessLeveling':
      case 'setTransitionConfig':
      case 'setOutputGainDb':
      case 'setIgnoreBriefAudioFocusLoss':
      case 'setAudioCacheMaxMb':
      case 'clearAudioCache':
      case 'setExternalLyricsConfig':
        // 记下来不影响播放；鸿蒙这边响度/过渡这些先不做，EQ 已经走 native 内核
        result.success(true);
        return;
      case 'syncUpcomingTracks': {
        this.upcoming = this.parseUpcoming(call);
        this.diag(`upcoming n=${this.upcoming.length} first=${this.upcoming.length > 0 ? this.upcoming[0].cacheKey : '-'}`);
        // 起播后 3s 再动：先把这一首播出声，别跟起播抢 CPU 和带宽
        this.schedulePrefetch(3000);
        result.success(true);
        return;
      }
      case 'getAudioCacheStats': {
        const stats = new Map<string, Object>();
        stats.set('usedBytes', 0);
        stats.set('maxBytes', 2048 * 1024 * 1024);
        result.success(stats);
        return;
      }
      case 'setExclusiveAudioMode': {
        const res = new Map<string, Object>();
        res.set('requested', this.boolArg(call, 'enabled', false));
        res.set('active', false);
        result.success(res);
        return;
      }
      case 'getExclusiveAudioStatus': {
        const res = new Map<string, Object>();
        res.set('requested', false);
        res.set('active', false);
        result.success(res);
        return;
      }
      case 'applySpatialEffect': {
        const id = this.strArg(call, 'id', '');
        const name = this.strArg(call, 'name', '');
        const irsUrl = this.strArg(call, 'irsUrl', '');
        const source = this.strArg(call, 'source', 'market');
        const wet = this.numArg(call, 'wetMix', 0.85);
        hilog.info(0x0D00, TAG, `spatial apply id=${id} src=${source} wet=${wet} url=${irsUrl.substring(0, 64)}`);
        this.applySpatial(id, name, irsUrl, source, wet)
          .then((res: Map<string, Object>) => result.success(res))
          .catch((e: Object) => {
            const err = e as BusinessError;
            hilog.error(0x0D00, TAG, `spatial apply failed ${err.code}`);
            result.success(this.failReply('空间音效处理失败'));
          });
        return;
      }
      case 'swapTrackVariantStream': {
        this.swapVariantStream(call, result);
        return;
      }
      case 'setCapsuleLyric': {
        this.session.setCapsuleLyric(this.boolArg(call, 'enabled', false));
        result.success(true);
        return;
      }
      case 'setLyricCapsule': {
        const on: boolean = this.boolArg(call, 'enabled', true);
        this.lyricCapsule = on;
        this.liveView.setSelfEnabled(on);
        if (on && this.currentTitle.length > 0) {
          this.liveView.onTrack(this.currentTitle, this.currentArtist, this.player.isPlaying());
          if (this.liveLyric.length > 0) {
            this.liveView.onLyric(this.liveLyric);
          }
        }
        result.success(true);
        return;
      }
      case 'getSpatialAudioStatus': {
        // 应用内的空间音效走自建卷积内核（见 applySpatial：渲成品无损 WAV 再换源），
        // 这里只回系统级空间音频开关的状态，给面板上的「系统空间音频」那张卡用
        // （API 18+，需要能力 SystemCapability.Multimedia.Audio.Spatialization）。
        let available: boolean = false;
        let enabled: boolean = false;
        try {
          const sp = audio.getAudioManager().getSpatializationManager();
          enabled = sp.isSpatializationEnabledForCurrentDevice();
          available = true;
        } catch (error) {
          const err = error as BusinessError;
          hilog.warn(0x0D00, TAG, 'spatialization unavailable: %{public}d %{public}s', err.code, err.message);
        }
        const status = new Map<string, Object>();
        status.set('available', available);
        status.set('enabled', enabled);
        result.success(status);
        return;
      }
      case 'openSpatialSettings': {
        // 历史遗留入口（r99 收敛方案留下的「去系统设置开启」），现在应用内空间音效走自建卷积，
        // 面板已不再调用；保留是为了兼容旧 Dart 侧调用，开关本身只读、应用无写权限。
        const res = new Map<string, Object>();
        let ok: boolean = false;
        let message: string = '';
        try {
          this.ctx.startAbility({
            bundleName: 'com.huawei.hmos.settings',
            abilityName: 'com.huawei.hmos.settings.MainAbility'
          }).then(() => {
          }).catch((error: BusinessError) => {
            hilog.warn(0x0D00, TAG, 'open settings failed: %{public}d %{public}s', error.code, error.message);
          });
          ok = true;
        } catch (error) {
          const err = error as BusinessError;
          message = `打开系统设置失败（${err.code}），请手动前往 设置 → 声音和振动 → 空间音频`;
          hilog.warn(0x0D00, TAG, 'open settings failed: %{public}d %{public}s', err.code, err.message);
        }
        res.set('ok', ok);
        res.set('message', message);
        result.success(res);
        return;
      }
      case 'importCustomIrs': {
        const uri = this.strArg(call, 'uri', '');
        const name = this.strArg(call, 'name', '');
        const src = this.localPathOf(uri);
        hilog.info(0x0D00, TAG, `irs import ${src.substring(0, 96)}`);
        if (src.length === 0) {
          result.success(this.failReply('读不到这个脉冲文件'));
          return;
        }
        this.fx.ensureBuiltins();
        let base = name.trim().length > 0 ? name.trim() : this.baseNameOf(src);
        if (base.indexOf('.') < 0) {
          base = `${base}.wav`;
        }
        const stored = this.fx.copyIntoStore(src, base);
        const res = new Map<string, Object>();
        res.set('ok', stored.length > 0);
        res.set('id', stored);
        res.set('name', stored.length > 0 ? this.baseNameOf(stored).replace(/\.[^.]+$/, '') : '');
        res.set('error', stored.length > 0 ? '' : '读不到这个脉冲文件');
        result.success(res);
        return;
      }
      case 'clearSpatialEffect': {
        if (this.fxReady) {
          this.fx.clearSpatial();
          this.saveFxState();
          this.fxToken += 1;
          hilog.info(0x0D00, TAG, 'spatial clear');
          if (this.fx.isActive()) {
            this.scheduleBake(true, 400);
          } else {
            this.revertToOriginal();
          }
        }
        result.success(true);
        return;
      }
      case 'setSpatialWetMix': {
        const wet = this.numArg(call, 'wetMix', 0.85);
        if (this.fxReady) {
          this.fx.setWet(wet);
          this.saveFxState();
          hilog.info(0x0D00, TAG, `spatial wet=${wet}`);
          if (this.fx.isActive()) {
            this.fxToken += 1;
            this.scheduleBake(true, 700);
          }
        }
        result.success(true);
        return;
      }
      case 'deleteLocalSpatialEffect': {
        const id = this.strArg(call, 'id', '');
        const ok = id.length > 0 ? this.fx.deleteLocal(id) : false;
        hilog.info(0x0D00, TAG, `spatial delete ${id} -> ${ok}`);
        result.success(ok);
        return;
      }
      case 'dlnaIsSupported':
      case 'dlnaControl':
      case 'dlnaSetVolume':
        result.success(false);
        return;
      case 'selectVariantAudioTrack': {
        // 双音轨资源（酷狗 magic_acappella 的 MKV：0 伴奏 / 1 人声）原地翻轨，不换源、不丢进度
        const audioIndex = this.numArg(call, 'audioTrackIndex', 0);
        const variantId = this.strArg(call, 'variantId', '');
        hilog.info(0x0D00, TAG, `variant select track=${audioIndex} id=${variantId}`);
        this.player.selectAudioTrack(audioIndex)
          .then((ok: boolean) => result.success(ok))
          .catch((e: Object) => result.success(false));
        return;
      }
      case 'restoreOriginalTrackStream': {
        this.restoreVariantStream(call, result);
        return;
      }
      case 'listLocalSpatialEffects': {
        // 首次进来先把 4 个内置声场写出来，「我的」开箱就有东西可用
        this.fx.ensureBuiltins();
        const items: Array<Object> = [];
        const locals: LocalEffectItem[] = this.fx.listLocal();
        for (let i = 0; i < locals.length; i++) {
          const one = locals[i];
          const m = new Map<string, Object>();
          m.set('id', one.id);
          m.set('name', one.name);
          m.set('fileName', this.baseNameOf(one.id));
          m.set('path', one.id);
          m.set('source', one.source === 'local' ? '本地 IRS' : one.source);
          m.set('sizeBytes', one.sizeBytes);
          m.set('addedAt', one.addedAt);
          items.push(m);
        }
        hilog.info(0x0D00, TAG, `spatial list -> ${items.length}`);
        result.success(items);
        return;
      }
      case 'dlnaGetDevices':
        result.success([]);
        return;
      case 'dlnaStartDiscovery': {
        const res = new Map<string, Object>();
        res.set('devices', []);
        result.success(res);
        return;
      }
      case 'dlnaProbeDevice': {
        const res = new Map<string, Object>();
        res.set('ok', false);
        res.set('devices', []);
        res.set('errorMessage', '鸿蒙端 DLNA 待接入');
        result.success(res);
        return;
      }
      case 'dlnaCastTrack': {
        const res = new Map<string, Object>();
        res.set('ok', false);
        res.set('errorMessage', '鸿蒙端 DLNA 待接入');
        result.success(res);
        return;
      }
      case 'dlnaStopDiscovery':
        result.success(true);
        return;
      default:
        result.notImplemented();
        return;
    }
  }

  /** 暂停收卡期间由卡片桥调用：把长时任务挂住 2 分钟，避免进程被系统冻住导致计时走不完 */
  cardHoldAlive(on: boolean): void {
    this.session.holdForCollapse(on).catch((e: BusinessError) => {
      hilog.warn(0x0D00, TAG, 'hold for collapse failed %{public}d', e.code);
    });
  }

  async shutdown(): Promise<void> {    const bridge = this.cardBridge;
    this.cardBridge = undefined;
    if (bridge !== undefined) {
      bridge.stop();
    }
    if (this.lyricTick !== -1) {
      clearInterval(this.lyricTick);
      this.lyricTick = -1;
    }
    await this.liveView.stop();
    await this.player.release();
    await this.session.release();
  }
}

/** 把卡片桥要的数据/动作接到播放通道上；卡片桥自己不做播放。 */
class PlayerCardHost extends MeluneCardHost {
  private channel: MelunePlayerChannel;

  constructor(channel: MelunePlayerChannel) {
    super();
    this.channel = channel;
  }

  isPlaying(): boolean {
    return this.channel.cardIsPlaying();
  }

  play(): void {
    this.channel.cardPlay();
  }

  pause(): void {
    this.channel.cardPause();
  }

  next(): void {
    this.channel.cardNext();
  }

  previous(): void {
    this.channel.cardPrevious();
  }

  favorite(): void {
    this.channel.cardFavorite();
  }

  openNowPlaying(): void {
    this.channel.cardOpenNowPlaying();
  }

  title(): string {
    return this.channel.cardTitle();
  }

  artist(): string {
    return this.channel.cardArtist();
  }

  coverUrl(): string {
    return this.channel.cardCoverUrl();
  }

  durationMs(): number {
    return this.channel.cardDurationMs();
  }

  positionMs(): number {
    return this.channel.cardPositionMs();
  }

  lyric(): string {
    return this.channel.cardLyric();
  }

  isFavorite(): boolean {
    return this.channel.cardFavoriteState();
  }

  canPlay(): boolean {
    return this.channel.cardCanPlay();
  }

  requestTogglePlay(): void {
    this.channel.cardRequestTogglePlay();
  }

  holdCardAlive(on: boolean): void {
    this.channel.cardHoldAlive(on);
  }
}
