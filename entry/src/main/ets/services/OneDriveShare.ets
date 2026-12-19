/**
 * OneDrive 分享链接直下解析（r743 新增、r745 补文件夹，r751pre 恢复）。
 *
 * 背景：1drv.ms / onedrive.live.com / SharePoint 分享链在浏览器里是前端
 * 渲染页，隐藏嗅探经常抓不到媒体；但微软个人版有免登录的 badger 令牌
 * 通道：先向 api-badgerp 换一个匿名令牌，再用它调
 * my.microsoftpersonalcontent.com 的 shares 接口拿 driveitem 元数据，
 * 其中 @content.downloadUrl 就是可多连接直下的签名直链。单文件分享
 * 直接出一个候选；文件夹分享（driveitem 无直链）改走 children 列表
 * 广度遍历：子文件夹按 driveId + item id 递归、@odata.nextLink 分页
 * 跟进，候选 label 带文件夹路径前缀，groupKey 用 item id 区分同名
 * 文件。遍历有硬上限（请求 100 / 文件夹 50 / 扫描 2000 / 候选 200 /
 * 深度 5），防超大分享把解析拖死；nextLink 只认微软个人内容域名，
 * 不跟外站跳转。令牌与签名直链只在内存里用，日志只记文件名 / 大小 /
 * 分辨率 / 时长 / 计数，绝不落令牌与下载地址。
 *
 * 候选与画质档同序同长（candidates[i] 对 options[i]）：label 是路径 +
 * 文件名，subLabel 含分辨率、格式、大小与时长，下载前画质确认弹窗
 * 直接展示，不另算。
 */
import util from '@ohos.util';
import { HttpClient, RawHttpResponse } from '../utils/HttpClient';
import { formatSize } from '../utils/UrlUtils';
import { logInfo, logWarn } from '../utils/Logger';
import { PageMediaCandidate, PageMediaResult } from './PageMediaProbe';
import { QualityOption } from './QualityProbe';

/** JSON 值收窄：是普通对象才返回记录，否则 null */
function asRecord(v: Object | undefined): Record<string, Object> | null {
  if (v === undefined || v === null || typeof v !== 'object' || Array.isArray(v)) {
    return null;
  }
  return v as Record<string, Object>;
}

/** 原始响应正文转文本；解码失败返回空串（上层按无数据处理） */
function bodyText(resp: RawHttpResponse): string {
  try {
    return new util.TextDecoder().decodeToString(new Uint8Array(resp.body));
  } catch (e) {
    return '';
  }
}

/** JSON 值收窄：是字符串才返回，否则空串 */
function asString(v: Object | undefined): string {
  return typeof v === 'string' ? v : '';
}

/** JSON 值收窄：是有限数字才返回，否则 0 */
function asNumber(v: Object | undefined): number {
  return typeof v === 'number' && Number.isFinite(v) ? v : 0;
}

/** 时长文案：未知 / 时长 M:SS / 时长 H:MM:SS（画质确认 subLabel 用） */
function formatDuration(durationSec: number): string {
  if (durationSec <= 0) {
    return '时长未知';
  }
  const total: number = Math.round(durationSec);
  const hours: number = Math.floor(total / 3600);
  const minutes: number = Math.floor((total % 3600) / 60);
  const seconds: number = total % 60;
  const secText: string = seconds < 10 ? `0${seconds}` : `${seconds}`;
  if (hours > 0) {
    const minText: string = minutes < 10 ? `0${minutes}` : `${minutes}`;
    return `时长 ${hours}:${minText}:${secText}`;
  }
  return `时长 ${minutes}:${secText}`;
}

/** 微软个人版网页端公开 appId（badger 匿名令牌用，非用户凭证） */
const BADGER_APP_ID: string = '073204aa-c1e0-4e66-a200-e5815a0aa93d';

/** 文件夹遍历队列项：children 接口地址 + 深度 + 展示路径前缀 */
class FolderQueueItem {
  url: string = '';
  depth: number = 0;
  prefix: string = '';
}

export class OneDriveShare {
  /** 主机名是否 OneDrive / SharePoint 分享域名（调用方先抠主机名再问） */
  static isShareHost(host: string): boolean {
    const h: string = (host ?? '').toLowerCase();
    return h === '1drv.ms' || h === 'onedrive.live.com' ||
      h === 'photos.onedrive.com' || h.endsWith('.sharepoint.com');
  }

