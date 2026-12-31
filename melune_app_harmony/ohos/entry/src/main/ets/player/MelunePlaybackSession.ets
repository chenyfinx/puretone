import { avSession as AVSessionManager } from '@kit.AVSessionKit';
import { backgroundTaskManager } from '@kit.BackgroundTasksKit';
import { common, wantAgent as WantAgentManager, WantAgent } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { image } from '@kit.ImageKit';
import { fileUri } from '@kit.CoreFileKit';
import fs from '@ohos.file.fs';
import http from '@ohos.net.http';

const TAG: string = 'MeluneSession';
const BUNDLE: string = 'com.melune.player.v3';

/** 播控中心/锁屏/耳机按键发来的命令，由通道层接到 Dart。 */
export interface MeluneMediaCommands {
  play: () => void;
  pause: () => void;
  next: () => void;
  prev: () => void;
  seek: (ms: number) => void;
}

/**
 * 后台播放三件套（缺一样退到后台就被系统掐掉）：
 * 1) audio 类型的 AVSession，且必须由长生命周期对象持有 + activate；
 * 2) setBackgroundPlayMode(ENABLE_BACKGROUND_PLAY)；
 * 3) AUDIO_PLAYBACK 长时任务。
 * 锁屏/播控中心的封面、标题、进度也都靠这里的 AVMetadata / AVPlaybackState。
 */
export class MelunePlaybackSession {
  private session: AVSessionManager.AVSession | undefined = undefined;
  private ctx: common.UIAbilityContext | undefined = undefined;
  private cmds: MeluneMediaCommands | undefined = undefined;
  private creating: boolean = false;
  private running: boolean = false;
  private starting: boolean = false;
  private metaKey: string = '';
  private lastPushAt: number = 0;
  /** 锁屏/播控中心封面：封面只解码一次成 PixelMap，之后每包元数据都带着它 */
  private coverPix: image.PixelMap | undefined = undefined;
  private coverKey: string = '';
  private coverLoading: boolean = false;
  private coverUrl: string = '';
  /** 整曲 LRC 文档（AVMetadata.lyric），系统据此在锁屏滚动歌词 */
  private lyricDoc: string = '';
  /** 当前这一句（AVMetadata.singleLyricText），锁屏胶囊就显示它 */
  private lyricLine: string = '';
  private metaSig: string = '';
  private lastLyricAt: number = 0;
  /**
   * 已经「停播并收摊」。置位后 updateState / pushPosition 一律不推，
   * 否则停止播放时播放器最后那几帧 playing=false 会把状态又推成 PAUSE，
   * 系统媒体胶囊就在状态栏上复活、一直显示上一首 —— 用户报的「实况窗残留」。
   */
  private stopped: boolean = false;
  /**
   * 会话是否处于 activate 状态。停播收摊时会 deactivate（这是唯一能让系统媒体胶囊
   * 真正从状态栏消失的手段），下次播放前必须重新 activate，否则推什么系统都不认。
   */
  private active: boolean = true;
  /**
   * 真正推给系统的那一句。限流只能「延后」，绝不能「跳过」：
   * 以前拿 lyricLine 判重，限流里提前 return 会把这句永久丢掉，
   * 锁屏歌词就慢一句、甚至卡住不动 —— 用户看到的就是「歌词跟进度不同步」。
   */
  private pushedLyric: string = '';
  private lyricTimer: number = -1;
  private title: string = '';
  private artist: string = '';
  private album: string = '';
  private durationMs: number = 0;
  /**
   * 「胶囊显示歌词」。实测（Mate 90 Pro，r52）状态栏媒体胶囊会有两条跑马灯：
   * 主行吃 title，副行吃 subtitle；把当前句塞进 subtitle 就能在胶囊里滚动显示，
   * 而 title 仍然是歌名 —— 这比把歌词顶到 title 更好，锁屏大标题不会被替换。
   * singleLyricText 继续只服务锁屏/蓝牙，不缺。
   */
  private capsuleLyric: boolean = true;

  init(ctx: common.UIAbilityContext): void {
    this.ctx = ctx;
    this.ensureSession();
  }

  setCommands(commands: MeluneMediaCommands): void {
    this.cmds = commands;
    this.ensureSession();
  }

  private ensureSessionAsync(): void {
    this.ensureSession().catch((e: BusinessError) => {
      hilog.warn(0x0D00, TAG, 'ensureSession failed');
    });
  }

