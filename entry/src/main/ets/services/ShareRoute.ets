/**
 * r751：URL 输入框的平台链接路由——用户在浏览器地址栏/输入框粘贴抖音、
 * 小红书、YouTube、推特的内容链接时，不当普通网页打开，而是转交分享
 * 解析（与外部分享进来的链接同一条路：写 AppStorage 'sharedInUrl'，
 * HomeTab 消费后弹画质确认；同时自增 'goHomeDownloadsSignal' 切回首页）。
 *
 * 只认 ShareParser.isContentUrl 判定的内容页（视频/笔记/推文），平台
 * 首页、搜索页等普通页面返回 false 照常浏览。裸域名（无 scheme）补
 * https:// 再判。延迟 350ms 写入，给调用方留出收起输入框/切页的时间。
 *
 * 调用方为 BrowserLite / BrowseTab（第 7 批 UI 接线）；本批只提供函数。
 */
import { logInfo } from '../utils/Logger';
import { ShareParser } from './ShareParser';

/**
 * 尝试把输入当平台内容链接路由到分享解析。
 * 命中返回 true（调用方不要再当普通 URL 打开），否则返回 false。
 */
export function tryRouteShareUrl(input: string): boolean {
  const text: string = input.trim();
  if (text.length === 0) {
    return false;
  }
  let url: string;
  if ((text.startsWith('http://') || text.startsWith('https://')) && text.indexOf(' ') < 0) {
    url = text;
  } else {
    url = ShareParser.extractShareUrl(text);
  }
  if (url.length === 0) {
    if (/^[a-zA-Z0-9-]+(\.[a-zA-Z0-9-]+)+(:[0-9]+)?(\/.*)?$/.test(text)) {
      url = `https://${text}`;
    } else {
      return false;
    }
  }
  if (!ShareParser.isContentUrl(url)) {
    return false;
  }
  logInfo(`URL输入框平台链接转分享解析 platform=${ShareParser.detectPlatform(url)}`);
  const target: string = url;
  setTimeout((): void => {
    AppStorage.setOrCreate<string>('sharedInUrl', target);
    const sig: number = AppStorage.get<number>('goHomeDownloadsSignal') ?? 0;
    AppStorage.setOrCreate<number>('goHomeDownloadsSignal', sig + 1);
  }, 350);
  return true;
}
