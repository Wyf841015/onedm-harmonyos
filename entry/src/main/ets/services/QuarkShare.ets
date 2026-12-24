/**
 * 夸克网盘分享链接解析（r880 新增）。
 * 分享页是 JS 壳，通用嗅探只能抓到占位图；本适配器走分享页同款接口：
 * sharepage/token 换 stoken → sharepage/detail 递归列文件先出候选
 * （名称/大小精确）→ 勾选后 sharepage/rich_text/preview 懒取直链。
 * 2026-12-22 本地实测：免登录可列目录、取直链，CDN Range 206 正常；
 * file/download 匿名 401 require login，不走转存路线。
 * stoken/fid_token/直链只在内存，日志只记计数/文件名/大小。
 * 需提取码时链接带 ?pwd=xxxx 即可；取不到直链明确报错，不假装成功。
 */
import util from '@ohos.util';
import { HttpClient, RawHttpResponse } from '../utils/HttpClient';
import { formatSize } from '../utils/UrlUtils';
import { logInfo, logWarn } from '../utils/Logger';
import { LOGIN_HINT_QUARK, logLoginHint } from '../utils/LoginHints';
import { PageMediaCandidate, PageMediaResult } from './PageMediaProbe';
import { QualityOption } from './QualityProbe';

function asRecord(v: Object | undefined): Record<string, Object> | null {
  if (v === undefined || v === null || typeof v !== 'object' || Array.isArray(v)) {
    return null;
  }
  return v as Record<string, Object>;
}
function asString(v: Object | undefined): string {
  return typeof v === 'string' ? v : '';
}
function asNumber(v: Object | undefined): number {
  if (typeof v === 'number' && Number.isFinite(v)) {
    return v;
  }
  if (typeof v === 'string') {
    const n: number = parseFloat(v);
    return Number.isFinite(n) ? n : 0;
  }
  return 0;
}
function asBool(v: Object | undefined): boolean {
  return v === true;
}
function bodyJson(resp: RawHttpResponse): Record<string, Object> | null {
  try {
    const text: string = new util.TextDecoder().decodeToString(new Uint8Array(resp.body));
    return asRecord(JSON.parse(text) as Object);
  } catch (e) {
    return null;
  }
}

const UA: string = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 ' +
  '(KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36';
const API_HOST: string = 'https://drive-pc.quark.cn';
const PREVIEW_HOST: string = 'https://drive.quark.cn';

interface TokenBody { pwd_id: string; passcode: string; }
class QueueItem {
  fid: string = '0';
  depth: number = 0;
  prefix: string = '';
}

export class QuarkShare {
  static isShareHost(host: string): boolean {
    const h: string = (host ?? '').toLowerCase();
    return h === 'pan.quark.cn' || h.endsWith('.pan.quark.cn');
  }

  private pwdId: string = '';
  private passcode: string = '';
  private stoken: string = '';
  /** fid → share_fid_token（只在内存） */
  private fidTokens: Map<string, string> = new Map<string, string>();
  /** 最近一次失败原因（给 UI 明确提示用） */
  lastError: string = '';

  private static sessions: Map<string, QuarkShare> = new Map<string, QuarkShare>();

  static isLazyUrl(url: string): boolean {
    return url.startsWith('quark://share/');
  }

  private headers(): Record<string, string> {
    return {
      'User-Agent': UA,
      'Content-Type': 'application/json',
      'Referer': 'https://pan.quark.cn/'
    };
  }

  private async fetchToken(): Promise<boolean> {
    const body: TokenBody = { pwd_id: this.pwdId, passcode: this.passcode };
    const resp: RawHttpResponse = await HttpClient.fetchRaw(
      `${API_HOST}/1/clouddrive/share/sharepage/token?pr=ucpro&fr=pc`,
      'POST', this.headers(), JSON.stringify(body), 0);
    const data: Record<string, Object> | null = bodyJson(resp);
    const inner: Record<string, Object> | null =
      data !== null ? asRecord(data['data']) : null;
    const stoken: string = inner !== null ? asString(inner['stoken']) : '';
    if (stoken.length === 0) {
      const code: number = data !== null ? asNumber(data['code']) : -1;
      const msg: string = data !== null ? asString(data['message']) : '';
      logWarn(`[r880] quark token failed HTTP ${resp.code} code=${code} msg=${msg}`);
      if (!(/passcode|password|提取码|密码/i.test(msg) || code === 41006)) {
        logLoginHint(LOGIN_HINT_QUARK);
      }
      this.lastError = /passcode|password|提取码|密码/i.test(msg) || code === 41006 ?
        '该分享需要提取码，请把提取码加到链接后重试（如链接后加 ?pwd=提取码）' :
        `夸克分享解析失败：${LOGIN_HINT_QUARK}`;
      return false;
    }
    this.stoken = stoken;
    return true;
  }