  /**
   * 拉一个 JSON 接口：先 GET、非 200 再 POST 同地址重试一次（children
   * 接口两种方法都认，个别分享 GET 被拒时 POST 能过）；仍非 200 或
   * 正文不是 JSON 对象时返回 null。maxRedirects=0：不跟跳转，签名
   * 地址与令牌不被带去外站。日志只记状态码，不记地址与令牌。
   */
  private static async fetchJson(url: string,
    headers: Record<string, string>): Promise<Record<string, Object> | null> {
    let resp: RawHttpResponse = await HttpClient.fetchRaw(url, 'GET', headers, '', 0);
    if (resp.code !== 200) {
      resp = await HttpClient.fetchRaw(url, 'POST', headers, '', 0);
    }
    if (resp.code !== 200) {
      logWarn(`[r745] onedrive api HTTP ${resp.code}`);
      return null;
    }
    try {
      return asRecord(JSON.parse(bodyText(resp)) as Object);
    } catch (e) {
      return null;
    }
  }

  /**
   * 把一个 driveitem 组装成候选 + 画质档并追加进结果；无 https 直链
   * 或无文件名时返回 false（文件夹项、占位项走这里被滤掉）。
   * groupKey 区分同名文件（单文件恒 'onedrive-original'，文件夹内用
   * 'onedrive:<itemId>'），prefix 是文件夹路径前缀（label 展示用）。
   * 大小 / 分辨率 / 码率 / 时长全量保留进候选与 subLabel。
   */
  private static pushCandidate(item: Record<string, Object>, groupKey: string,
    prefix: string, result: PageMediaResult): boolean {
    const downloadUrl: string = asString(item['@content.downloadUrl']).length > 0
      ? asString(item['@content.downloadUrl'])
      : asString(item['@microsoft.graph.downloadUrl']);
    const name: string = asString(item['name']);
    if (!downloadUrl.startsWith('https://') || name.length === 0) {
      return false;
    }
    const size: number = asNumber(item['size']);
    const file: Record<string, Object> | null = asRecord(item['file']);
    const mimeType: string = file !== null ? asString(file['mimeType']) : '';
    const video: Record<string, Object> | null = asRecord(item['video']);
    const audio: Record<string, Object> | null = asRecord(item['audio']);
    const width: number = video !== null ? asNumber(video['width']) : 0;
    const height: number = video !== null ? asNumber(video['height']) : 0;
    let durationMs: number = video !== null ? asNumber(video['duration']) : 0;
    if (durationMs <= 0 && audio !== null) {
      durationMs = asNumber(audio['duration']);
    }
    const bitRate: number = video !== null ? asNumber(video['bitRate']) : 0;
    const durationSec: number = durationMs > 0 ? durationMs / 1000 : 0;
    const dot: number = name.lastIndexOf('.');
    const ext: string = dot > 0 ? name.substring(dot + 1).toLowerCase() : '';

    const candidate: PageMediaCandidate = new PageMediaCandidate();
    candidate.url = downloadUrl;
    candidate.fileName = name;
    candidate.title = name;
    candidate.format = ext.length > 0 ? ext : 'mp4';
    candidate.width = width;
    candidate.height = height;
    candidate.bandwidth = bitRate;
    candidate.estimatedBytes = size;
    candidate.durationSec = durationSec;
    candidate.contentType = mimeType;
    candidate.isAudio = mimeType.startsWith('audio/');
    candidate.mainVideo = video !== null || mimeType.startsWith('video/');

    const option: QualityOption = new QualityOption();
    option.key = `${result.candidates.length}`;
    option.groupKey = groupKey;
    option.bandwidth = bitRate;
    option.width = width;
    option.height = height;
    option.estimatedBytes = size;
    option.label = prefix + name;
    const parts: string[] = [];
    if (width > 0 && height > 0) {
      parts.push(`${width}×${height}`);
    } else if (height > 0) {
      parts.push(`${height}p`);
    }
    parts.push(candidate.format.toUpperCase());
    parts.push(size > 0 ? formatSize(size) : '大小待下载时确认');
    if (video !== null || audio !== null || candidate.isAudio) {
      parts.push(formatDuration(durationSec));
    }
    option.subLabel = parts.join(' · ');

    result.candidates.push(candidate);
    result.options.push(option);
    return true;
  }

