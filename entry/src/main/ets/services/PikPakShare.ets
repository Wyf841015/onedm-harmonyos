/**
 * PikPak 分享链接解析（r811 新增）。
 * 通用嗅探只能抓到分享页 og:image 缩略图；本适配器按公开实现
 * （alist pikpak_share 同口径）走官方接口：captcha/init 换令牌 →
 * share/detail 递归列文件先出候选（r812 直链懒取：file_info 只对
 * 用户勾选的文件取，166 文件不再 194 次串行请求撞 30 秒超时）。
 * 视频匿名可下；非视频无直链时勾选后报错跳过（需登录转存）。
 * 令牌与直链只在内存，日志只记计数/文件名/大小。
 */
import util from '@ohos.util';
import { HttpClient, RawHttpResponse } from '../utils/HttpClient';
import { formatSize } from '../utils/UrlUtils';
import { logInfo, logWarn } from '../utils/Logger';
import { LOGIN_HINT_PIKPAK, logLoginHint } from '../utils/LoginHints';
import { HashUtil } from './HashUtil';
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
function bodyJson(resp: RawHttpResponse): Record<string, Object> | null {
  try {
    const text: string = new util.TextDecoder().decodeToString(new Uint8Array(resp.body));
    return asRecord(JSON.parse(text) as Object);
  } catch (e) {
    return null;
  }
}

const CLIENT_ID: string = 'YUMx5nI8ZU8Ap8pm';
const CLIENT_VERSION: string = '2.0.0';
const PACKAGE_NAME: string = 'mypikpak.com';
const ALGORITHMS: string[] = [
  'C9qPpZLN8ucRTaTiUMWYS9cQvWOE', '+r6CQVxjzJV6LCV', 'F', 'pFJRC',
  '9WXYIDGrwTCz2OiVlgZa90qpECPD6olt', '/750aCr4lm/Sly/c', 'RB+DT/gZCrbV', '',
  'CyLsf7hdkIRxRm215hl', '7xHvLi2tOYP0Y92b', 'ZGTXXxu8E/MIWaEDB+Sm/', '1UI3',
  'E7fP5Pfijd+7K+t6Tg/NhuLq0eEUVChpJSkrKxpO', 'ihtqpG6FMt65+Xk+tWUH2',
  'NhXXU9rg4XXdzo7u5o'
];
const UA: string = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 ' +
  '(KHTML, like Gecko) Chrome/117.0.0.0 Safari/537.36';

interface CaptchaMeta { client_version: string; package_name: string; user_id: string; timestamp: string; captcha_sign: string; }
interface CaptchaBody { action: string; captcha_token: string; client_id: string; device_id: string; meta: CaptchaMeta; }
class QueueItem {
  id: string = '';
  depth: number = 0;
  prefix: string = '';
}

export class PikPakShare {
  static isShareHost(host: string): boolean {
    const h: string = (host ?? '').toLowerCase();
    return h === 'mypikpak.com' || h === 'mypikpak.net' ||
      h.endsWith('.mypikpak.com') || h.endsWith('.mypikpak.net');
  }

  private deviceId: string = '';
  private captchaToken: string = '';
  private passCodeToken: string = '';
  private shareId: string = '';
  /** r812：懒取会话（令牌只在内存），候选 url 为 pikpak://share/<id>/<fileId> */
  private static sessions: Map<string, PikPakShare> = new Map<string, PikPakShare>();

  static isLazyUrl(url: string): boolean {
    return url.startsWith('pikpak://share/');
  }

  private headers(): Record<string, string> {
    return {
      'User-Agent': UA,
      'X-Client-ID': CLIENT_ID,
      'X-Device-ID': this.deviceId,
      'X-Captcha-Token': this.captchaToken,
      'Content-Type': 'application/json'
    };
  }

