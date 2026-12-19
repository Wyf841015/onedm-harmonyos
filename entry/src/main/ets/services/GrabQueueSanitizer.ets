/**
 * r560：抓取候选入队前的最后一道通用过滤/去重。
 *
 * 背景：网络层嗅探为了不漏无后缀流地址，会把播放器 iframe 文档、页面/API
 * 端点也报成候选；弹窗刚打开、真 HLS 还没到时，这些候选会被默认勾选，
 * 随后真视频加入列表，用户点「下载选中」便把网页候选一并建成 0 字节死
 * 任务（DownloadEngine.addTask 探测到 text/html 后以 ERR_PAGE_NO_MEDIA
 * 判失败）。这里只拦能确定不是媒体的候选，不按站点做规则：
 * - 非 http(s)、HTML Content-Type、.html/.htm 等网页地址；
 * - 与当前页完全相同且没有任何媒体证据的地址；
 * - css/js/json/xml/字体等确定非媒体扩展名（用户附加类型除外）；
 * - 同批已有已识别视频时，无扩展名且无清单/Content-Type/DOM 证据的
 *   未知端点（这类正是 iframe 文档/API 地址的形态）。
 * 无扩展名但带清单正文、媒体 Content-Type 或 domVideo 证据的真流地址
 * 一律保留；同批只有未知候选时也保留，避免误杀唯一的无后缀媒体。
 * 同批同 URL 只留一条，并把重复条目上的清单/请求头等信息合并进来。
 */
import { GrabbedLink } from './Grabber';
import { isDownloadableUrl, isMediaContentType, sameUrl } from '../utils/UrlUtils';

export interface GrabQueueSanitizeResult {
  links: GrabbedLink[];
  filtered: number;
  deduped: number;
}

function pathOf(url: string): string {
  return url.split('?')[0].split('#')[0].toLowerCase();
}

function extensionOf(url: string): string {
  const path: string = pathOf(url);
  const slash: number = path.lastIndexOf('/');
  const base: string = slash >= 0 ? path.substring(slash + 1) : path;
  const dot: number = base.lastIndexOf('.');
  return dot > 0 && dot < base.length - 1 ? base.substring(dot + 1) : '';
}

function hasPlaylist(link: GrabbedLink): boolean {
  return link.playlistText.trim().startsWith('#EXTM3U');
}

function hasMpdPlaylist(link: GrabbedLink): boolean {
  const text: string = link.playlistText.trim();
  return (text.startsWith('<?xml') && text.includes('<MPD')) || text.startsWith('<MPD');
}

function hasVideoEvidence(link: GrabbedLink): boolean {
  if (link.isM3u8 || link.isMpd || hasPlaylist(link) || hasMpdPlaylist(link) || link.domVideo ||
    isMediaContentType(link.contentType)) {
    return true;
  }
  return /^(m3u8|mpd|mp4|webm|mov|mkv|avi|m4v|flv|ts|m4s)$/.test(extensionOf(link.url));
}

function hasDownloadEvidence(link: GrabbedLink, extraTypes: string): boolean {
  if (hasVideoEvidence(link) || isDownloadableUrl(link.url, extraTypes)) {
    return true;
  }
  const ct: string = link.contentType.split(';')[0].trim().toLowerCase();
  if (ct.startsWith('image/') || ct === 'application/octet-stream' ||
    ct === 'application/pdf' || ct.startsWith('application/zip') ||
    ct.startsWith('application/x-')) {
    return true;
  }
  return /^(vtt|srt|ass|mp3|m4a|wav|flac|aac|ogg|jpg|jpeg|png|gif|webp|bmp|svg)$/
    .test(extensionOf(link.url));
}

