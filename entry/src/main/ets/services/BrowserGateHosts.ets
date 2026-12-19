/**
 * r539：全局「浏览器门」host 标记存储（按 CDN host 一份，全应用共用）。
 *
 * 背景：r535 的 browserOnly 打标是任务级的（旁路文件落在任务输出目录、
 * 键是任务 id），删任务即丢标——同一 CDN 的每部新片都要重付一轮
 * Aria2/原生/uTLS 三级 403 试错 + 抓取期清单探测的白等。但「这个 host
 * 只认浏览器会话/指纹」是 host 的属性、不是某部片的属性：jd60 这类站
 * 每部片同门，后来者不该再交一遍学费。本存储把判定按 host 沉淀下来：
 * r539 口径：任务级打标发生的同一刻顺手记 host 标；新任务起步时清
 * 单 host 命中 host 标 → 跳过全部试错级、直入「旁听热身 + 探针」流
 * 程，由探针结论决定直拉接管还是纯旁听（见 HlsDownloader 的 r539
 * 段落）。r555 起 host 标的写入资格收紧到探针实证（见文件头 r555
 * 注），本段只描述命中后的用法。
 *
 * 与任务级标记的关系：host 标只改变入口顺序（跳过试错），不改变任
 * 何证据门；任务在本轮流程里照常按既有判据挣自己的任务级标记。
 *
 * 落盘：filesDir/browser-gate-hosts.json（DownloadEngine.init 时以
 * Ability context 初始化；未初始化时只在内存里记，本进程有效）。
 * host 键 = URL 的 hostname 小写（不带端口：CDN 判定按主机名走，
 * 端口在这些站上恒为默认端口）。红线文件（DownloadStore 等）不碰，
 * 本文件自管。
 *
 * r555：标记分两等，资格凭证据（见文件内各段注）——
 * 「已确认」：只有探针电池实证（普通配置档 P0/P5/P6 齐 403 且播放器
 * 配方 P1 或指纹 P7 能过，即 jd60 当初的证据形态）才许写入，写入点
 * 在 CdpPassiveSniffer 的探针落账处，本文件只管存取。r539–r554 的旧
 * 口径里任务级双 403 打标会顺手沉淀 host 标——个别片令牌失效与整站
 * 指纹门在那道门前长得一样，普通站因此被误判进浏览器门（2026-12-10
 * 13:36 真机 yd-jhph-hls 被误标、整任务被快路径送进旁听实证），自
 * r555 起任务级打标不再沉淀 host 标。
 * 「待重验」：旧格式落盘标（无 version 字段）载入时一律降入此等——
 * 不删除、不再被任何快路径（抓取入口/任务入场）认作已确认；真门控
 * 站的任务照旧能靠任务级证据门进旁听热身、探针实证后当场转正回
 * 「已确认」；普通站的任务则全程直通，且其普通路线一旦在该 host
 * 出活（清单/分片任一），待重验标即被证伪删除（HlsDownloader 的证
 * 伪钩子）。新格式：{"version":2,"hosts":{已确认},"pending":{待重验}}，
 * 值均为最近一次判定时刻 epoch ms。
 */
import fs from '@ohos.file.fs';
import util from '@ohos.util';
import { logInfo, logWarn } from '../utils/Logger';
import { readFullyExact, writeTextFully } from '../utils/FsIo';

export class BrowserGateHosts {
  /** 已确认标记（探针实证，见文件头 r555 注） */
  private static marks: Map<string, number> = new Map<string, number>();
  /** r555：待重验标记（旧格式存量降级入此等；快路径不认、普通路线
   * 出活即证伪删除、探针实证即转正进 marks） */
  private static pendingMarks: Map<string, number> = new Map<string, number>();
  /** r610：清单前置链路线记忆（host→记账时刻）落盘——r608 进程内版
   * 被 11:34/11:41 两次进程重启清账，11:41 仍重走四级 403。30 分钟
   * 有效期由调用方判读，过期/失效删账 */
  private static playlistRoute: Map<string, number> = new Map<string, number>();
  /** r612：宿主链内路线记忆（host→记账时刻）落盘——r607 进程内版
   * 同样被重启清账（11:48:55 记账、11:55:15 重启后 11:55:18 仍走
   * CDP 403）。与 playlistRoute 同口径：30 分钟有效、命中刷新、
   * 失效删账 */
  private static playlistFetchRoute: Map<string, number> = new Map<string, number>();
  private static filePath: string = '';
  private static loaded: boolean = false;