  private async ensureSession(): Promise<void> {
    if (this.session !== undefined || this.creating || this.ctx === undefined) {
      return;
    }
    this.creating = true;
    try {
      const s: AVSessionManager.AVSession =
        await AVSessionManager.createAVSession(this.ctx, 'MeluneV3Playback', 'audio');
      s.on('play', () => {
        const c = this.cmds;
        if (c !== undefined) {
          c.play();
        }
      });
      s.on('pause', () => {
        const c = this.cmds;
        if (c !== undefined) {
          c.pause();
        }
      });
      s.on('stop', () => {
        const c = this.cmds;
        if (c !== undefined) {
          c.pause();
        }
      });
      s.on('playNext', () => {
        const c = this.cmds;
        if (c !== undefined) {
          c.next();
        }
      });
      s.on('playPrevious', () => {
        const c = this.cmds;
        if (c !== undefined) {
          c.prev();
        }
      });
      s.on('seek', (time: number) => {
        const c = this.cmds;
        if (c !== undefined) {
          c.seek(time);
        }
      });
      await s.activate();
      this.active = true;
      try {
        await s.setBackgroundPlayMode(AVSessionManager.BackgroundPlayMode.ENABLE_BACKGROUND_PLAY);
      } catch (e) {
        hilog.warn(0x0D00, TAG, 'setBackgroundPlayMode unsupported');
      }
      this.session = s;
      hilog.info(0x0D00, TAG, 'session ready');
      // 会话是异步建出来的：建好之后把当前这包元数据补推一次，
      // 否则冷启一次播放会一直没封面（推送那一刻 session 还是 undefined）。
      this.metaSig = '';
      this.pushMetadata();
    } catch (e) {
      const err = e as BusinessError;
      hilog.error(0x0D00, TAG, `session create failed ${err.code} ${err.message}`);
    }
    this.creating = false;
  }

  private async startRunning(): Promise<void> {
    if (this.running || this.starting || this.ctx === undefined) {
      return;
    }
    this.starting = true;
    try {
      const info: WantAgentManager.WantAgentInfo = {
        wants: [
          {
            bundleName: BUNDLE,
            abilityName: 'EntryAbility'
          }
        ],
        actionType: WantAgentManager.OperationType.START_ABILITY,
        requestCode: 0,
        actionFlags: [WantAgentManager.WantAgentFlags.UPDATE_PRESENT_FLAG]
      };
      const agent: WantAgent = await WantAgentManager.getWantAgent(info);
      await backgroundTaskManager.startBackgroundRunning(
        this.ctx, backgroundTaskManager.BackgroundMode.AUDIO_PLAYBACK, agent);
      this.running = true;
      hilog.info(0x0D00, TAG, 'background task on');
    } catch (e) {
      const err = e as BusinessError;
      // 9800005 = 长时任务已存在（并发申请），视为已在跑
      if (err.code === 9800005) {
        this.running = true;
      } else {
        hilog.error(0x0D00, TAG, `background task failed ${err.code} ${err.message}`);
      }
    }
    this.starting = false;
  }

  private async stopRunning(): Promise<void> {
    if (!this.running || this.ctx === undefined) {
      return;
    }
    try {
      await backgroundTaskManager.stopBackgroundRunning(this.ctx);
    } catch (e) {
      hilog.warn(0x0D00, TAG, 'background task off failed');
    }
    this.running = false;
  }

  /**
   * 暂停收卡的 2 分钟宽限期要靠这里撑住。
   * 实测：一暂停（音频停、胶囊撤）系统就把我们进程扔进 /Frozen，进程里的定时器全部停摆，
   * 所以「暂停满 2 分钟再收卡」在纯进程内定时器上根本走不完。暂停期间把长时任务继续挂着，
   * 进程才不会被冻，卡片的 2 分钟计时才有机会跑完、把最后一帧静止态推下去；收完立刻放掉。
   */
  async holdForCollapse(on: boolean): Promise<void> {
    if (on) {
      // 系统可能在音频停掉时已经把这枚长时任务收回了，而我们的 running 还停在 true，
      // startRunning() 会直接早退。这里先清标记再申请；真还在跑就吃 9800005 当成已在跑。
      this.running = false;
      await this.startRunning();
    } else {
      await this.stopRunning();
    }
  }

