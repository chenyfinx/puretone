import { commonEventManager, BusinessError } from '@kit.BasicServicesKit';
import { common } from '@kit.AbilityKit';
import { formBindingData, formProvider } from '@kit.FormKit';
import { fileIo } from '@kit.CoreFileKit';
import { http } from '@kit.NetworkKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN: number = 0x0D00;
const TAG: string = 'MeluneCardBridge';

const ACTION_PLAY_PAUSE: string = 'com.melune.player.v3.action.PLAY_PAUSE';
const ACTION_NEXT: string = 'com.melune.player.v3.action.NEXT';
const ACTION_PREV: string = 'com.melune.player.v3.action.PREV';
const ACTION_FAVORITE: string = 'com.melune.player.v3.action.FAVORITE';

const STATE_FILE: string = 'melune_v3_card_state.json';
const FORMS_FILE: string = 'melune_v3_card_forms.json';
const COVER_FILE: string = 'melune_v3_card_cover.img';
const COVER_STAMP_FILE: string = 'melune_v3_card_cover.stamp';
const HEARTBEAT_FILE: string = 'melune_v3_app_heartbeat';
const ACK_FILE: string = 'melune_v3_card_ack';

const TICK_MS: number = 1000;
const DEFAULT_TINT_TOP: string = '#3D3D3F';
const DEFAULT_TINT_BOT: string = '#343436';

/** 卡片需要的宿主侧实时数据（由播放通道实现，桥自己不做播放）。 */
export abstract class MeluneCardHost {
  abstract isPlaying(): boolean;
  abstract play(): void;
  abstract pause(): void;
  abstract next(): void;
  abstract previous(): void;
  abstract favorite(): void;
  abstract openNowPlaying(): void;
  abstract title(): string;
  abstract artist(): string;
  abstract coverUrl(): string;
  abstract durationMs(): number;
  abstract positionMs(): number;
  abstract lyric(): string;
  abstract isFavorite(): boolean;
  /** 播放器里是否真的挂着一路音源（冷启动时是 false，此时原生 play() 只是空转） */
  abstract canPlay(): boolean;
  /** 播放器空载时请 Dart 续播上次会话（Dart 侧 togglePlay 里有冷启续播分支） */
  abstract requestTogglePlay(): void;
}

interface CardSnapshot {
  title: string;
  artist: string;
  lyric: string;
  coverTag: string;
  playing: boolean;
  positionMs: number;
  durationMs: number;
  favorite: boolean;
}

function hashOf(input: string): string {
  let h: number = 0x811c9dc5;
  for (let i = 0; i < input.length; i++) {
    h = h ^ input.charCodeAt(i);
    h = (h + ((h << 1) + (h << 4) + (h << 7) + (h << 8) + (h << 24))) >>> 0;
  }
  return h.toString(16);
}

/**
 * 桌面卡片桥：把 Flutter 侧的播放态落到 filesDir 的共享快照，再推给卡片。
 *
 * 与卡片扩展进程的契约（两边的文件名 / 字段名必须一字不差）：
 *   melune_v3_card_state.json  标题/艺人/歌词/封面指纹/播放态/位置/时长/收藏
 *   melune_v3_card_cover.img   卡片封面（卡片进程重开 fd 给 formImages 用）
 *   melune_v3_card_cover.stamp 这张封面属于哪一首（= 封面指纹）
 *   melune_v3_app_heartbeat    毫秒时间戳，卡片据此判断 App 是否还活着
 *   melune_v3_card_ack         动作回执：毫秒时间戳 + 方法名
 *   melune_v3_card_forms.json  卡片进程写的 formId → dimension，这里只读来推送
 */
export class MeluneCardBridge {
  private ctx: common.UIAbilityContext;
  private host: MeluneCardHost;
  private ticker: number = -1;
  private subscriber: commonEventManager.CommonEventSubscriber | undefined = undefined;
  private last: CardSnapshot | undefined = undefined;
  private coverTagValue: string = '';
  private coverLoading: boolean = false;
  private coverFdValue: number = -1;
  private pendingOpenNowPlaying: boolean = false;

  constructor(ctx: common.UIAbilityContext, host: MeluneCardHost) {
    this.ctx = ctx;
    this.host = host;
  }

  start(): void {
    if (this.ticker !== -1) {
      return;
    }
    this.subscribeActions();
    this.tick();
    this.ticker = setInterval(() => {
      this.tick();
      if (this.pendingOpenNowPlaying) {
        this.pendingOpenNowPlaying = false;
        this.host.openNowPlaying();
      }
    }, TICK_MS);
    hilog.info(DOMAIN, TAG, 'card bridge started');
  }