  private async refreshCaptcha(action: string): Promise<boolean> {
    const ts: string = `${Date.now()}`;
    let sign: string = `${CLIENT_ID}${CLIENT_VERSION}${PACKAGE_NAME}${this.deviceId}${ts}`;
    for (const algo of ALGORITHMS) {
      sign = await HashUtil.md5Text(sign + algo);
    }
    const reqBody: CaptchaBody = {
      action: action,
      captcha_token: this.captchaToken,
      client_id: CLIENT_ID,
      device_id: this.deviceId,
      meta: {
        client_version: CLIENT_VERSION,
        package_name: PACKAGE_NAME,
        user_id: '',
        timestamp: ts,
        captcha_sign: `1.${sign}`
      }
    };
    const body: string = JSON.stringify(reqBody);
    const resp: RawHttpResponse = await HttpClient.fetchRaw(
      'https://user.mypikpak.com/v1/shield/captcha/init', 'POST', this.headers(), body, 0);
    const data: Record<string, Object> | null = bodyJson(resp);
    const token: string = data !== null ? asString(data['captcha_token']) : '';
    if (token.length === 0) {
      logWarn(`[r811] pikpak captcha failed HTTP ${resp.code}`);
      return false;
    }
    this.captchaToken = token;
    return true;
  }

  /** GET 接口，error_code=9（令牌过期）刷新后重试一次 */
  private async getJson(url: string, action: string): Promise<Record<string, Object> | null> {
    let resp: RawHttpResponse = await HttpClient.fetchRaw(url, 'GET', this.headers(), '', 0);
    let data: Record<string, Object> | null = bodyJson(resp);
    if (data !== null && asNumber(data['error_code']) === 9) {
      if (await this.refreshCaptcha(action)) {
        resp = await HttpClient.fetchRaw(url, 'GET', this.headers(), '', 0);
        data = bodyJson(resp);
      }
    }
    if (data === null || asNumber(data['error_code']) !== 0) {
      logWarn(`[r811] pikpak api failed HTTP ${resp.code} ` +
        `code=${data !== null ? asNumber(data['error_code']) : -1}`);
      return null;
    }
    return data;
  }