  /** 切歌时更新元数据（标题/歌手/专辑/时长/封面），锁屏与播控中心都读这里。 */  updateMetadata(title: string, artist: string, album: string, durationMs: number): void {
    this.ensureSessionAsync();
    // 有新歌进来就说明不是「停播收摊」状态了，状态推送重新放行
    this.stopped = false;
    const key = `${title}|${artist}|${album}`;
    if (key === this.metaKey) {
      return;
    }
    this.metaKey = key;
    this.title = title;
    this.artist = artist;
    this.album = album;
    this.durationMs = durationMs;
    // 换歌：歌词与封面状态一起重置，避免把上一首的图和那句歌词推给新歌
    this.lyricDoc = '';
    this.lyricLine = '';
    this.resetLyricPushes();
    this.metaSig = '';
    if (this.coverUrl.length > 0 && this.coverUrl !== this.coverKey) {
      this.startCoverDecode(this.coverUrl);
    }
    this.pushMetadata();
  }

  /** 通道层把当前曲目的封面地址给我（可能是 file://、绝对路径或 http）。 */
  setCoverUrl(url: string): void {
    if (url === this.coverUrl) {
      return;
    }
    this.coverUrl = url;
    this.metaSig = '';
    if (url.length === 0) {
      this.coverPix = undefined;
      this.coverKey = '';
      this.pushMetadata();
      return;
    }
    this.startCoverDecode(url);
  }

  private startCoverDecode(url: string): void {
    this.loadCover(url).catch((e: BusinessError) => {
      hilog.warn(0x0D00, TAG, 'cover decode threw');
    });
  }

  /** 整曲歌词：lines 是 Dart 的 [{startMs,text,translation}]，拼成标准 LRC 给系统滚。 */
  setLyricLines(lines: Object[], offsetMs: number): void {
    const rows: string[] = [];
    let total: number = 0;
    for (let i = 0; i < lines.length; i++) {
      const raw: Object = lines[i];
      if (!(raw instanceof Map)) {
        continue;
      }
      const item = raw as Map<Object, Object>;
      const textRaw = item.get('text');
      if (textRaw === undefined || textRaw === null) {
        continue;
      }
      const text = `${textRaw}`.trim();
      if (text.length === 0) {
        continue;
      }
      const startRaw = item.get('startMs');
      let startMs = 0;
      if (typeof startRaw === 'number') {
        startMs = startRaw as number;
      }
      const stamp = Math.max(0, startMs - offsetMs);
      const mm = Math.floor(stamp / 60000);
      const ss = Math.floor((stamp % 60000) / 1000);
      const cs = Math.floor((stamp % 1000) / 10);
      const line = `[${this.pad2(mm)}:${this.pad2(ss)}.${this.pad2(cs)}]${text}`;
      rows.push(line);
      total += line.length + 2;
      // 官方限制 lyric 字段 40KB，超了整条失效；留 2KB 余量
      if (total > 38000) {
        break;
      }
    }
    const doc = rows.join('\r\n');
    if (doc === this.lyricDoc) {
      return;
    }
    this.lyricDoc = doc;
    this.metaSig = '';
    hilog.info(0x0D00, TAG, `lyric doc lines=${rows.length} chars=${doc.length}`);
    this.pushMetadata();
  }

  private pad2(v: number): string {
    return v < 10 ? `0${v}` : `${v}`;
  }

  /** 当前这一句：锁屏胶囊/播控中心那一行。 */
  setLyricLine(text: string): void {
    this.lyricLine = text;
    if (text === this.pushedLyric) {
      return;
    }
    // 逐句推送不能每帧都打一次 IPC，但也不能丢句：到窗口尾部补发最后一次，
    // 宁可晚 300ms 上屏，也不停在上一句。
    const now = Date.now();
    const wait = 380 - (now - this.lastLyricAt);
    if (wait > 0) {
      if (this.lyricTimer === -1) {
        this.lyricTimer = setTimeout(() => {
          this.lyricTimer = -1;
          this.flushLyric();
        }, wait + 20);
      }
      return;
    }
    this.flushLyric();
  }

  private flushLyric(): void {
    const text = this.lyricLine;
    if (text === this.pushedLyric) {
      return;
    }
    this.pushedLyric = text;
    this.lastLyricAt = Date.now();
    if (text.length === 0) {
      return;
    }
    hilog.info(0x0D00, TAG, `singleLyricText=${text}`);
    this.metaSig = '';
    this.pushMetadata();
  }

  private resetLyricPushes(): void {
    this.pushedLyric = '';
    if (this.lyricTimer !== -1) {
      clearTimeout(this.lyricTimer);
      this.lyricTimer = -1;
    }
  }

