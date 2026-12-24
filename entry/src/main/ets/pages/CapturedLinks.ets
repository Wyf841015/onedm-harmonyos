/**
 * 已捕获链接页（原创实现）
 * 对应原 1DM 的“Captured links”：浏览器嗅探到的全部视频/媒体地址，
 * 在这里查看、逐个下载或一键全部下载、删除、清空。
 */
import promptAction from '@ohos.promptAction';
import { CapturedLinksStore, CapturedLink } from '../services/CapturedLinksStore';
import { Grabber, GrabbedLink } from '../services/Grabber';
import { sanitizeGrabQueueLinks, GrabQueueSanitizeResult } from '../services/GrabQueueSanitizer';
import { SettingsStore } from '../services/SettingsStore';
import { Theme } from '../services/Theme';
import { logInfo, logWarn } from '../utils/Logger';
import { Immersive } from '../services/Immersive';
import common from '@ohos.app.ability.common';

@Component
export struct CapturedLinks {
  @State links: CapturedLink[] = [];

  aboutToAppear(): void {
    this.links = CapturedLinksStore.getInstance().getAll();
  }




  build(): void {
    Column() {
      Row({ space: 8 }) {
        Text('已捕获链接').fontSize(20).fontWeight(FontWeight.Bold).layoutWeight(1)
        Blank()
        Button('全部下载').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).onClick(() => {
          this.downloadAll();
        })/* r819 内容区假挂载删，统一玻璃回落 */.backgroundColor(Theme.glass()).fontColor(Theme.text()).backgroundEffect(Theme.glassEffect())
        Button('清空').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).height(40).borderRadius(20).onClick(() => {
          this.clearAll();
        })/* r819 内容区假挂载删，统一玻璃回落 */.backgroundColor(Theme.glass()).fontColor(Theme.text()).backgroundEffect(Theme.glassEffect())}.padding({ left: 16, right: 16, top: 56, bottom: 12 })