  /** DownloadEngine.init 调用：定落盘路径并载入既有标记（幂等）。 */
  static init(context: Context): void {
    if (BrowserGateHosts.loaded) {
      return;
    }
    BrowserGateHosts.loaded = true;
    try {
      BrowserGateHosts.filePath = `${context.filesDir}/browser-gate-hosts.json`;
    } catch (e) {
      BrowserGateHosts.filePath = '';
      return;
    }
    BrowserGateHosts.loadFromDisk();
  }

  /** 从 URL 取 host 键（hostname 小写）；解析不出返回空串。 */
  static hostOf(url: string): string {
    const schemeEnd: number = url.indexOf('://');
    if (schemeEnd < 0) {
      return '';
    }
    const scheme: string = url.substring(0, schemeEnd).toLowerCase();
    if (scheme !== 'http' && scheme !== 'https') {
      return '';
    }
    const rest: string = url.substring(schemeEnd + 3);
    let end: number = rest.length;
    for (const sep of ['/', '?', '#']) {
      const at: number = rest.indexOf(sep);
      if (at >= 0 && at < end) {
        end = at;
      }
    }
    let authority: string = rest.substring(0, end);
    const atSign: number = authority.lastIndexOf('@');
    if (atSign >= 0) {
      authority = authority.substring(atSign + 1);
    }
    if (authority.startsWith('[')) {
      // IPv6 字面量：取括号内地址，括号后只能是空或 :端口
      const close: number = authority.indexOf(']');
      if (close <= 1) {
        return '';
      }
      const tail: string = authority.substring(close + 1);
      if (tail.length > 0 && !tail.startsWith(':')) {
        return '';
      }
      return authority.substring(1, close).toLowerCase();
    }
    const colon: number = authority.indexOf(':');
    const host: string = colon >= 0 ? authority.substring(0, colon) : authority;
    if (host.length === 0 || host.indexOf(' ') >= 0) {
      return '';
    }
    return host.toLowerCase();
  }

  static isMarked(host: string): boolean {
    if (host.length === 0) {
      return false;
    }
    return BrowserGateHosts.marks.has(host.toLowerCase());
  }

  static isUrlMarked(url: string): boolean {
    return BrowserGateHosts.isMarked(BrowserGateHosts.hostOf(url));
  }

  /**
   * 记「已确认」host 标（已有则只刷新时刻）。r555：唯一写入方是探针
   * 电池的门控实证落账点（CdpPassiveSniffer），任务级打标不再调用本
   * 函数。若该 host 还挂着待重验标，同刻摘除（转正）。
   */
  static markHost(host: string): void {
    const key: string = host.toLowerCase();
    if (key.length === 0) {
      return;
    }
    const isNew: boolean = !BrowserGateHosts.marks.has(key);
    BrowserGateHosts.marks.set(key, Date.now());
    BrowserGateHosts.pendingMarks.delete(key);
    if (isNew) {
      logInfo(`浏览器门：host 标记已确认 ${key}（探针实证：普通配置档齐 403、播放器配方/指纹能过；同 host 的新任务将跳过 Aria2/原生/uTLS 试错与抓取期清单探测，直入旁听热身+探针）`);
    }
    BrowserGateHosts.saveToDisk();
  }

  static markUrl(url: string): void {
    BrowserGateHosts.markHost(BrowserGateHosts.hostOf(url));
  }

  /** r555：该 host 是否挂着待重验标（旧存量、尚未被探针实证转正）。 */
  static isPending(host: string): boolean {
    if (host.length === 0) {
      return false;
    }
    return BrowserGateHosts.pendingMarks.has(host.toLowerCase());
  }

  static isUrlPending(url: string): boolean {
    return BrowserGateHosts.isPending(BrowserGateHosts.hostOf(url));
  }