  static async resolve(shareUrl: string,
    isCancelled: () => boolean = (): boolean => false): Promise<PageMediaResult | null> {
    const m: RegExpExecArray | null =
      /\/s\/([A-Za-z0-9_-]+)(?:\/([A-Za-z0-9_-]+))?/.exec(shareUrl);
    if (m === null) {
      return null;
    }
    const shareId: string = m[1];
    const rootId: string = m[2] ?? '';
    const passMatch: RegExpExecArray | null = /[?&](?:pwd|pass_code)=([^&#]+)/.exec(shareUrl);
    const passCode: string = passMatch !== null ? decodeURIComponent(passMatch[1]) : '';
    const self: PikPakShare = new PikPakShare();
    self.shareId = shareId;
    try {
      self.deviceId = await HashUtil.md5Text(`onedm-pikpak-${shareId}`);
      if (!await self.refreshCaptcha('GET:/drive/v1/share/detail')) {
        return null;
      }
      if (passCode.length > 0) {
        const q: string = `share_id=${encodeURIComponent(shareId)}` +
          `&pass_code=${encodeURIComponent(passCode)}&thumbnail_size=SIZE_LARGE&limit=100`;
        const passResp: Record<string, Object> | null = await self.getJson(
          `https://api-drive.mypikpak.com/drive/v1/share?${q}`, 'GET:/drive/v1/share');
        if (passResp !== null) {
          self.passCodeToken = asString(passResp['pass_code_token']);
        }
      }
      const result: PageMediaResult = new PageMediaResult();
      result.pageUrl = shareUrl;
      const queue: QueueItem[] = [];
      const root: QueueItem = new QueueItem();
      root.id = rootId;
      queue.push(root);
      let requests: number = 0;
      let scanned: number = 0;
      let skippedNoLink: number = 0;
      while (!isCancelled() && queue.length > 0 && requests < 100 && scanned < 2000 &&
        result.candidates.length < 200) {
        const current: QueueItem = queue.shift() as QueueItem;
        let pageToken: string = '';
        let firstPage: boolean = true;
        while (!isCancelled() && (firstPage || pageToken.length > 0) && requests < 100 &&
          scanned < 2000 && result.candidates.length < 200) {
          firstPage = false;
          requests++;
          const filters: string = encodeURIComponent(
            '{"phase":{"eq":"PHASE_TYPE_COMPLETE"},"trashed":{"eq":false}}');
          const q: string = `parent_id=${encodeURIComponent(current.id)}` +
            `&share_id=${encodeURIComponent(shareId)}&thumbnail_size=SIZE_LARGE` +
            `&with_audit=true&limit=100&filters=${filters}` +
            `&page_token=${encodeURIComponent(pageToken)}` +
            `&pass_code_token=${encodeURIComponent(self.passCodeToken)}`;
          const resp: Record<string, Object> | null = await self.getJson(
            `https://api-drive.mypikpak.com/drive/v1/share/detail?${q}`,
            'GET:/drive/v1/share/detail');
          if (resp === null) {
            return result.candidates.length > 0 ? result : null;
          }
          const status: string = asString(resp['share_status']);
          if (status.length > 0 && status !== 'OK') {
            logWarn(`[r811] pikpak share_status=${status}`);
            return result.candidates.length > 0 ? result : null;
          }
          if (self.passCodeToken.length === 0) {
            self.passCodeToken = asString(resp['pass_code_token']);
          }
          pageToken = asString(resp['next_page_token']);
          const filesRaw: Object | undefined = resp['files'];
          const files: Object[] = Array.isArray(filesRaw) ? filesRaw as Object[] : [];
          for (const raw of files) {
            scanned++;
            const file: Record<string, Object> | null = asRecord(raw);
            if (file === null) {
              continue;
            }
            const id: string = asString(file['id']);
            const name: string = asString(file['name']);
            if (asString(file['kind']) === 'drive#folder') {
              if (current.depth < 5 && id.length > 0) {
                const sub: QueueItem = new QueueItem();
                sub.id = id;
                sub.depth = current.depth + 1;
                sub.prefix = `${current.prefix}${name}/`;
                queue.push(sub);
              }
              continue;
            }
            if (id.length === 0 || name.length === 0 ||
              result.candidates.length >= 200) {
              continue;
            }
            // r812 直链懒取：detail 已有文件名/大小，先出候选，
            // file_info 只对勾选文件取（fetchDirectLink）
            if (!PikPakShare.pushDetailCandidate(file, shareId, current.prefix, result)) {
              skippedNoLink++;
            }
          }
        }
      }
      if (isCancelled()) {
        logWarn('[r812] pikpak resolve cancelled, discard');
        return null;
      }
      PikPakShare.sessions.set(shareId, self);
      if (result.candidates.length === 0) {
        logWarn(`[r811] pikpak no candidates scanned=${scanned} noLink=${skippedNoLink}`);
        return null;
      }
      result.title = result.candidates[0].title;
      logInfo(`[r811] pikpak ok candidates=${result.candidates.length} ` +
        `scanned=${scanned} noLink=${skippedNoLink} requests=${requests}`);
      return result;
    } catch (e) {
      logWarn(`[r811] pikpak failed: ${(e as Error).message}`);
      return null;
    }
  }


  /** detail 文件 → 懒取候选（大小精确、直链勾选后取） */
  private static pushDetailCandidate(file: Record<string, Object>, shareId: string,
    prefix: string, result: PageMediaResult): boolean {
    const id: string = asString(file['id']);
    const name: string = asString(file['name']);
    if (id.length === 0 || name.length === 0) {
      return false;
    }
    const size: number = asNumber(file['size']);
    const dot: number = name.lastIndexOf('.');
    const ext: string = dot > 0 ? name.substring(dot + 1).toLowerCase() : '';
    const mime: string = asString(file['mime_type']).toLowerCase();
    const candidate: PageMediaCandidate = new PageMediaCandidate();
    candidate.url = `pikpak://share/${shareId}/${id}`;
    candidate.fileName = name;
    candidate.title = name;
    candidate.format = ext.length > 0 ? ext : 'mp4';
    candidate.estimatedBytes = size;
    candidate.sizeExact = size > 0;
    candidate.mainVideo = mime.startsWith('video/') ||
      ['mp4', 'mkv', 'mov', 'webm', 'avi', 'flv', 'ts', 'm4v'].includes(ext);
    candidate.isAudio = mime.startsWith('audio/') ||
      ['mp3', 'm4a', 'aac', 'flac', 'wav', 'ogg'].includes(ext);
    candidate.kind = candidate.mainVideo ? 'video' : (candidate.isAudio ? 'audio' : '');
    const option: QualityOption = new QualityOption();
    option.key = `${result.candidates.length}`;
    option.groupKey = `pikpak:${id}`;
    option.estimatedBytes = size;
    option.label = prefix + name;
    option.subLabel = `${candidate.format.toUpperCase()} · ` +
      `${size > 0 ? formatSize(size) : '大小待下载时确认'}`;
    result.candidates.push(candidate);
    result.options.push(option);
    return true;
  }

  /** 勾选后懒取直链：file_info 取 medias/web_content_link 回填候选 */
  static async fetchDirectLink(candidate: PageMediaCandidate): Promise<boolean> {
    const m: RegExpExecArray | null =
      /^pikpak:\/\/share\/([A-Za-z0-9_-]+)\/([A-Za-z0-9_-]+)$/.exec(candidate.url);
    if (m === null) {
      return candidate.url.startsWith('https://');
    }
    const shareId: string = m[1];
    const fileId: string = m[2];
    let self: PikPakShare | undefined = PikPakShare.sessions.get(shareId);
    if (self === undefined) {
      self = new PikPakShare();
      self.shareId = shareId;
      self.deviceId = await HashUtil.md5Text(`onedm-pikpak-${shareId}`);
      if (!await self.refreshCaptcha('GET:/drive/v1/share/file_info')) {
        return false;
      }
      PikPakShare.sessions.set(shareId, self);
    }
    const iq: string = `share_id=${encodeURIComponent(shareId)}` +
      `&file_id=${encodeURIComponent(fileId)}` +
      `&pass_code_token=${encodeURIComponent(self.passCodeToken)}`;
    const info: Record<string, Object> | null = await self.getJson(
      `https://api-drive.mypikpak.com/drive/v1/share/file_info?${iq}`,
      'GET:/drive/v1/share/file_info');
    const fileInfo: Record<string, Object> | null =
      info !== null ? asRecord(info['file_info']) : null;
    if (fileInfo === null) {
      logWarn(`[r812] pikpak lazy file_info failed name=${candidate.fileName}`);
      return false;
    }
    const holder: PageMediaResult = new PageMediaResult();
    if (!PikPakShare.pushCandidate(fileInfo, candidate.fileName, '', holder) ||
      holder.candidates.length === 0) {
      logWarn(`[r812] pikpak lazy no link name=${candidate.fileName}（非视频需登录转存）`);
      logLoginHint(LOGIN_HINT_PIKPAK);
      return false;
    }
    const got: PageMediaCandidate = holder.candidates[0];
    candidate.url = got.url;
    if (got.width > 0) { candidate.width = got.width; }
    if (got.height > 0) { candidate.height = got.height; }
    if (got.bandwidth > 0) { candidate.bandwidth = got.bandwidth; }
    if (got.durationSec > 0) { candidate.durationSec = got.durationSec; }
    if (got.estimatedBytes > 0) {
      candidate.estimatedBytes = got.estimatedBytes;
      candidate.sizeExact = true;
    }
    logInfo(`[r812] pikpak lazy ok name=${candidate.fileName} size=${candidate.estimatedBytes}`);
    return true;
  }

  /** r813：416 降级时按 share/file id 刷新直链，失败返回空串 */
  static async refreshDirectLink(lazyUrl: string, fileName: string): Promise<string> {
    const links: string[] = await PikPakShare.refreshDirectLinks(lazyUrl, fileName);
    return links.length > 0 ? links[0] : '';
  }

  /** r816：416 判损坏前换节点——file_info 的 web_content_link 与
   * medias[0] 原画直链收集（去重；低档转码链大小不同绝不能换，
   * 会写坏分段），调用方
   * 逐条换未试过的链接再探，全试过仍 416 才判区间损坏。 */
  static async refreshDirectLinks(lazyUrl: string, fileName: string): Promise<string[]> {
    const m: RegExpExecArray | null =
      /^pikpak:\/\/share\/([A-Za-z0-9_-]+)\/([A-Za-z0-9_-]+)$/.exec(lazyUrl);
    if (m === null) {
      return [];
    }
    const shareId: string = m[1];
    const fileId: string = m[2];
    let self: PikPakShare | undefined = PikPakShare.sessions.get(shareId);
    if (self === undefined) {
      self = new PikPakShare();
      self.shareId = shareId;
      self.deviceId = await HashUtil.md5Text(`onedm-pikpak-${shareId}`);
      if (!await self.refreshCaptcha('GET:/drive/v1/share/file_info')) {
        return [];
      }
      PikPakShare.sessions.set(shareId, self);
    }
    const iq: string = `share_id=${encodeURIComponent(shareId)}` +
      `&file_id=${encodeURIComponent(fileId)}` +
      `&pass_code_token=${encodeURIComponent(self.passCodeToken)}`;
    const info: Record<string, Object> | null = await self.getJson(
      `https://api-drive.mypikpak.com/drive/v1/share/file_info?${iq}`,
      'GET:/drive/v1/share/file_info');
    const fileInfo: Record<string, Object> | null =
      info !== null ? asRecord(info['file_info']) : null;
    if (fileInfo === null) {
      logWarn(`[r816] pikpak refresh file_info failed name=${fileName}`);
      return [];
    }
    const links: string[] = [];
    const addLink = (u: string): void => {
      if (u.startsWith('https://') && !links.includes(u)) {
        links.push(u);
      }
    };
    addLink(asString(fileInfo['web_content_link']));
    const mediasRaw: Object | undefined = fileInfo['medias'];
    const medias: Object[] = Array.isArray(mediasRaw) ? mediasRaw as Object[] : [];
    // 只取 medias[0] 原画链（与 web_content_link 同文件不同节点）；
    // 其余档位是转码文件、大小不同，换上会写坏已下分段。
    if (medias.length > 0) {
      const media: Record<string, Object> | null = asRecord(medias[0]);
      const link: Record<string, Object> | null =
        media !== null ? asRecord(media['link']) : null;
      if (link !== null) {
        addLink(asString(link['url']));
      }
    }
    logInfo(`[r816] pikpak refresh links=${links.length} name=${fileName}`);
    return links;
  }

  private static pushCandidate(fileInfo: Record<string, Object>, fallbackName: string,
    prefix: string, result: PageMediaResult): boolean {
    const name: string = asString(fileInfo['name']).length > 0
      ? asString(fileInfo['name']) : fallbackName;
    const size: number = asNumber(fileInfo['size']);
    let url: string = asString(fileInfo['web_content_link']);
    let width: number = 0;
    let height: number = 0;
    let durationSec: number = 0;
    let bitRate: number = 0;
    const mediasRaw: Object | undefined = fileInfo['medias'];
    const medias: Object[] = Array.isArray(mediasRaw) ? mediasRaw as Object[] : [];
    // medias[0] 为原画优先；无 web_content_link 时用其直链
    for (const raw of medias) {
      const media: Record<string, Object> | null = asRecord(raw);
      if (media === null) {
        continue;
      }
      const video: Record<string, Object> | null = asRecord(media['video']);
      const link: Record<string, Object> | null = asRecord(media['link']);
      const linkUrl: string = link !== null ? asString(link['url']) : '';
      if (url.length === 0 && linkUrl.startsWith('https://')) {
        url = linkUrl;
      }
      if (video !== null && height === 0) {
        width = asNumber(video['width']);
        height = asNumber(video['height']);
        durationSec = asNumber(video['duration']);
        bitRate = asNumber(video['bit_rate']);
      }
      if (url.length > 0 && height > 0) {
        break;
      }
    }
    if (!url.startsWith('https://')) {
      return false;
    }
    const dot: number = name.lastIndexOf('.');
    const ext: string = dot > 0 ? name.substring(dot + 1).toLowerCase() : '';
    const candidate: PageMediaCandidate = new PageMediaCandidate();
    candidate.url = url;
    candidate.fileName = name;
    candidate.title = name;
    candidate.format = ext.length > 0 ? ext : 'mp4';
    candidate.width = width;
    candidate.height = height;
    candidate.bandwidth = bitRate;
    candidate.estimatedBytes = size;
    candidate.durationSec = durationSec;
    candidate.mainVideo = height > 0 || medias.length > 0;
    const option: QualityOption = new QualityOption();
    option.key = `${result.candidates.length}`;
    option.groupKey = `pikpak:${asString(fileInfo['id'])}`;
    option.bandwidth = bitRate;
    option.width = width;
    option.height = height;
    option.estimatedBytes = size;
    option.label = prefix + name;
    const parts: string[] = [];
    if (width > 0 && height > 0) {
      parts.push(`${width}×${height}`);
    }
    parts.push(candidate.format.toUpperCase());
    parts.push(size > 0 ? formatSize(size) : '大小待下载时确认');
    option.subLabel = parts.join(' · ');
    result.candidates.push(candidate);
    result.options.push(option);
    return true;
  }
}