function isDeterministicNonMedia(link: GrabbedLink, pageUrl: string,
  extraTypes: string, batchHasVideo: boolean): boolean {
  const url: string = link.url.trim();
  const lower: string = url.toLowerCase();
  if (url.length === 0 || (!lower.startsWith('http://') && !lower.startsWith('https://'))) {
    return true;
  }
  const ct: string = link.contentType.split(';')[0].trim().toLowerCase();
  // 响应类型已经明说是网页时，清单正文是唯一可推翻它的媒体证据。
  if ((ct === 'text/html' || ct === 'application/xhtml+xml') && !hasPlaylist(link) && !hasMpdPlaylist(link)) {
    return true;
  }
  const ext: string = extensionOf(url);
  if (/^(html|htm|xhtml|shtml)$/.test(ext) && !hasPlaylist(link) &&
    !isMediaContentType(link.contentType)) {
    return true;
  }
  if (pageUrl.length > 0 && sameUrl(url, pageUrl) && !hasVideoEvidence(link)) {
    return true;
  }
  if (!hasDownloadEvidence(link, extraTypes) &&
    /^(css|js|mjs|json|xml|map|woff|woff2|ttf|otf|eot)$/.test(ext)) {
    return true;
  }
  // 同批已有真视频时，无扩展名又无任何媒体证据的未知端点不再建任务；
  // 它们在弹窗早期阶段与真视频一起被默认勾选，是网页死任务的主要形态。
  if (batchHasVideo && ext.length === 0 && !hasDownloadEvidence(link, extraTypes)) {
    return true;
  }
  return false;
}

function richness(link: GrabbedLink): number {
  let score: number = 0;
  if (hasPlaylist(link)) {
    score += 8;
  }
  if (link.isM3u8 || link.isMpd) {
    score += 4;
  }
  if (link.domVideo) {
    score += 2;
  }
  if (link.headersJson.length > 0) {
    score += 1;
  }
  if (link.contentType.length > 0) {
    score += 1;
  }
  return score;
}

function mergeInto(target: GrabbedLink, source: GrabbedLink): void {
  if (target.headersJson.length === 0 && source.headersJson.length > 0) {
    target.headersJson = source.headersJson;
  }
  if (target.playlistText.length === 0 && source.playlistText.length > 0) {
    target.playlistText = source.playlistText;
  }
  if (target.contentType.length === 0 && source.contentType.length > 0) {
    target.contentType = source.contentType;
  }
  target.isM3u8 = target.isM3u8 || source.isM3u8 || hasPlaylist(target);
  target.isMpd = target.isMpd || source.isMpd || hasMpdPlaylist(target);
  target.domVideo = target.domVideo || source.domVideo;
  if (target.durationSec === 0 && source.durationSec > 0) {
    target.durationSec = source.durationSec;
  }
  if (target.pageDurationSec === 0 && source.pageDurationSec > 0) {
    target.pageDurationSec = source.pageDurationSec;
  }
  target.shortClip = target.shortClip && source.shortClip;
  target.adLike = target.adLike && source.adLike;
}

/**
 * r561：捕获期噪声 URL 判定——埋点/统计/RPC/静态资源/页面文档。
 *
 * 与 sanitizeGrabQueueLinks 的区别：那个函数在「建任务出口」按整批证据过滤，
 * 本函数在「嗅探上报入口」就拦，避免 gen_204 / pagead / xjs/_/js 这类端点
 * 先写进已捕获库、刷日志、空拉清单正文、误弹"发现视频"。
 *
 * 只拦确定不是媒体的：静态资源扩展名 + 已知埋点路径标记。判定只看 URL 的
 * path 部分（去掉 query/#），避免签名参数里恰好含 "/api/" 之类误杀真流；
 * host 标记单独用完整 URL 匹配。媒体扩展名(m3u8/mp4/ts...)不在此列，
 * 无后缀但带清单正文/domVideo 的真流由调用方放行，本函数不会碰。
 */