  stop(): void {
    if (this.ticker !== -1) {
      clearInterval(this.ticker);
      this.ticker = -1;
    }
    this.closeCoverFd();
    const sub = this.subscriber;
    this.subscriber = undefined;
    if (sub !== undefined) {
      // 这个 SDK 的 unsubscribe 返回 void，不能挂 catch
      try {
        commonEventManager.unsubscribe(sub);
      } catch (error) {
        hilog.warn(DOMAIN, TAG, 'unsubscribe failed');
      }
    }
    // 退出前把心跳清掉，卡片 12s 后自动显示为「App 不在」
    this.writeFile(HEARTBEAT_FILE, '0');
    // 顺手把快照刷成「不在播放」并当场推一次（dead=1）：否则卡片进程没被回收时，
    // 会一直挂着「暂停双竖条」，用户再点一下等于对着一个空播放器按暂停。
    this.publishIdle();
  }

  /** App 进程要走了：落盘「不在播放」的快照，并立刻推一次带 dead=1 的卡片数据。 */
  private publishIdle(): void {
    const prev: CardSnapshot | undefined = this.last;
    if (prev === undefined) {
      return;
    }
    const idle: CardSnapshot = {
      title: prev.title,
      artist: prev.artist,
      lyric: prev.lyric,
      coverTag: prev.coverTag,
      playing: false,
      positionMs: 0,
      durationMs: prev.durationMs,
      favorite: prev.favorite
    };
    this.saveState(idle);
    this.pushForms(idle, true, 1);
  }

  /** 卡片被点「正在播放」而要打开播放页时由 EntryAbility 调（冷启动 want 里带的）。 */
  requestOpenNowPlaying(): void {
    this.pendingOpenNowPlaying = true;
  }

  /** 冷启动 / 热启动时卡片带过来的按钮动作（playPause / next / prev / favorite）。 */
  handleCardAction(action: string): void {
    if (action === 'playPause') {
      this.playPause();
    } else if (action === 'next') {
      this.host.next();
      this.writeAck('next');
    } else if (action === 'prev') {
      this.host.previous();
      this.writeAck('prev');
    } else if (action === 'favorite') {
      this.host.favorite();
      this.writeAck('favorite');
    } else {
      hilog.warn(DOMAIN, TAG, 'unknown card action %{public}s', action);
    }
  }

  private playPause(): void {
    // 冷启动（App 刚被卡片拉起）时播放器里没有任何音源，原生 play() 是空转 —— 用户看到的就是
    // 「点了播放、App 也起来了，但歌没响」。这种场合交给 Dart 续播上次会话（带进度）。
    if (!this.host.canPlay()) {
      hilog.info(DOMAIN, TAG, 'card playPause with empty player -> ask dart resume');
      this.host.requestTogglePlay();
      this.writeAck('playPause');
      return;
    }
    if (this.host.isPlaying()) {
      this.host.pause();
    } else {
      this.host.play();
    }
    this.writeAck('playPause');
  }

  private subscribeActions(): void {
    if (this.subscriber !== undefined) {
      return;
    }
    try {
      const info: commonEventManager.CommonEventSubscribeInfo = {
        events: [ACTION_PLAY_PAUSE, ACTION_NEXT, ACTION_PREV, ACTION_FAVORITE]
      };
      const sub = commonEventManager.createSubscriberSync(info);
      commonEventManager.subscribe(sub, (err: BusinessError, data: commonEventManager.CommonEventData) => {
        if (err) {
          hilog.warn(DOMAIN, TAG, 'commonEvent error code=%{public}d', err.code);
          return;
        }
        const event: string = data.event;
        hilog.info(DOMAIN, TAG, 'card event %{public}s', event);
        if (event === ACTION_PLAY_PAUSE) {
          this.playPause();
        } else if (event === ACTION_NEXT) {
          this.host.next();
          this.writeAck('next');
        } else if (event === ACTION_PREV) {
          this.host.previous();
          this.writeAck('prev');
        } else if (event === ACTION_FAVORITE) {
          this.host.favorite();
          this.writeAck('favorite');
        }
      });
      this.subscriber = sub;
    } catch (error) {
      hilog.error(DOMAIN, TAG, 'subscribe card actions failed');
    }
  }

  // ---- 每秒一拍：读宿主实时态 → 落盘 → 推卡片 ----

