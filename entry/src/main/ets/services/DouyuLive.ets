/**
 * 斗鱼直播原画档接口（r751 恢复，第7批分片C）。
 *
 * 嗅探到的斗鱼流常是低档；走斗鱼 web 端加密接口拿全部档位：
 * getEncryption 取 key/rand_str/enc_time/enc_data，rand_str 用
 * md5(rand_str+key) 迭代 enc_time 次，auth=md5(rand+key+rid+ts)，
 * 再 POST getH5PlayV1（rate=0 先拿 multirates 档位表，再逐档
 * rate 拉直链）。候选按 quality（档位名里的 1080p 等）降序、
 * bit 降序。接口失败静默返回空数组，调用方回退嗅探候选。
 *
 * md5 走 HashUtil.md5Text（r751 原口径）。
 */
import util from '@ohos.util';
import { HashUtil } from './HashUtil';
import { HttpClient, RawHttpResponse } from '../utils/HttpClient';
import { logInfo } from '../utils/Logger';

/** multirates 里的一档：name 档位名，rate 接口档位号，bit 码率。 */
export class DouyuRate {
  name: string = '';
  rate: number = 0;
  bit: number = 0;
}

/** 一档可下载候选：url 直链（rtmp_url/rtmp_live 拼接），quality 档位名里的分辨率。 */
export class DouyuRateCandidate {
  url: string = '';
  rateName: string = '';
  quality: number = 0;
  bit: number = 0;
}

/** JSON 值收窄为对象记录；非对象返回 null。 */
function asRecord(v: Object | undefined): Record<string, Object> | null {
  if (v === undefined || v === null || typeof v !== 'object' || Array.isArray(v)) {
    return null;
  }
  return v as Record<string, Object>;
}

/** JSON 值转字符串（null/undefined 为空串，与原版 `${v ?? ''}` 口径一致）。 */
function asText(v: Object | undefined): string {
  return v === undefined || v === null ? '' : `${v}`;
}

export class DouyuLive {
  /** 从斗鱼房间页 URL 抠房间号（纯数字路径）；不是斗鱼房间页返回空串。 */
  static roomIdOf(url: string): string {
    const m: RegExpExecArray | null =
      new RegExp('^https?://(?:m|www)\\.douyu\\.com/(\\d+)(?:[/?#]|$)', 'i').exec(url);
    return m ? m[1] : '';
  }

