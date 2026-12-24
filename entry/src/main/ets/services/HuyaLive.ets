/**
 * 虎牙直播档位解析（r751 恢复，第7批分片C）。
 *
 * 虎牙嗅探到的流常是默认档（超清），原画档在房间页 HTML 的
 * sDisplayName / iBitRate 列表里（第一项即最高档）。拉房间页解析
 * 档位名与默认码率，供画质确认把嗅探候选标注/校准到真实档位；
 * 拉取或解析失败一律返回空结果，调用方保留嗅探候选不降级。
 */
import util from '@ohos.util';
import { HttpClient } from '../utils/HttpClient';
import { HashUtil } from './HashUtil';
import { logInfo, logWarn } from '../utils/Logger';

/** r933：一档虎牙直播 FLV：rateName 档位名，url 直链（https）。 */
export class HuyaLiveRate {
  rateName: string = '';
  url: string = '';
}

/** r933：一次虎牙直播间查询结果（本地解析/断流刷新共用）。 */
export class HuyaLiveInfo {
  error: string = '';
  ended: boolean = false;
  title: string = '';
  author: string = '';
  cover: string = '';
  rates: HuyaLiveRate[] = [];
}

function asRecord(v: Object | undefined): Record<string, Object> | null {
  if (v === undefined || v === null || typeof v !== 'object' || Array.isArray(v)) {
    return null;
  }
  return v as Record<string, Object>;
}

function asText(v: Object | undefined): string {
  return typeof v === 'string' ? v : '';
}

function asNum(v: Object | undefined): number {
  return typeof v === 'number' && Number.isFinite(v) ? v : 0;
}

/** fetchRateInfo 的结果：topName 为最高档名，names 为全部档位名（去重、页面序）。 */
export class HuyaRateInfo {
  topName: string = '';
  names: string[] = [];
  defaultBitRate: number = 0;
}

export class HuyaLive {
  /** 从虎牙房间页 URL 抠房间号（纯数字路径）；不是虎牙房间页返回空串。 */
  static roomIdOf(url: string): string {
    const m: RegExpExecArray | null =
      new RegExp('^https?://(?:(?:m|www)\\.)?huya\\.com/(\\d+)(?:[/?#]|$)', 'i').exec(url);
    return m ? m[1] : '';
  }

  /** r950：别名房间（huya.com/chuhe）单段别名；保留段/数字号返回空串。 */
  static aliasOf(url: string): string {
    const m: RegExpExecArray | null =
      new RegExp('^https?://(?:(?:m|www)\\.)?huya\\.com/([A-Za-z0-9_-]+)(?:[/?#]|$)', 'i').exec(url);
    if (!m || /^\d+$/.test(m[1])) {
      return '';
    }
    const reserved: string[] = ['g', 'l', 'video', 'search', 'my', 'subscribe',
      'history', 'download', 'login', 'register', 'index', 'rank', 'match'];
    return reserved.includes(m[1].toLowerCase()) ? '' : m[1];
  }

  /** r950：数字号或别名房间页都算直播内容页（剪贴板/分流判定）。 */
  static isRoomUrl(url: string): boolean {
    return HuyaLive.roomIdOf(url).length > 0 || HuyaLive.aliasOf(url).length > 0;
  }

  /**
   * r950：URL 换数字房间号——数字号直用；别名拉 www 房间页抠
   * "profileRoom":数字（与服务器 parseHuya 同口径，楚河=998）。
   * 抠不到返回空串，调用方如实报错不降级嗅探。
   */
  static async resolveRoomId(url: string): Promise<string> {
    const numeric: string = HuyaLive.roomIdOf(url);
    if (numeric.length > 0) {
      return numeric;
    }
    const alias: string = HuyaLive.aliasOf(url);
    if (alias.length === 0) {
      return '';
    }
    try {
      const html: string = await HttpClient.fetchText(`https://www.huya.com/${alias}`, {
        'Referer': 'https://www.huya.com/',
        'User-Agent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) ' +
          'AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Safari/537.36'
      });
      const pm: RegExpExecArray | null =
        new RegExp('"profileRoom"\\s*:\\s*(\\d+)').exec(html);
      if (pm) {
        logInfo(`[r950] huya alias=${alias} room=${pm[1]}`);
        return pm[1];
      }
      logWarn(`[r950] huya alias=${alias} profileRoom 未找到 htmlLen=${html.length}`);
    } catch (e) {
      logWarn(`[r950] huya alias=${alias} resolve failed: ${(e as Error).message}`);
    }
    return '';
  }