  /**
   * r555：证伪删除待重验标——普通路线已在该 host 出活（清单或分片经
   * Aria2/原生/原生+会话头取到），「该 host 只认浏览器门」不成立。
   * 只删待重验等；已确认标是探针实证的结论，不在此处动（其存续由
   * 任务侧复核口径负责，见 HlsDownloader）。返回是否真删了一条。
   */
  static dropPending(host: string): boolean {
    const key: string = host.toLowerCase();
    if (key.length === 0 || !BrowserGateHosts.pendingMarks.has(key)) {
      return false;
    }
    BrowserGateHosts.pendingMarks.delete(key);
    logInfo(`浏览器门：host ${key} 的待重验标记已被证伪删除（普通路线在该 host 实际出活，非浏览器门站点）`);
    BrowserGateHosts.saveToDisk();
    return true;
  }

  static dropPendingByUrl(url: string): boolean {
    return BrowserGateHosts.dropPending(BrowserGateHosts.hostOf(url));
  }

  static playlistRouteAt(host: string): number {
    return BrowserGateHosts.playlistRoute.get(host.toLowerCase()) ?? 0;
  }

  static notePlaylistRoute(host: string): void {
    const key: string = host.toLowerCase();
    if (key.length === 0) { return; }
    BrowserGateHosts.playlistRoute.set(key, Date.now());
    BrowserGateHosts.saveToDisk();
  }

  static dropPlaylistRoute(host: string): void {
    if (BrowserGateHosts.playlistRoute.delete(host.toLowerCase())) {
      BrowserGateHosts.saveToDisk();
    }
  }

  static playlistFetchRouteAt(host: string): number {
    return BrowserGateHosts.playlistFetchRoute.get(host.toLowerCase()) ?? 0;
  }

  static notePlaylistFetchRoute(host: string): void {
    const key: string = host.toLowerCase();
    if (key.length === 0) { return; }
    BrowserGateHosts.playlistFetchRoute.set(key, Date.now());
    BrowserGateHosts.saveToDisk();
  }

  static dropPlaylistFetchRoute(host: string): void {
    if (BrowserGateHosts.playlistFetchRoute.delete(host.toLowerCase())) {
      BrowserGateHosts.saveToDisk();
    }
  }

