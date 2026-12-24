/**
 * r518：旁听专用常驻宿主 Web 组件。挂在 MainTabs 根层 Stack 里
 * （HdsNavigation 的下层），不随 BrowserLite 目标页压栈/弹出销毁——旁听
 * 会话把任务来源页载入这里跑播放器，用户回首页/切页签时播放器不死。
 *
 * 隐藏手法与 BrowserLite 内 NavWebFetcher 的取流 Web 完全同款（r238 真机
 * 定案）：真尺寸 366x400（1x1 时渲染器起不来、导航落错误页）、opacity 0
 * 全透明、HitTestMode.None 不挡任何触摸、左上角定位。另在本组件层再叠
 * 一层：它位于根 Stack 的最下层，导航内容恒盖在它上面。
 * 不抢焦点：Web 默认不主动请求焦点，且 HitTestMode.None 使其不可被点中。
 *
 * 设置口径对齐浏览器主 Web 的播放相关项：JS 开、DOM 存储/数据库开、
 * mediaPlayGestureAccess(false)（手势外可自动播放，宿主无人去点）、
 * 图片开。UA 在 controller 挂载后按浏览器同口径下发（站点 UA 规则之外
 * 的默认 UA；返回空串 = 保持 ArkWeb 自带 UA，则不下发）。
 */
import webview from '@ohos.web.webview';
import { SniffHost } from '../services/SniffHost';
import { CdpFetcher } from '../services/CdpFetcher';
import { SettingsStore } from '../services/SettingsStore';
import { WebViewFetcher } from '../services/WebViewFetcher';
import { logInfo, logWarn } from '../utils/Logger';

/**
 * r519：宿主页的 JS 桥——只开拉流回调用的两个方法，转发进 WebViewFetcher
 * 的静态回调（与浏览器页 JSInterface 的同名方法同一入口，按 id 对账，
 * 两个页面的拉流不会串）。宿主页的 __onedmWebFetch 由 WebViewFetcher
 * 的 HOST_FETCH_SCRIPT 注入，回调名与浏览器页一致（JSInterface）。
 */
class SniffHostJsBridge {
  onWebFetchChunk(id: number, token: string, b64: string, isLast: boolean): void {
    WebViewFetcher.onWebFetchChunk(id, token, b64, isLast);
  }

  onWebFetchError(id: number, token: string, msg: string): void {
    WebViewFetcher.onWebFetchError(id, token, msg);
  }
}

@Component
export struct SniffHostWeb {
  /** 承载槽——恒 'maintabs' 主界面根层（r581 子窗口已删）。只有活动槽
   * 实例的控制器登记与页面回调喂进 SniffHost。 */
  slot: string = 'maintabs';
  private controller: webview.WebviewController = new webview.WebviewController();
  private jsBridge: SniffHostJsBridge = new SniffHostJsBridge();

  aboutToAppear(): void {
    // r519：与 SniffHost.setController 的「宿主 Web 已挂载」分开留痕——
    // 12:43 真机日志窗口里两行都没见，先分清是组件没建还是控制器没挂。
    logInfo(`旁听：宿主组件已创建（槽=${this.slot}，等待控制器挂载）`);
  }

  aboutToDisappear(): void {
    // r556：组件销毁即清登记（活动槽被清时 SniffHost 内部让备用顶上）
    SniffHost.clearController(this.controller);
  }

  build() {
    // r539：初始页即带标记的空白页——宿主从挂载起在 CDP 目标列表里就可
    // 凭 #odh518 认出（旧版纯 about:blank 与取流 Web 的空白页不可区分，
    // 预挂载「唯一空白目标」规则恒不成立，见 r539 报告）
    Web({ src: 'about:blank#odh518', controller: this.controller })
      .width(366)
      .height(400)
      .opacity(0)
      .hitTestBehavior(HitTestMode.None)
      .position({ x: 0, y: 0 })
      .javaScriptProxy({
        object: this.jsBridge,
        name: 'JSInterface',
        methodList: ['onWebFetchChunk', 'onWebFetchError'],
        controller: this.controller
      })
      .javaScriptAccess(true)
      .domStorageAccess(true)
      .databaseAccess(true)
      .mediaPlayGestureAccess(false)
      .imageAccess(true)
      .onlineImageAccess(true)
      .onControllerAttached(() => {
        try {
          const ua: string = SettingsStore.getInstance().getBrowserUserAgent(false);
          // r940：与应用级 UA 相同就不重复下发（下发会 Reload，启动期无谓且有风险）
          if (ua.length > 0 &&
            ua !== SettingsStore.getInstance().getEffectiveUserAgent(false)) {
            this.controller.setCustomUserAgent(ua);
          }
        } catch (e) {
          logWarn(`旁听：宿主 UA 设置失败: ${(e as Error).message}`);
        }
        SniffHost.setController(this.controller, this.slot);
        // r883：手册时机——Web 组件挂载后再开一次调试（端点未应答时）
        CdpFetcher.reenableDebugging('宿主Web挂载');
      })
      .onPageBegin((event: OnPageBeginEvent) => {
        if (!SniffHost.isActiveController(this.controller)) {
          return;
        }
        try {
          SniffHost.onHostPageBegin(this.controller, event.url);
        } catch (e) {
          // 回调读不到也不阻塞
        }
      })
      .onProgressChange((event: OnProgressChangeEvent) => {
        if (!SniffHost.isActiveController(this.controller)) {
          return;
        }
        try {
          SniffHost.onHostProgress(this.controller, this.controller.getUrl(),
            event.newProgress);
        } catch (e) {
          // 回调读不到也不阻塞
        }
      })
      .onPageEnd((event: OnPageEndEvent) => {
        // r556：只有活动槽的页面事件才算宿主的（备用实例停在空白页，
        // 它的 onPageEnd 若喂进去会把活动槽的 loadedUrl 冲掉）
        if (!SniffHost.isActiveController(this.controller)) {
          return;
        }
        try {
          SniffHost.onPageEnd(event.url);
        } catch (e) {
          // 回调读不到也不阻塞
        }
      })
      .onErrorReceive((event: OnErrorReceiveEvent) => {
        if (!SniffHost.isActiveController(this.controller)) {
          return;
        }
        try {
          if (!event.request.isMainFrame()) {
            return;
          }
          const url: string = event.request.getRequestUrl();
          const code: number = event.error.getErrorCode();
          const info: string = event.error.getErrorInfo();
          SniffHost.onNavError(code, info, url);
        } catch (e) {
          // 读不到错误详情也不阻塞
        }
      })
      .onHttpErrorReceive((event: OnHttpErrorReceiveEvent) => {
        if (!SniffHost.isActiveController(this.controller)) {
          return;
        }
        try {
          if (!event.request.isMainFrame()) {
            return;
          }
          const url: string = event.request.getRequestUrl();
          const code: number = event.response.getResponseCode();
          SniffHost.onHttpError(code, url);
        } catch (e) {
          // 读不到也不阻塞
        }
      })
  }
}