  /** 房间页地址（候选/任务 referer 口径，与服务器一致）。 */
  static roomUrl(roomId: string): string {
    return `https://www.huya.com/${roomId}`;
  }

  /**
   * r933：查直播间并组全部档位 FLV 直链——免登录 mp profileRoom
   * 接口（与服务器 worker.js parseHuya 同口径）：liveStatus/
   * realLiveStatus 非 ON 判已结束；直链 sFlvUrl/sStreamName.flv
   * ?sFlvAntiCode&ratio=<档位码率>，升 https。失败 error 带原因，
   * 不抛错。本地解析与断流刷新共用。
   */
  static async fetchInfo(roomId: string): Promise<HuyaLiveInfo> {
    const out: HuyaLiveInfo = new HuyaLiveInfo();
    let root: Record<string, Object> | null = null;
    try {
      const text: string = await HttpClient.fetchText(
        `https://mp.huya.com/cache.php?m=Live&do=profileRoom&roomid=${roomId}`, {
          'Referer': HuyaLive.roomUrl(roomId),
          'User-Agent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) ' +
            'AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Safari/537.36'
        });
      root = asRecord(JSON.parse(text) as Object);
    } catch (e) {
      out.error = `虎牙直播间信息获取失败：${(e as Error).message}`;
      logWarn(`[r933] huya live info failed room=${roomId} msg=${(e as Error).message}`);
      return out;
    }
    const data: Record<string, Object> | null =
      root ? asRecord(root['data']) : null;
    if (!data || asNum(root ? root['status'] : undefined) !== 200) {
      out.ended = true;
      out.error = '虎牙直播间不存在/未开播';
      return out;
    }
    if (asText(data['liveStatus']) !== 'ON' &&
      asText(data['realLiveStatus']) !== 'ON') {
      out.ended = true;
      out.error = '虎牙直播已结束/未开播';
      logInfo(`[r933] huya live ended room=${roomId}`);
      return out;
    }
    const live: Record<string, Object> | null = asRecord(data['liveData']);
    const prof: Record<string, Object> | null = asRecord(data['profileInfo']);
    out.title = live ? asText(live['roomName']).trim() : '';
    if (out.title.length === 0 && live) {
      out.title = asText(live['introduction']).trim();
    }
    out.author = prof ? asText(prof['nick']).trim() : '';
    if (out.author.length === 0 && live) {
      out.author = asText(live['nick']).trim();
    }
    out.cover = live ? asText(live['screenshot']) : '';
    const stream: Record<string, Object> | null = asRecord(data['stream']);
    const flv: Record<string, Object> | null =
      stream ? asRecord(stream['flv']) : null;
    const ratesRaw: Object | undefined = flv ? flv['rateArray'] : undefined;
    const rateItems: Object[] = Array.isArray(ratesRaw) ? ratesRaw as Object[] : [];
    const rateDefs: HuyaLiveRate[] = [];
    for (const item of rateItems) {
      const rec: Record<string, Object> | null = asRecord(item);
      if (rec && asText(rec['sDisplayName']).length > 0) {
        const def: HuyaLiveRate = new HuyaLiveRate();
        def.rateName = asText(rec['sDisplayName']);
        def.url = `${asNum(rec['iBitRate'])}`;
        rateDefs.push(def);
      }
    }
    if (rateDefs.length === 0) {
      const def: HuyaLiveRate = new HuyaLiveRate();
      def.rateName = '原画';
      def.url = '0';
      rateDefs.push(def);
    }
    // r934 参考 streamlink huya 插件：mp 接口 anti-code(ctype=tars_mp)
    // 直拉 FLV 约1秒被 CDN 切断；改拉房间网页 stream 数据
    // (ctype=huya_live) 并按 streamlink 算法重签名
    // (uid/seqid/u/sdk_sid/t=100/ver=1/sv/codec=264/ratio)，
    // 优先 AL/HS 线路（TX ratio=0 回404），实测持续拉流不断。
    const webRates: HuyaLiveRate[] =
      await HuyaLive.webSignedRates(roomId, rateDefs);
    if (webRates.length > 0) {
      out.rates = webRates;
      logInfo(`[r934] huya web-signed rates=${webRates.length} room=${roomId}`);
      return out;
    }
    const basesRaw: Object | undefined = stream ? stream['baseSteamInfoList'] : undefined;
    const bases: Object[] = Array.isArray(basesRaw) ? basesRaw as Object[] : [];
    let base: Record<string, Object> | null = null;
    let bestPri: number = -999;
    for (const item of bases) {
      const rec: Record<string, Object> | null = asRecord(item);
      if (rec && asText(rec['sFlvUrl']).startsWith('http') &&
        asText(rec['sStreamName']).length > 0) {
        const pri: number = asNum(rec['iWebPriorityRate']);
        if (base === null || pri > bestPri) {
          base = rec;
          bestPri = pri;
        }
      }
    }
    if (!base) {
      out.error = '虎牙直播未给出可录制的 FLV 直链';
      return out;
    }
    const baseRec: Record<string, Object> = base;
    const suffix: string = asText(baseRec['sFlvUrlSuffix']).length > 0 ?
      asText(baseRec['sFlvUrlSuffix']) : 'flv';
    const anti: string = asText(baseRec['sFlvAntiCode']);
    for (const def of rateDefs) {
      const bit: number = parseInt(def.url, 10);
      let u: string = `${asText(baseRec['sFlvUrl'])}/${asText(baseRec['sStreamName'])}.${suffix}`;
      if (u.startsWith('http://')) {
        u = 'https://' + u.substring(7);
      }
      if (anti.length > 0) {
        u += `?${anti}`;
      }
      if (bit > 0) {
        u += `${anti.length > 0 ? '&' : '?'}ratio=${bit}`;
      }
      const rate: HuyaLiveRate = new HuyaLiveRate();
      rate.rateName = def.rateName;
      rate.url = u;
      out.rates.push(rate);
    }
    logInfo(`[r933] huya live info room=${roomId} rates=${out.rates.length}`);
    return out;
  }