export function isCaptureNoiseUrl(url: string): boolean {
  const raw: string = (url ?? '').trim();
  if (raw.length === 0) {
    return true;
  }
  const lower: string = raw.toLowerCase();
  if (!lower.startsWith('http://') && !lower.startsWith('https://')) {
    return true;
  }
  const path: string = lower.split('?')[0].split('#')[0];
  // 媒体扩展名直接放行：真流地址 path 里即使带 api/track 等段也不误杀
  if (/\.(m3u8|mpd|mp4|webm|mov|mkv|avi|m4v|flv|ts|m4s|mp3|m4a)$/.test(path)) {
    return false;
  }
  // 静态资源：看 path 结尾，签名 query 里的 ".js" 之类不算
  if (/\.(css|js|mjs|json|xml|map|woff|woff2|ttf|otf|eot|png|jpe?g|gif|webp|svg|ico|bmp)$/.test(path)) {
    return true;
  }
  // host 精确解析（去 userinfo/端口），标记只认 host 本身，不被 path/query 里的同名字符串误触发
  const authority: string = lower.split('://').length > 1 ? lower.split('://')[1].split('/')[0] : '';
  const hostParts: string[] = authority.split('@');
  const host: string = hostParts[hostParts.length - 1].split(':')[0];
  const hostMarkers: string[] = ['google-analytics', 'googletagmanager', 'googleadservices'];
  for (const marker of hostMarkers) {
    if (host.includes(marker)) {
      return true;
    }
  }
  if ((host === 'gstatic.com' || host.endsWith('.gstatic.com')) && path.includes('/og/')) {
    return true;
  }
  const schemeEnd: number = path.indexOf('://');
  const pathStart: number = schemeEnd >= 0 ? path.indexOf('/', schemeEnd + 3) : -1;
  const pathname: string = pathStart >= 0 ? path.substring(pathStart) : '/';
  if ((host === 'google.com' || host.endsWith('.google.com')) &&
    (pathname.startsWith('/verify') || lower.includes('google.com/url?'))) {
    return true;
  }
  // 路径段级标记：逐段 includes，避免整串匹配被 query/签名参数误伤；
  // YouTube 埋点（measurement/follow_on、watchtime 等）回几十字节 JSON/204，
  // 真视频流在 googlevideo.com/videoplayback，段里不含这些标记，不误杀。
  const segments: string[] = pathname.split('/').filter((seg: string): boolean => seg.length > 0);
  const segmentMarkers: string[] = [
    'api', 'ajax', 'graphql', 'track', 'analytics', 'beacon', 'collect', 'telemetry', 'metrics',
    'pagead', 'ads', 'conversion', 'pixel', 'gen_204', 'client_204', '$rpc', 'complete',
    'measurement', 'follow_on', 'watchtime', 'playbacktracking'
  ];
  for (const seg of segments) {
    for (const marker of segmentMarkers) {
      if (seg.includes(marker)) {
        return true;
      }
    }
  }
  if (path.includes('/_/js/') || path.includes('/_/ss/')) {
    return true;
  }
  return false;
}

export function sanitizeGrabQueueLinks(links: GrabbedLink[], pageUrl: string,
  extraTypes: string = ''): GrabQueueSanitizeResult {
  // 第一轮先剔除确定无效候选（不带 batchHasVideo），再基于剩余有效候选
  // 计算 batchHasVideo，避免返回 HTML 的伪视频地址触发批次过滤、误杀唯一真候选
  let filtered: number = 0;
  const valid: GrabbedLink[] = [];
  for (const link of links) {
    if (isDeterministicNonMedia(link, pageUrl, extraTypes, false)) {
      filtered++;
      continue;
    }
    valid.push(link);
  }
  const batchHasVideo: boolean = valid.some((link: GrabbedLink): boolean => hasVideoEvidence(link));
  const kept: GrabbedLink[] = [];
  const indexByUrl: Map<string, number> = new Map<string, number>();
  let deduped: number = 0;
  for (const link of valid) {
    if (isDeterministicNonMedia(link, pageUrl, extraTypes, batchHasVideo)) {
      filtered++;
      continue;
    }
    const existingIndex: number | undefined = indexByUrl.get(link.url);
    if (existingIndex === undefined) {
      indexByUrl.set(link.url, kept.length);
      kept.push(link);
      continue;
    }
    deduped++;
    const existing: GrabbedLink = kept[existingIndex];
    if (richness(link) > richness(existing)) {
      mergeInto(link, existing);
      kept[existingIndex] = link;
    } else {
      mergeInto(existing, link);
    }
  }
  return { links: kept, filtered, deduped };
}