      if (this.links.length === 0) {
        Text('还没有捕获到视频链接。去浏览器打开一个视频页面，播放后嗅探到的地址会出现在这里。')
          .padding(24)
          .layoutWeight(1)
          .textAlign(TextAlign.Center)
      } else {
        List({ space: 8 }) {
          ForEach(this.links, (link: CapturedLink) => {
            ListItem() {
              Column() {
                Text(CapturedLinks.displayName(link.url))
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .fontSize(15)
                Text(`${link.type === 'm3u8' ? 'HLS 视频' : '视频'} · ${CapturedLinks.timeText(link.capturedAt)}`)
                  .fontSize(12)
                  .fontColor(Color.Gray)
                if (CapturedLinksStore.isLikelyExpired(link)) {
                  Text('签名可能已过期，建议回源页重新播放后再下载')
                    .fontSize(11)
                    .fontColor('#E6A817')
                }
                Text(`来源：${link.pageUrl}`)
                  .fontSize(12)
                  .fontColor(Color.Gray)
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                Row({ space: 8 }) {
                  Button('下载').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).onClick(() => {
                    this.downloadOne(link);
                  })/* r819 内容区假挂载删，统一玻璃回落 */.backgroundColor(Theme.glass()).fontColor(Theme.text()).backgroundEffect(Theme.glassEffect())
        Button('删除').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).onClick(() => {
                    this.removeOne(link.url);
                  })/* r819 内容区假挂载删，统一玻璃回落 */
                }.padding({ top: 4 })
              }
              .padding(12)
              .backgroundColor(Theme.surface())
              .borderRadius(8)
              .alignItems(HorizontalAlign.Start)
            }
          })
        }.layoutWeight(1).padding({ left: 16, right: 16 })
      }
    }.padding({ top: Immersive.statusBarHeightVp, bottom: Immersive.navBarHeightVp })
  }

  /** 下载一条（用抓取时记下的 Referer/请求头/清单正文，认浏览器身份） */
  private downloadOne(link: CapturedLink): void {
    const grabbed: GrabbedLink = new GrabbedLink(link.url, link.headersJson, link.playlistText);
    // r560：旧捕获库里可能留有网页候选，入队前同样过滤；单条未知无后缀
    // 候选不拦（可能是唯一真流），只拦确定是网页/非媒体的。
    const sanitized: GrabQueueSanitizeResult = sanitizeGrabQueueLinks(
      [grabbed], link.pageUrl, SettingsStore.getInstance().sniffExtraTypes);
    if (sanitized.links.length === 0) {
      logInfo(`已捕获链接入队过滤: 网页/非媒体候选不建任务: ${link.url.substring(0, 120)}`);
      promptAction.showToast({ message: '这条是网页地址，不是可下载媒体' });
      return;
    }
    Grabber.getInstance().addAllToQueue(sanitized.links, link.pageUrl, getContext(this) as common.UIAbilityContext).then((count: number) => {
      promptAction.showToast({ message: count > 0 ? '已加入下载' : '加入下载失败' });
    }).catch((e: Error) => {
      logWarn(`下载失败: ${e.message}`);
      promptAction.showToast({ message: `下载失败: ${e.message}` });
    });
  }

  /**
   * 全部下载。r751：按来源页分组入队（每组带自己的 Referer/请求头
   * 上下文，原先整批以空来源入队会丢防盗链头），逐组统计成败如实提示。
   */
  private async downloadAll(): Promise<void> {
    if (this.links.length === 0) {
      return;
    }
    const groups: Map<string, CapturedLink[]> = new Map<string, CapturedLink[]>();
    for (const l of this.links) {
      const group: CapturedLink[] | undefined = groups.get(l.pageUrl);
      if (group !== undefined) {
        group.push(l);
      } else {
        groups.set(l.pageUrl, [l]);
      }
    }
    const ctx = getContext(this) as common.UIAbilityContext;
    let total: number = 0;
    let failedGroups: number = 0;
    let firstError: string = '';
    let filtered: number = 0;
    let deduped: number = 0;
    for (const pageUrl of Array.from(groups.keys())) {
      const grabbed: GrabbedLink[] = (groups.get(pageUrl) as CapturedLink[]).map((l: CapturedLink) =>
        new GrabbedLink(l.url, l.headersJson, l.playlistText));
      // r560：入队前过滤网页/非媒体候选并按 URL 去重（按组口径不变）
      const sanitized: GrabQueueSanitizeResult = sanitizeGrabQueueLinks(
        grabbed, pageUrl, SettingsStore.getInstance().sniffExtraTypes);
      filtered += sanitized.filtered;
      deduped += sanitized.deduped;
      if (sanitized.links.length === 0) {
        continue;
      }
      try {
        total += await Grabber.getInstance().addAllToQueue(sanitized.links, pageUrl, ctx);
      } catch (e) {
        failedGroups++;
        const msg: string = (e as Error).message || '';
        logWarn(`已捕获链接分组入队失败: 来源 ${pageUrl}，原因 ${msg}`);
        if (firstError.length === 0) {
          firstError = msg;
        }
      }
    }
    if (filtered > 0 || deduped > 0) {
      logInfo(`已捕获链接入队过滤: 原 ${this.links.length} 条，过滤网页/非媒体 ` +
        `${filtered} 条，同址去重 ${deduped} 条，入队 ${total} 条`);
    }
    if (total === 0 && failedGroups === 0) {
      promptAction.showToast({ message: '没有可下载的媒体链接' });
      return;
    }
    promptAction.showToast({
      message: failedGroups > 0
        ? `已加入 ${total} 个下载任务，${failedGroups} 个来源组失败: ${firstError}`
        : `已加入 ${total} 个下载任务`
    });
  }

  private removeOne(url: string): void {
    CapturedLinksStore.getInstance().remove(url).then(() => {
      this.links = CapturedLinksStore.getInstance().getAll();
    }).catch((e: Error) => {
      promptAction.showToast({ message: `删除链接失败: ${e.message || ''}` });
    });
  }

  private clearAll(): void {
    CapturedLinksStore.getInstance().clear().then(() => {
      this.links = [];
      promptAction.showToast({ message: '已清空' });
    }).catch((e: Error) => {
      promptAction.showToast({ message: `清空链接失败: ${e.message || ''}` });
    });
  }

  /** 显示名：取 URL 最后一段文件名，去掉查询串 */
  private static displayName(url: string): string {
    try {
      const clean: string = url.split('?')[0].split('#')[0];
      const parts: string[] = clean.split('/').filter((p: string) => p.length > 0);
      const last: string = parts.length > 0 ? parts[parts.length - 1] : url;
      return decodeURIComponent(last);
    } catch (e) {
      return url;
    }
  }

  /** 捕获时间文案 */
  private static timeText(ts: number): string {
    try {
      return new Date(ts).toLocaleString();
    } catch (e) {
      return '';
    }
  }
}