  /** r934 streamlink 式网页签名取流，失败回空数组走 mp 兜底。 */
  static async webSignedRates(roomId: string,
    rateDefs: HuyaLiveRate[]): Promise<HuyaLiveRate[]> {
    try {
      const html: string = await HttpClient.fetchText(HuyaLive.roomUrl(roomId), {
        'Referer': 'https://www.huya.com/',
        'User-Agent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) ' +
          'AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Safari/537.36'
      });
      const infos: Record<string, Object>[] = [];
      // r935：sCdnType 与 sStreamName 间隔 iIsMaster/lChannelId 等
      // 字段（真机实证原正则 0 命中、静默回落 mp 致 1 秒断）
      const re: RegExp = new RegExp(
        '"sCdnType":"([^"]+)"[^{]*?"sStreamName":"([^"]+)"[^{]*?"sFlvUrl":"([^"]+)"[^{]*?"sFlvUrlSuffix":"([^"]*)"[^{]*?"sFlvAntiCode":"([^"]+)"', 'g');
      let m: RegExpExecArray | null = re.exec(html);
      while (m !== null) {
        const rec: Record<string, Object> = {};
        rec['cdn'] = m[1];
        rec['name'] = m[2];
        rec['flvUrl'] = m[3].replace(/\\\//g, '/');
        rec['suffix'] = m[4].length > 0 ? m[4] : 'flv';
        rec['anti'] = m[5].replace(/&amp;/g, '&');
        infos.push(rec);
        m = re.exec(html);
      }
      if (infos.length === 0) {
        logWarn(`[r935] huya web no-stream htmlLen=${html.length} ` +
          `cdnHits=${html.split('sCdnType').length - 1}`);
        return [];
      }
      let pick: Record<string, Object> = infos[0];
      for (const rec of infos) {
        if (asText(rec['cdn']) !== 'TX') {
          pick = rec;
          break;
        }
      }
      const anti: string = asText(pick['anti']);
      const paramOf = (key: string): string => {
        const mm: RegExpExecArray | null =
          new RegExp(`(?:^|&)${key}=([^&]*)`).exec(anti);
        return mm ? decodeURIComponent(mm[1]) : '';
      };
      const fm: string = paramOf('fm');
      const fsParam: string = paramOf('fs');
      const ctype: string = paramOf('ctype').length > 0 ? paramOf('ctype') : 'huya_live';
      const wsTime: string = paramOf('wsTime');
      if (fm.length === 0 || wsTime.length === 0) {
        logWarn(`[r935] huya web no-fm cdn=${asText(pick['cdn'])}`);
        return [];
      }
      const decoded: Uint8Array = new util.Base64Helper().decodeSync(fm);
      let prefix: string = '';
      for (let i: number = 0; i < decoded.length; i++) {
        const ch: string = String.fromCharCode(decoded[i]);
        if (ch === '_') {
          break;
        }
        prefix += ch;
      }
      const streamName: string = asText(pick['name']);
      const out: HuyaLiveRate[] = [];
      for (const def of rateDefs) {
        const bit: number = parseInt(def.url, 10);
        const uid: number = 12340000 + Math.floor(Math.random() * 10000);
        const conv: number = ((uid << 8) | (uid >>> 24)) >>> 0;
        const ts: number = Date.now();
        const seqid: number = uid + ts;
        const hash: string = await HashUtil.md5Text(`${seqid}|${ctype}|100`);
        const secret: string = await HashUtil.md5Text(
          `${prefix}_${conv}_${streamName}_${hash}_${wsTime}`);
        let baseUrl: string = `${asText(pick['flvUrl'])}/${streamName}.${asText(pick['suffix'])}`;
        if (baseUrl.startsWith('http://')) {
          baseUrl = 'https://' + baseUrl.substring(7);
        }
        const rate: HuyaLiveRate = new HuyaLiveRate();
        rate.rateName = def.rateName;
        rate.url = `${baseUrl}?wsSecret=${secret}&wsTime=${wsTime}` +
          `&ctype=${ctype}&fs=${fsParam}&seqid=${seqid}&u=${conv}` +
          `&sdk_sid=${ts}&ratio=${bit}&t=100&ver=1&sv=2401090219&codec=264`;
        out.push(rate);
      }
      logInfo(`[r934] huya web cdn=${asText(pick['cdn'])} rates=${out.length}`);
      return out;
    } catch (e) {
      logWarn(`[r934] huya web-signed failed: ${(e as Error).message}`);
      return [];
    }
  }

  /**
   * 拉房间页解析档位：sDisplayName 列表（去重保序）+ 默认码率
   * （iWebDefaultBitRate 优先，缺了用 iDefaultLiveStreamBitRate）。
   * 无结果/拉取失败返回空 HuyaRateInfo（topName 为空）。
   */
  static async fetchRateInfo(roomId: string): Promise<HuyaRateInfo> {
    const empty: HuyaRateInfo = new HuyaRateInfo();
    try {
      const headers: Record<string, string> = {
        'Referer': `https://www.huya.com/${roomId}`,
        'User-Agent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) ' +
          'AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Safari/537.36'
      };
      const html: string = await HttpClient.fetchText(`https://www.huya.com/${roomId}`, headers);
      const names: string[] = [];
      const re: RegExp = new RegExp('"sDisplayName":"([^"]+)","iBitRate":(-?\\d+)', 'g');
      let m: RegExpExecArray | null = re.exec(html);
      while (m !== null) {
        if (!names.includes(m[1])) {
          names.push(m[1]);
        }
        m = re.exec(html);
      }
      let defaultBitRate: number = 0;
      const webDefault: RegExpExecArray | null =
        new RegExp('"iWebDefaultBitRate":(\\d+)').exec(html);
      const liveDefault: RegExpExecArray | null =
        new RegExp('"iDefaultLiveStreamBitRate":(\\d+)').exec(html);
      if (webDefault) {
        defaultBitRate = parseInt(webDefault[1], 10);
      } else if (liveDefault) {
        defaultBitRate = parseInt(liveDefault[1], 10);
      }
      if (names.length === 0) {
        logWarn(`虎牙档位解析无结果 rid=${roomId}（页面结构变化/未开播）`);
        return empty;
      }
      logInfo(`虎牙档位 rid=${roomId} 档位=${names.join(',')} 默认码率=${defaultBitRate}kbps`);
      const info: HuyaRateInfo = new HuyaRateInfo();
      info.topName = names[0];
      info.names = names;
      info.defaultBitRate = defaultBitRate;
      return info;
    } catch (e) {
      logWarn(`虎牙档位拉取失败，保留嗅探候选: ${(e as Error).message}`);
      return empty;
    }
  }
}