  private tick(): void {
    const coverUrl: string = this.host.coverUrl();
    const title: string = this.host.title();
    if (coverUrl.length > 0) {
      this.ensureCover(coverUrl);
    }
    const snap: CardSnapshot = {
      title: title,
      artist: this.host.artist(),
      lyric: this.host.lyric(),
      coverTag: title.length > 0 ? this.coverTagValue : '',
      playing: this.host.isPlaying(),
      positionMs: this.host.positionMs(),
      durationMs: this.host.durationMs(),
      favorite: this.host.isFavorite()
    };
    this.writeFile(HEARTBEAT_FILE, `${Date.now()}`);
    const changed: boolean = this.saveState(snap);
    this.pushForms(snap, changed);
  }

  private sameAs(newSnap: CardSnapshot, oldSnap: CardSnapshot | undefined): boolean {
    if (oldSnap === undefined) {
      return false;
    }
    return newSnap.title === oldSnap.title && newSnap.artist === oldSnap.artist
      && newSnap.lyric === oldSnap.lyric && newSnap.coverTag === oldSnap.coverTag
      && newSnap.playing === oldSnap.playing && newSnap.favorite === oldSnap.favorite
      && Math.abs(newSnap.positionMs - oldSnap.positionMs) < 200
      && newSnap.durationMs === oldSnap.durationMs;
  }

  private saveState(snap: CardSnapshot): boolean {
    const changed: boolean = !this.sameAs(snap, this.last);
    this.last = snap;
    if (!changed && !snap.playing) {
      return changed;
    }
    const state: Record<string, Object> = {};
    state['title'] = snap.title;
    state['artist'] = snap.artist;
    state['lyric'] = snap.lyric;
    state['cover'] = snap.coverTag.length > 0 ? `${this.ctx.filesDir}/${COVER_FILE}` : '';
    state['playing'] = snap.playing;
    state['positionMs'] = snap.positionMs;
    state['durationMs'] = snap.durationMs;
    state['tintTop'] = DEFAULT_TINT_TOP;
    state['tintBot'] = DEFAULT_TINT_BOT;
    state['coverTag'] = snap.coverTag;
    state['favorite'] = snap.favorite;
    this.writeFile(STATE_FILE, JSON.stringify(state));
    return changed;
  }

  private pushForms(snap: CardSnapshot, changed: boolean, deadFlag: number = 0): void {
    const dimensionMap: Record<string, number> = this.readFormDimensions();
    if (Object.keys(dimensionMap).length === 0) {
      return;
    }
    // 播放中每秒跟一次进度；静止时只在内容变化时推，别空转
    if (!changed && !snap.playing) {
      return;
    }
    const duration: number = snap.durationMs > 0 ? snap.durationMs : 1;
    const progress: number = Math.max(0, Math.min(100,
      Math.round((snap.positionMs / duration) * 100)));
    const ids: string[] = Object.keys(dimensionMap);
    for (const id of ids) {
      const data: Record<string, Object> = {};
      data['dimension'] = dimensionMap[id];
      data['title'] = snap.title;
      data['artist'] = snap.artist;
      data['lyric'] = snap.lyric;
      data['playing'] = snap.playing;
      data['progress'] = progress;
      data['tintTop'] = DEFAULT_TINT_TOP;
      data['tintBot'] = DEFAULT_TINT_BOT;
      data['timeText'] = `${this.clock(snap.positionMs)} / ${this.clock(snap.durationMs)}`;
      data['hb'] = Date.now();
      data['dead'] = deadFlag;
      data['fav'] = snap.title.length > 0 && snap.favorite ? 1 : 0;
      const fd: number = this.coverFd(snap.coverTag);
      if (fd >= 0) {
        const imageName: string = `coverAlive${snap.coverTag}`;
        const images: Record<string, number> = {};
        images[imageName] = fd;
        data['formImages'] = images;
        data['cover'] = `memory://${imageName}`;
      } else {
        data['cover'] = '';
      }
      const binding = formBindingData.createFormBindingData(data);
      formProvider.updateForm(id, binding).catch((error: BusinessError) => {
        hilog.warn(DOMAIN, TAG, 'updateForm %{public}s failed code=%{public}d', id, error.code);
      });
    }
  }

  private readFormDimensions(): Record<string, number> {
    const raw: string = this.readFile(FORMS_FILE);
    if (raw.length === 0) {
      return {};
    }
    try {
      return JSON.parse(raw) as Record<string, number>;
    } catch (error) {
      return {};
    }
  }