  /**
   * 推元数据。setAVMetadata 是整包替换：只要这一包不带 mediaImage / lyric，
   * 系统就会把锁屏上已有的封面和整曲歌词清掉，所以每次都要全带。
   */
  private pushMetadata(): void {
    const s = this.session;
    if (s === undefined) {
      return;
    }
    const data: AVSessionManager.AVMetadata = {
      assetId: `${this.title}|${this.artist}`,
      title: this.title.length > 0 ? this.title : '弥音 3.0',
      artist: this.artist.length > 0 ? this.artist : '弥音 3.0',
      album: this.album,
      duration: this.durationMs > 0 ? this.durationMs : 0,
      previousAssetId: 'melune:previous',
      nextAssetId: 'melune:next'
    };
    const withImage = this.coverPix !== undefined && this.coverKey === this.coverUrl && this.coverUrl.length > 0;
    if (withImage) {
      data.mediaImage = this.coverPix;
    }
    if (this.lyricDoc.length > 0) {
      data.lyric = this.lyricDoc;
    }
    if (this.lyricLine.length > 0) {
      data.singleLyricText = this.lyricLine;
      // 状态栏胶囊的副行走 subtitle（实测），主行仍是 title=歌名。
      // 关掉「胶囊显示歌词」时就不带 subtitle，胶囊回到只有歌名。
      if (this.capsuleLyric) {
        data.subtitle = this.lyricLine;
      }
    }
    const sig = `${data.assetId}|${this.lyricLine}|${this.lyricDoc.length}|${withImage ? 'i' : '-'}|${this.capsuleLyric ? 'c' : '-'}`;
    if (sig === this.metaSig) {
      return;
    }
    this.metaSig = sig;
    if (!this.active) {
      this.activateThen(s, () => {
        s.setAVMetadata(data).catch((e: BusinessError) => {
          hilog.warn(0x0D00, TAG, 'set meta failed');
        });
      });
      return;
    }
    s.setAVMetadata(data).catch((e: BusinessError) => {
      hilog.warn(0x0D00, TAG, 'set meta failed');
    });
  }

  /** Dart 设置页切换「状态栏胶囊显示歌词」：立刻重推一包元数据 */
  setCapsuleLyric(enabled: boolean): void {
    if (this.capsuleLyric === enabled) {
      return;
    }
    this.capsuleLyric = enabled;
    this.metaSig = '';
    this.pushMetadata();
  }

  /** 封面解码：480×480 的 JPEG 足够锁屏/播控中心清晰，也别把内存堆爆。 */
  private async loadCover(url: string): Promise<void> {
    if (url.length === 0 || this.coverLoading) {
      return;
    }
    this.coverLoading = true;
    try {
      const bytes = await this.readCoverBytes(url);
      if (bytes === undefined) {
        hilog.warn(0x0D00, TAG, 'cover bytes unavailable');
        return;
      }
      const source: image.ImageSource = image.createImageSource(bytes);
      try {
        const opts: image.DecodingOptions = {
          desiredSize: { width: 480, height: 480 }
        };
        this.coverPix = await source.createPixelMap(opts);
        this.coverKey = url;
        this.metaSig = '';
        hilog.info(0x0D00, TAG, 'cover pixelmap ready');
        this.pushMetadata();
      } finally {
        source.release();
      }
    } catch (e) {
      hilog.warn(0x0D00, TAG, 'cover decode failed');
    } finally {
      this.coverLoading = false;
    }
  }

  private async readCoverBytes(url: string): Promise<ArrayBuffer | undefined> {
    if (url.startsWith('http')) {
      try {
        const req = http.createHttp();
        const res = await req.request(url, {
          method: http.RequestMethod.GET,
          expectDataType: http.HttpDataType.ARRAY_BUFFER,
          connectTimeout: 8000,
          readTimeout: 12000
        });
        req.destroy();
        const body = res.result;
        if (body instanceof ArrayBuffer) {
          return body;
        }
      } catch (e) {
        hilog.warn(0x0D00, TAG, 'cover http failed');
      }
      return undefined;
    }
    let path = url;
    if (url.startsWith('file://')) {
      try {
        path = new fileUri.FileUri(url).path;
      } catch (e) {
        path = url.substring(7);
      }
    }
    try {
      const st = fs.statSync(path);
      const fd = fs.openSync(path, fs.OpenMode.READ_ONLY).fd;
      try {
        const buf = new ArrayBuffer(st.size);
        fs.readSync(fd, buf);
        return buf;
      } finally {
        fs.closeSync(fd);
      }
    } catch (e) {
      hilog.warn(0x0D00, TAG, `cover read failed ${path}`);
      return undefined;
    }
  }