  /**
   * 解析一个 OneDrive 分享链接：换 badger 令牌 → 取 driveitem →
   * 单文件直出候选；无直链（文件夹分享）改遍历 children。任一步
   * 失败返回 null，调用方回退隐藏嗅探 / 浏览器打开，不建假任务。
   */
  static async resolve(shareUrl: string): Promise<PageMediaResult | null> {
    try {
      const tokenResp: RawHttpResponse = await HttpClient.fetchRaw(
        'https://api-badgerp.svc.ms/v1.0/token', 'POST',
        { 'Content-Type': 'application/json' },
        JSON.stringify({ appId: BADGER_APP_ID }), 0);
      if (tokenResp.code !== 200) {
        logWarn(`[r743] onedrive badger token HTTP ${tokenResp.code}`);
        return null;
      }
      const tokenData: Record<string, Object> | null =
        asRecord(JSON.parse(bodyText(tokenResp)) as Object);
      const token: string = tokenData !== null ? asString(tokenData['token']) : '';
      if (token.length === 0) {
        logWarn('[r743] onedrive badger token empty');
        return null;
      }
      // 分享地址 base64url 编码后拼进 shares/u!<encoded>（Graph 共享链接口径）
      const encoded: string = new util.Base64Helper()
        .encodeToStringSync(new util.TextEncoder().encodeInto(shareUrl))
        .replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
      const headers: Record<string, string> = {
        'Authorization': `badger ${token}`,
        'Prefer': 'autoredeem'
      };
      const base: string = 'https://my.microsoftpersonalcontent.com/_api/v2.0';
      const select: string =
        'id,name,size,file,folder,video,audio,parentReference,@content.downloadUrl';
      const item: Record<string, Object> | null = await OneDriveShare.fetchJson(
        `${base}/shares/u!${encoded}/driveitem?$select=${select}`, headers);
      if (item === null) {
        return null;
      }
      const result: PageMediaResult = new PageMediaResult();
      result.title = asString(item['name']);
      result.pageUrl = shareUrl;
      result.directMedia = false;
      if (OneDriveShare.pushCandidate(item, 'onedrive-original', '', result)) {
        const c: PageMediaCandidate = result.candidates[0];
        logInfo(`[r743] onedrive badger ok name=${c.fileName} size=${c.estimatedBytes} ` +
          `${c.width}x${c.height} durationSec=${Math.round(c.durationSec)}`);
        return result;
      }

      // 文件夹分享：driveitem 本身无直链，广度遍历 children（分页跟
      // @odata.nextLink，子文件夹按 driveId + item id 入队去重）
      const parentRef: Record<string, Object> | null = asRecord(item['parentReference']);
      let driveId: string = parentRef !== null ? asString(parentRef['driveId']) : '';
      const queue: FolderQueueItem[] = [];
      const root: FolderQueueItem = new FolderQueueItem();
      root.url = `${base}/shares/u!${encoded}/driveitem/children?$select=${select}&$top=200`;
      root.depth = 0;
      root.prefix = '';
      queue.push(root);
      const visitedFolders: Set<string> = new Set<string>();
      let requests: number = 0;
      let scanned: number = 0;
      let folders: number = 0;
      while (queue.length > 0 && requests < 100 && folders < 50 &&
        scanned < 2000 && result.candidates.length < 200) {
        const current: FolderQueueItem = queue.shift() as FolderQueueItem;
        folders++;
        let pageUrl: string = current.url;
        while (pageUrl.length > 0 && requests < 100 && scanned < 2000 &&
          result.candidates.length < 200) {
          requests++;
          const page: Record<string, Object> | null =
            await OneDriveShare.fetchJson(pageUrl, headers);
          if (page === null) {
            break;
          }
          const value: Object | undefined = page['value'];
          const children: Object[] = Array.isArray(value) ? value as Object[] : [];
          for (let i: number = 0; i < children.length; i++) {
            scanned++;
            const child: Record<string, Object> | null = asRecord(children[i]);
            if (child === null) {
              continue;
            }
            const childId: string = asString(child['id']);
            const childName: string = asString(child['name']);
            const childParent: Record<string, Object> | null =
              asRecord(child['parentReference']);
            if (driveId.length === 0 && childParent !== null) {
              driveId = asString(childParent['driveId']);
            }
            if (asRecord(child['folder']) !== null) {
              if (current.depth < 5 && childId.length > 0 && driveId.length > 0 &&
                !visitedFolders.has(childId)) {
                visitedFolders.add(childId);
                const sub: FolderQueueItem = new FolderQueueItem();
                sub.url = `${base}/drives/${driveId}/items/${encodeURIComponent(childId)}` +
                  `/children?$select=${select}&$top=200`;
                sub.depth = current.depth + 1;
                sub.prefix = `${current.prefix}${childName}/`;
                queue.push(sub);
              }
            } else if (result.candidates.length < 200) {
              OneDriveShare.pushCandidate(child,
                `onedrive:${childId.length > 0 ? childId : `${scanned}`}`,
                current.prefix, result);
            }
          }
          const nextLink: string = asString(page['@odata.nextLink']);
          pageUrl = nextLink.startsWith('https://my.microsoftpersonalcontent.com/')
            ? nextLink : '';
        }
      }
      if (result.candidates.length === 0) {
        logWarn('[r745] onedrive folder no candidates');
        return null;
      }
      logInfo(`[r745] onedrive folder ok name=${result.title} ` +
        `candidates=${result.candidates.length} scanned=${scanned} requests=${requests}`);
      return result;
    } catch (e) {
      logWarn(`[r743] onedrive badger failed: ${(e as Error).message}`);
      return null;
    }
  }
}