  private async detail(pdirFid: string, page: number):
    Promise<Record<string, Object>[] | null> {
    const q: string = `pr=ucpro&fr=pc&pwd_id=${encodeURIComponent(this.pwdId)}` +
      `&stoken=${encodeURIComponent(this.stoken)}` +
      `&pdir_fid=${encodeURIComponent(pdirFid)}&force=0&_page=${page}&_size=50` +
      `&_fetch_banner=0&_fetch_share=0&_fetch_total=1` +
      `&_sort=${encodeURIComponent('file_type:asc,file_name:asc')}`;
    const resp: RawHttpResponse = await HttpClient.fetchRaw(
      `${API_HOST}/1/clouddrive/share/sharepage/detail?${q}`,
      'GET', this.headers(), '', 0);
    const data: Record<string, Object> | null = bodyJson(resp);
    const inner: Record<string, Object> | null =
      data !== null ? asRecord(data['data']) : null;
    if (inner === null || (data !== null && asNumber(data['code']) !== 0)) {
      logWarn(`[r880] quark detail failed HTTP ${resp.code} ` +
        `code=${data !== null ? asNumber(data['code']) : -1}`);
      return null;
    }
    const listRaw: Object | undefined = inner['list'];
    const list: Object[] = Array.isArray(listRaw) ? listRaw as Object[] : [];
    const out: Record<string, Object>[] = [];
    for (const raw of list) {
      const rec: Record<string, Object> | null = asRecord(raw);
      if (rec !== null) {
        out.push(rec);
      }
    }
    return out;
  }