  /** 推状态。会话被 deactivate 过就先激活再推，否则这一步会被系统静默丢掉。 */
  private applyState(state: AVSessionManager.AVPlaybackState): void {
    const s = this.session;
    if (s === undefined) {
      return;
    }
    if (!this.active) {
      this.activateThen(s, () => {
        s.setAVPlaybackState(state).catch((e: BusinessError) => {
          hilog.warn(0x0D00, TAG, 'set state failed');
        });
      });
      return;
    }
    s.setAVPlaybackState(state).catch((e: BusinessError) => {
      hilog.warn(0x0D00, TAG, 'set state failed');
    });
  }

  private activateThen(s: AVSessionManager.AVSession, then: () => void): void {
    s.activate().then(() => {
      this.active = true;
      hilog.info(0x0D00, TAG, 'session re-activated');
      then();
    }).catch((e: BusinessError) => {
      hilog.warn(0x0D00, TAG, 'session re-activate failed');
    });
  }

  /**
   * 停播 / 退出播放器：把系统那枚媒体胶囊和锁屏卡一起收摊。
   *
   * 光推 PLAYBACK_STATE_STOP 不够 —— 实测系统还会把胶囊留在状态栏上显示上一首，
   * 所以 STOP 推完再 deactivate：胶囊随之消失，锁屏卡也撤掉。下次播放
   * （updateMetadata 里 stopped 复位 + applyState 自动 re-activate）照常回来。
   */
  clearNowPlaying(): void {
    this.stopped = true;
    this.lyricDoc = '';
    this.lyricLine = '';
    this.metaKey = '';
    this.metaSig = '';
    this.pushedLyric = '';
    this.resetLyricPushes();
    this.stopRunning().catch((e: BusinessError) => {
      hilog.warn(0x0D00, TAG, 'stop running failed');
    });
    const s = this.session;
    if (s === undefined) {
      return;
    }
    const idle: AVSessionManager.AVPlaybackState = {
      state: AVSessionManager.PlaybackState.PLAYBACK_STATE_STOP,
      speed: 1,
      position: {
        elapsedTime: 0,
        updateTime: Date.now()
      }
    };
    s.setAVPlaybackState(idle).catch((e: BusinessError) => {
      hilog.warn(0x0D00, TAG, 'stop state failed');
    });
    // 收摊必须在 STOP 之后稍微错开一点，同一帧内 deactivate 会把 STOP 吞掉
    setTimeout(() => {
      const cur = this.session;
      if (cur === undefined || !this.stopped) {
        return;
      }
      cur.deactivate().then(() => {
        this.active = false;
        hilog.info(0x0D00, TAG, 'session deactivated, capsule removed');
      }).catch((e: BusinessError) => {
        hilog.warn(0x0D00, TAG, 'session deactivate failed');
      });
    }, 600);
  }

  /** 播放状态同步；playing 时顺带拉起长时任务。 */
  updateState(playing: boolean, positionMs: number, durationMs: number): void {
    this.ensureSessionAsync();
    if (this.stopped) {
      // 已停播收摊：播放器尾部那几帧 playing=false 不能把胶囊又推回来
      return;
    }
    const s = this.session;
    if (s === undefined) {
      return;
    }
    if (playing) {
      this.startRunning().catch((e: BusinessError) => {
        hilog.warn(0x0D00, TAG, 'startRunning failed');
      });
    }
    const state: AVSessionManager.AVPlaybackState = {
      state: playing ? AVSessionManager.PlaybackState.PLAYBACK_STATE_PLAY :
        AVSessionManager.PlaybackState.PLAYBACK_STATE_PAUSE,
      speed: 1,
      duration: durationMs > 0 ? durationMs : 0,
      position: {
        elapsedTime: positionMs > 0 ? Math.round(positionMs) : 0,
        updateTime: Date.now()
      }
    };
    this.applyState(state);
    this.lastPushAt = Date.now();
  }

  /** 进度推送限流：1 秒一次，别每一帧都走一次 IPC。 */
  pushPosition(positionMs: number, durationMs: number, playing: boolean): void {
    const now = Date.now();
    if (now - this.lastPushAt < 1000) {
      return;
    }
    this.updateState(playing, positionMs, durationMs);
  }

  async release(): Promise<void> {
    await this.stopRunning();
    const s = this.session;
    this.session = undefined;
    this.metaKey = '';
    this.metaSig = '';
    this.coverPix = undefined;
    this.coverKey = '';
    this.lyricDoc = '';
    this.lyricLine = '';
    this.resetLyricPushes();
    if (s === undefined) {
      return;
    }
    try {
      await s.deactivate();
      await s.destroy();
    } catch (e) {
      hilog.warn(0x0D00, TAG, 'release failed');
    }
  }
}