  /**
   * 拉全部档位候选（最高档在前）。先 rate=0 拿档位表并组最高档
   * 候选，再逐档（最多再拉 4 档）补齐；直链去重。任何一步失败
   * 静默返回空数组。
   */
  static async fetchRateCandidates(roomId: string): Promise<DouyuRateCandidate[]> {
    try {
      const did: string = util.generateRandomUUID(true).split('-').join('');
      const headers: Record<string, string> = {
        'Referer': `https://www.douyu.com/${roomId}`,
        'User-Agent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 ' +
          '(KHTML, like Gecko) Chrome/120.0 Safari/537.36'
      };
      const encText: string = await HttpClient.fetchText(
        `https://www.douyu.com/wgapi/livenc/liveweb/websec/getEncryption?did=${did}`, headers);
      const encRoot: Record<string, Object> | null =
        asRecord(JSON.parse(encText) as Object);
      const encData: Record<string, Object> | null =
        encRoot ? asRecord(encRoot['data']) : null;
      if (!encData) {
        return [];
      }
      const key: string = asText(encData['key']);
      let randStr: string = asText(encData['rand_str']);
      const encTime: number = Number(encData['enc_time'] ?? 0);
      const encPayload: string = asText(encData['enc_data']);
      if (key.length === 0 || randStr.length === 0 || encPayload.length === 0) {
        return [];
      }
      for (let i: number = 0; i < encTime; i++) {
        randStr = await HashUtil.md5Text(randStr + key);
      }
      const ts: number = Math.floor(Date.now() / 1000);
      const auth: string = await HashUtil.md5Text(`${randStr}${key}${roomId}${ts}`);

      const playOnce = async (rate: number): Promise<Record<string, Object> | null> => {
        const body: string = `enc_data=${encodeURIComponent(encPayload)}&tt=${ts}&did=${did}` +
          `&auth=${auth}&cdn=&rate=${rate}&ver=Douyu_new&iar=0&ive=0&prev=1&bs=2`;
        const postHeaders: Record<string, string> = {
          'Referer': headers['Referer'],
          'User-Agent': headers['User-Agent'],
          'Content-Type': 'application/x-www-form-urlencoded'
        };
        const resp: RawHttpResponse = await HttpClient.fetchRaw(
          `https://www.douyu.com/lapi/live/getH5PlayV1/${roomId}`, 'POST', postHeaders, body);
        if (resp.code !== 200) {
          return null;
        }
        const text: string = new util.TextDecoder().decodeToString(new Uint8Array(resp.body));
        const root: Record<string, Object> | null = asRecord(JSON.parse(text) as Object);
        return root ? asRecord(root['data']) : null;
      };

      const first: Record<string, Object> | null = await playOnce(0);
      if (!first) {
        return [];
      }
      const rates: DouyuRate[] = DouyuLive.parseRates(first['multirates']);
      logInfo(`斗鱼接口档位 rid=${roomId} multirates=` +
        rates.map((r: DouyuRate) => `${r.name}(rate=${r.rate},bit=${r.bit})`).join(','));
      const out: DouyuRateCandidate[] = [];
      const topRate: DouyuRate = rates.length > 0 ? rates[0] : new DouyuRate();
      if (rates.length === 0) {
        topRate.name = '原画';
      }
      const top: DouyuRateCandidate | null = DouyuLive.candidateOf(first, topRate);
      if (top) {
        out.push(top);
      }
      for (let i: number = 1; i < rates.length && i < 5; i++) {
        const data: Record<string, Object> | null = await playOnce(rates[i].rate);
        if (!data) {
          continue;
        }
        const cand: DouyuRateCandidate | null = DouyuLive.candidateOf(data, rates[i]);
        if (cand && !out.some((c: DouyuRateCandidate) => c.url === cand.url)) {
          out.push(cand);
        }
      }
      out.sort((a: DouyuRateCandidate, b: DouyuRateCandidate) =>
        (b.quality - a.quality) || (b.bit - a.bit));
      return out;
    } catch (e) {
      logInfo(`斗鱼高清档接口失败，静默回退嗅探: ${(e as Error).message}`);
      return [];
    }
  }

  /** multirates 原始数组清洗为档位表（rate 缺失记 -1 并被过滤掉）。 */
  static parseRates(raw: Object | undefined): DouyuRate[] {
    const out: DouyuRate[] = [];
    if (!Array.isArray(raw)) {
      return out;
    }
    const items: Object[] = raw as Object[];
    for (const item of items) {
      const rec: Record<string, Object> | null = asRecord(item);
      if (!rec) {
        continue;
      }
      const rate: DouyuRate = new DouyuRate();
      rate.name = asText(rec['name']);
      rate.rate = Number(rec['rate'] ?? -1);
      rate.bit = Number(rec['bit'] ?? 0);
      out.push(rate);
    }
    return out.filter((r: DouyuRate) => r.rate >= 0);
  }

  /** 一档的播放数据组候选：直链非 http 或为空返回 null。 */
  static candidateOf(data: Record<string, Object>,
    rate: DouyuRate): DouyuRateCandidate | null {
    const rtmpUrl: string = asText(data['rtmp_url']);
    const rtmpLive: string = asText(data['rtmp_live']);
    if (!rtmpUrl.startsWith('http') || rtmpLive.length === 0) {
      return null;
    }
    const m: RegExpExecArray | null = new RegExp('(\\d{3,4})[pP]').exec(rate.name);
    const cand: DouyuRateCandidate = new DouyuRateCandidate();
    cand.url = `${rtmpUrl}/${rtmpLive}`;
    cand.rateName = rate.name.length > 0 ? rate.name : '原画';
    cand.quality = m ? parseInt(m[1], 10) : 0;
    cand.bit = rate.bit;
    return cand;
  }
}