  static async resolve(shareUrl: string,
    isCancelled: () => boolean = (): boolean => false): Promise<PageMediaResult | null> {
    const m: RegExpExecArray | null = /\/s\/([A-Za-z0-9_-]+)/.exec(shareUrl);
    if (m === null) {
      return null;
    }
    const pwdMatch: RegExpExecArray | null = /[?&](?:pwd|passcode)=([^&#]+)/.exec(shareUrl);
    const self: QuarkShare = new QuarkShare();
    self.pwdId = m[1];
    self.passcode = pwdMatch !== null ? decodeURIComponent(pwdMatch[1]) : '';
    try {
      if (!await self.fetchToken()) {
        const failed: PageMediaResult = new PageMediaResult();
        failed.pageUrl = shareUrl;
        failed.noteText = self.lastError;
        return failed;
      }
      const result: PageMediaResult = new PageMediaResult();
      result.pageUrl = shareUrl;
      const queue: QueueItem[] = [new QueueItem()];
      let requests: number = 0;
      let scanned: number = 0;
      while (!isCancelled() && queue.length > 0 && requests < 60 &&
        scanned < 2000 && result.candidates.length < 200) {
        const current: QueueItem = queue.shift() as QueueItem;
        let page: number = 1;
        let more: boolean = true;
        while (!isCancelled() && more && requests < 60 &&
          scanned < 2000 && result.candidates.length < 200) {
          requests++;
          const list: Record<string, Object>[] | null =
            await self.detail(current.fid, page);
          if (list === null) {
            return result.candidates.length > 0 ? result : null;
          }
          more = list.length >= 50;
          page++;
          for (const file of list) {
            scanned++;
            const fid: string = asString(file['fid']);
            const name: string = asString(file['file_name']);
            if (fid.length === 0 || name.length === 0) {
              continue;
            }
            const fidToken: string = asString(file['share_fid_token']);
            if (fidToken.length > 0) {
              self.fidTokens.set(fid, fidToken);
            }
            if (asBool(file['dir'])) {
              if (current.depth < 5) {
                const sub: QueueItem = new QueueItem();
                sub.fid = fid;
                sub.depth = current.depth + 1;
                sub.prefix = `${current.prefix}${name}/`;
                queue.push(sub);
              }
              continue;
            }
            if (result.candidates.length < 200) {
              QuarkShare.pushCandidate(file, self.pwdId, current.prefix, result);
            }
          }
        }
      }
      if (isCancelled()) {
        logWarn('[r880] quark resolve cancelled, discard');
        return null;
      }
      QuarkShare.sessions.set(self.pwdId, self);
      if (result.candidates.length === 0) {
        logWarn(`[r880] quark no candidates scanned=${scanned}`);
        const failed: PageMediaResult = new PageMediaResult();
        failed.pageUrl = shareUrl;
        logLoginHint(LOGIN_HINT_QUARK);
        failed.noteText = `夸克分享里没有可下载文件。${LOGIN_HINT_QUARK}`;
        return failed;
      }
      result.title = '夸克网盘';
      logInfo(`[r880] quark ok candidates=${result.candidates.length} ` +
        `scanned=${scanned} requests=${requests}`);
      return result;
    } catch (e) {
      logWarn(`[r880] quark failed: ${(e as Error).message}`);
      return null;
    }
  }

  private static pushCandidate(file: Record<string, Object>, pwdId: string,
    prefix: string, result: PageMediaResult): void {
    const fid: string = asString(file['fid']);
    const name: string = asString(file['file_name']);
    const size: number = asNumber(file['size']);
    const dot: number = name.lastIndexOf('.');
    const ext: string = dot > 0 ? name.substring(dot + 1).toLowerCase() : '';
    const candidate: PageMediaCandidate = new PageMediaCandidate();
    candidate.url = `quark://share/${pwdId}/${fid}`;
    candidate.fileName = name;
    candidate.title = name;
    candidate.format = ext;
    candidate.estimatedBytes = size;
    candidate.sizeExact = size > 0;
    candidate.durationSec = asNumber(file['duration']);
    candidate.mainVideo = ['mp4', 'mkv', 'mov', 'webm', 'avi', 'flv', 'ts', 'm4v']
      .includes(ext);
    candidate.isAudio = ['mp3', 'm4a', 'aac', 'flac', 'wav', 'ogg', 'opus']
      .includes(ext);
    candidate.kind = candidate.mainVideo ? 'video' :
      (candidate.isAudio ? 'audio' : '');
    const option: QualityOption = new QualityOption();
    option.key = `${result.candidates.length}`;
    option.groupKey = `quark:${fid}`;
    option.estimatedBytes = size;
    option.label = prefix + name;
    option.subLabel = `${ext.length > 0 ? ext.toUpperCase() + ' · ' : ''}` +
      `${size > 0 ? formatSize(size) : '大小待下载时确认'}`;
    result.candidates.push(candidate);
    result.options.push(option);
  }

  /** 勾选后懒取直链：rich_text/preview 免登录取 download_url 回填候选 */
  static async fetchDirectLink(candidate: PageMediaCandidate): Promise<boolean> {
    const m: RegExpExecArray | null =
      /^quark:\/\/share\/([A-Za-z0-9_-]+)\/([A-Za-z0-9_-]+)$/.exec(candidate.url);
    if (m === null) {
      return candidate.url.startsWith('https://');
    }
    const pwdId: string = m[1];
    const fid: string = m[2];
    let self: QuarkShare | undefined = QuarkShare.sessions.get(pwdId);
    if (self === undefined || self.stoken.length === 0 ||
      !self.fidTokens.has(fid)) {
      // 会话丢失（进程重启等）：重走 token+列表找回 fid_token
      const rebuilt: PageMediaResult | null =
        await QuarkShare.resolve(`https://pan.quark.cn/s/${pwdId}`);
      self = QuarkShare.sessions.get(pwdId);
      if (rebuilt === null || self === undefined || !self.fidTokens.has(fid)) {
        logWarn(`[r880] quark lazy session rebuild failed name=${candidate.fileName}`);
        return false;
      }
    }
    const q: string = `pr=ucpro&fr=h5&pwd_id=${encodeURIComponent(pwdId)}` +
      `&stoken=${encodeURIComponent(self.stoken)}&fid=${encodeURIComponent(fid)}` +
      `&fid_token=${encodeURIComponent(self.fidTokens.get(fid) as string)}`;
    const resp: RawHttpResponse = await HttpClient.fetchRaw(
      `${PREVIEW_HOST}/1/clouddrive/share/sharepage/rich_text/preview?${q}`,
      'GET', self.headers(), '', 0);
    const data: Record<string, Object> | null = bodyJson(resp);
    const inner: Record<string, Object> | null =
      data !== null ? asRecord(data['data']) : null;
    const url: string = inner !== null ? asString(inner['download_url']) : '';
    if (!url.startsWith('https://')) {
      logWarn(`[r880] quark lazy no link HTTP ${resp.code} ` +
        `code=${data !== null ? asNumber(data['code']) : -1} name=${candidate.fileName}`);
      return false;
    }
    candidate.url = url;
    const size: number = inner !== null ? asNumber(inner['size']) : 0;
    if (size > 0) {
      candidate.estimatedBytes = size;
      candidate.sizeExact = true;
    }
    logInfo(`[r880] quark lazy ok name=${candidate.fileName} size=${candidate.estimatedBytes}`);
    return true;
  }
}