  private static loadFromDisk(): void {
    if (BrowserGateHosts.filePath.length === 0) {
      return;
    }
    try {
      if (!fs.accessSync(BrowserGateHosts.filePath)) {
        return;
      }
      const stat: fs.Stat = fs.statSync(BrowserGateHosts.filePath);
      if (stat.size <= 0) {
        return;
      }
      const f: fs.File = fs.openSync(BrowserGateHosts.filePath, fs.OpenMode.READ_ONLY);
      let buf: ArrayBuffer;
      try {
        buf = new ArrayBuffer(stat.size);
        readFullyExact(f.fd, buf);
      } finally {
        fs.closeSync(f);
      }
      const text: string = new util.TextDecoder().decodeToString(new Uint8Array(buf));
      const parsed: Record<string, Object> = JSON.parse(text) as Record<string, Object>;
      const hosts: Record<string, Object> | undefined =
        parsed['hosts'] as Record<string, Object> | undefined;
      const version: number = Number(parsed['version']);
      if (version === 2) {
        if (hosts) {
          for (const key of Object.keys(hosts)) {
            const ts: number = Number(hosts[key]);
            BrowserGateHosts.marks.set(key.toLowerCase(), isNaN(ts) ? 0 : ts);
          }
        }
        const pending: Record<string, Object> | undefined =
          parsed['pending'] as Record<string, Object> | undefined;
        if (pending) {
          for (const key of Object.keys(pending)) {
            const ts: number = Number(pending[key]);
            BrowserGateHosts.pendingMarks.set(key.toLowerCase(), isNaN(ts) ? 0 : ts);
          }
        }
      } else if (hosts) {
        // r555：旧格式（无 version）存量标一律降为待重验——旧口径下
        // 任务级双 403 即可沉淀，证据不足以支撑快路径；不删除：真门
        // 控站的任务在本进程内靠任务级证据门进旁听、探针实证后转正
        // 回已确认（见 CdpPassiveSniffer 探针落账与文件头注）。
        for (const key of Object.keys(hosts)) {
          const ts: number = Number(hosts[key]);
          BrowserGateHosts.pendingMarks.set(key.toLowerCase(), isNaN(ts) ? 0 : ts);
        }
        if (BrowserGateHosts.pendingMarks.size > 0) {
          logInfo(`浏览器门：已载入 ${BrowserGateHosts.pendingMarks.size} 个旧 host 标记，r555 起降为待重验（不再凭其跳过试错；真门控站经探针实证自动转正，普通站普通路线出活即证伪删除）`);
        }
      }
      const route: Record<string, Object> | undefined =
        parsed['playlistRoute'] as Record<string, Object> | undefined;
      if (route) {
        for (const key of Object.keys(route)) {
          const ts: number = Number(route[key]);
          if (!isNaN(ts) && Date.now() - ts < 1800000) {
            BrowserGateHosts.playlistRoute.set(key.toLowerCase(), ts);
          }
        }
      }
      const fetchRoute: Record<string, Object> | undefined =
        parsed['playlistFetchRoute'] as Record<string, Object> | undefined;
      if (fetchRoute) {
        for (const key of Object.keys(fetchRoute)) {
          const ts: number = Number(fetchRoute[key]);
          if (!isNaN(ts) && Date.now() - ts < 1800000) {
            BrowserGateHosts.playlistFetchRoute.set(key.toLowerCase(), ts);
          }
        }
      }
      if (BrowserGateHosts.marks.size > 0) {
        logInfo(`浏览器门：已载入 ${BrowserGateHosts.marks.size} 个已确认 host 标记`);
      }
      // r611：路线记忆载入数打一行——此前无日志，跨重启是否生效无从判读
      if (BrowserGateHosts.playlistRoute.size > 0) {
        logInfo(`浏览器门：已载入 ${BrowserGateHosts.playlistRoute.size} 条清单前置链路线记忆（30 分钟内有效）`);
      }
      if (BrowserGateHosts.playlistFetchRoute.size > 0) {
        logInfo(`浏览器门：已载入 ${BrowserGateHosts.playlistFetchRoute.size} 条宿主链跳过 CDP 路线记忆（30 分钟内有效）`);
      }
    } catch (e) {
      // 读不到按无标记处理：最多退回逐任务发现流程，绝不因此失败
      logWarn(`浏览器门：host 标记记录读取失败（按无记录处理）: ${(e as Error).message}`);
    }
  }

  private static saveToDisk(): void {
    if (BrowserGateHosts.filePath.length === 0) {
      return;
    }
    try {
      const hosts: Record<string, number> = {};
      BrowserGateHosts.marks.forEach((ts: number, host: string) => {
        hosts[host] = ts;
      });
      const pending: Record<string, number> = {};
      BrowserGateHosts.pendingMarks.forEach((ts: number, host: string) => {
        pending[host] = ts;
      });
      const route: Record<string, number> = {};
      BrowserGateHosts.playlistRoute.forEach((ts: number, host: string) => {
        route[host] = ts;
      });
      const fetchRoute: Record<string, number> = {};
      BrowserGateHosts.playlistFetchRoute.forEach((ts: number, host: string) => {
        fetchRoute[host] = ts;
      });
      const root: Record<string, Object> = { 'version': 2, 'hosts': hosts, 'pending': pending, 'playlistRoute': route, 'playlistFetchRoute': fetchRoute };
      // 写同目录临时文件、完整写入关闭后原子替换，写入失败/进程中断不破坏原有记录
      const tmpPath: string = `${BrowserGateHosts.filePath}.tmp`;
      try {
        const f: fs.File = fs.openSync(tmpPath,
          fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.READ_WRITE);
        try {
          writeTextFully(f.fd, JSON.stringify(root));
        } finally {
          fs.closeSync(f);
        }
        fs.renameSync(tmpPath, BrowserGateHosts.filePath);
      } catch (e) {
        try {
          if (fs.accessSync(tmpPath)) {
            fs.unlinkSync(tmpPath);
          }
        } catch (cleanupError) {
          logWarn(`浏览器门：host 临时文件清理失败: ${(cleanupError as Error).message}`);
        }
        throw e as Error;
      }
    } catch (e) {
      logWarn(`浏览器门：host 标记落盘失败（本进程内仍生效）: ${(e as Error).message}`);
    }
  }
}