  private clock(ms: number): string {
    if (ms <= 0) {
      return '0:00';
    }
    const total: number = Math.floor(ms / 1000);
    const m: number = Math.floor(total / 60);
    const s: number = total % 60;
    const tail: string = s < 10 ? `0${s}` : `${s}`;
    return `${m}:${tail}`;
  }

  // ---- 封面：跨进程只能给文件，卡片进程再自己开 fd ----

  private ensureCover(url: string): void {
    const tag: string = hashOf(url);
    if (tag === this.coverTagValue) {
      return;
    }
    if (this.coverLoading) {
      return;
    }
    this.coverLoading = true;
    this.fetchCover(url, tag)
      .then(() => {
        this.coverLoading = false;
      })
      .catch(() => {
        this.coverLoading = false;
      });
  }

  private async fetchCover(url: string, tag: string): Promise<void> {
    const path: string = `${this.ctx.filesDir}/${COVER_FILE}`;
    if (url.startsWith('file://') || url.startsWith('/')) {
      const from: string = url.startsWith('file://') ? url.substring(7) : url;
      try {
        fileIo.copyFileSync(from, path);
        this.commitCover(tag);
      } catch (error) {
        hilog.warn(DOMAIN, TAG, 'copy local cover failed');
      }
      return;
    }
    if (!url.startsWith('http')) {
      return;
    }
    const request = http.createHttp();
    try {
      const response = await request.request(url, {
        method: http.RequestMethod.GET,
        expectDataType: http.HttpDataType.ARRAY_BUFFER,
        connectTimeout: 8000,
        readTimeout: 8000,
        usingCache: false
      });
      if (response.responseCode !== 200) {
        throw new Error(`http ${response.responseCode}`);
      }
      const raw: Object = response.result as Object;
      if (!(raw instanceof ArrayBuffer)) {
        throw new Error('not binary');
      }
      const file = fileIo.openSync(path, fileIo.OpenMode.CREATE | fileIo.OpenMode.READ_WRITE
        | fileIo.OpenMode.TRUNC);
      fileIo.writeSync(file.fd, raw as ArrayBuffer);
      fileIo.closeSync(file);
      this.commitCover(tag);
      hilog.info(DOMAIN, TAG, 'cover saved tag=%{public}s', tag);
    } catch (error) {
      hilog.warn(DOMAIN, TAG, 'fetch cover failed');
    } finally {
      request.destroy();
    }
  }

  private commitCover(tag: string): void {
    this.coverTagValue = tag;
    this.writeFile(COVER_STAMP_FILE, tag);
    // 封面换了，旧 fd 指向的仍是旧内容，必须重开
    this.closeCoverFd();
  }

  private coverFd(tag: string): number {
    if (tag.length === 0) {
      return -1;
    }
    const stamp: string = this.readFile(COVER_STAMP_FILE).trim();
    if (stamp !== tag) {
      return -1;
    }
    if (this.coverFdValue >= 0) {
      return this.coverFdValue;
    }
    try {
      const path: string = `${this.ctx.filesDir}/${COVER_FILE}`;
      if (!fileIo.accessSync(path)) {
        return -1;
      }
      const file = fileIo.openSync(path, fileIo.OpenMode.READ_ONLY);
      this.coverFdValue = file.fd;
      return this.coverFdValue;
    } catch (error) {
      return -1;
    }
  }

  private closeCoverFd(): void {
    if (this.coverFdValue < 0) {
      return;
    }
    try {
      fileIo.closeSync(this.coverFdValue);
    } catch (error) {
      // 忽略
    }
    this.coverFdValue = -1;
  }

  // ---- 文件 ----

  private writeAck(method: string): void {
    this.writeFile(ACK_FILE, `${Date.now()} ${method}`);
  }

  private readFile(name: string): string {
    const path: string = `${this.ctx.filesDir}/${name}`;
    try {
      if (!fileIo.accessSync(path)) {
        return '';
      }
      return fileIo.readTextSync(path);
    } catch (error) {
      return '';
    }
  }

  private writeFile(name: string, content: string): void {
    const path: string = `${this.ctx.filesDir}/${name}`;
    try {
      const file = fileIo.openSync(path, fileIo.OpenMode.CREATE | fileIo.OpenMode.READ_WRITE
        | fileIo.OpenMode.TRUNC);
      fileIo.writeSync(file.fd, content);
      fileIo.closeSync(file);
    } catch (error) {
      const err: BusinessError = error as BusinessError;
      hilog.warn(DOMAIN, TAG, 'write %{public}s failed: %{public}s', name, err.message);
    }
  }
}
