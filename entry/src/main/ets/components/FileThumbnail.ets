/**
 * 文件缩略图组件（r751 恢复，第7批分片C）。
 *
 * 视频/图片文件显示 ThumbnailService 生成的缩略图，未生成/失败
 * 时回退类型图标占位。path 变化（列表复用）时重新绑定：先查
 * 内存缓存同步上图，未命中异步请求，回来时核对 boundKey 防
 * 串图。首次出现顺手初始化缩略图磁盘缓存目录。
 */
import image from '@ohos.multimedia.image';
import { Theme } from '../services/Theme';
import { ThumbKind, ThumbnailService } from '../services/ThumbnailService';

@Component
export struct FileThumbnail {
  @Prop @Watch('onBindChanged') path: string = '';
  @Prop @Watch('onBindChanged') fileSize: number = 0;
  @Prop @Watch('onBindChanged') mtime: number = 0;
  @Prop kind: ThumbKind = ThumbKind.VIDEO;
  @Prop thumbWidth: number = 56;
  @Prop thumbHeight: number = 56;
  @Prop radius: number = 12;
  @Prop symbol: Resource = $r('sys.symbol.video_fill');
  @Prop symbolSize: number = 32;
  @State pixel: image.PixelMap | null = null;
  /** 当前绑定的缓存 key，异步回来时核对防列表复用串图 */
  private boundKey: string = '';
  /** 失败重试定时器与次数：下载中文件未落位时先回退图标，
   * 落位后靠重试把缩略图补上，不必等列表复用/重进页面 */
  private retryTimer: number = -1;
  private retryCount: number = 0;

  aboutToAppear(): void {
    this.load();
  }

  aboutToDisappear(): void {
    if (this.retryTimer >= 0) {
      clearTimeout(this.retryTimer);
      this.retryTimer = -1;
    }
  }

  private onBindChanged(): void {
    this.retryCount = 0;
    this.load();
  }

  private load(): void {
    try {
      ThumbnailService.init(getContext(this).filesDir);
    } catch (e) {
      // 拿不到 context 时只用内存缓存
    }
    const key: string = ThumbnailService.keyOf(this.path, this.fileSize, this.mtime);
    if (key === this.boundKey && this.pixel !== null) {
      return;
    }
    this.boundKey = key;
    this.pixel = ThumbnailService.peek(key);
    if (this.pixel !== null || this.path.length === 0 ||
      !ThumbnailService.isThumbablePath(this.path)) {
      // 非媒体文件（hap/zip/apk/pdf 等）直接回退图标，不请求不重试
      return;
    }
    ThumbnailService.request(key, this.path, this.kind)
      .then((pixel: image.PixelMap | null) => {
        if (this.boundKey !== key) {
          return;
        }
        if (pixel !== null) {
          this.pixel = pixel;
          this.retryCount = 0;
          return;
        }
        // 未生成（多为下载中未落位）：20s 后重试，最多 6 次；
        // 服务层对已落位文件会清负缓存，重试即可出图
        if (this.retryCount < 6 && this.path.length > 0) {
          this.retryCount++;
          if (this.retryTimer >= 0) {
            clearTimeout(this.retryTimer);
          }
          this.retryTimer = setTimeout(() => {
            this.retryTimer = -1;
            if (this.boundKey === key && this.pixel === null) {
              this.boundKey = '';
              this.load();
            }
          }, 20000);
        }
      });
  }

  build() {
    Stack() {
      if (this.pixel !== null) {
        Image(this.pixel)
          .width(this.thumbWidth)
          .height(this.thumbHeight)
          .objectFit(ImageFit.Cover)
          .borderRadius(this.radius)
      } else {
        Row() {
          SymbolGlyph(this.symbol)
            .fontSize(this.symbolSize)
            .fontColor(['#007AFF'])
        }
        .width(this.thumbWidth)
        .height(this.thumbHeight)
        .borderRadius(this.radius)
        .backgroundColor(Theme.isDark() ? '#262629' : '#E9E9EB')
        .justifyContent(FlexAlign.Center)
      }
    }
    .width(this.thumbWidth)
    .height(this.thumbHeight)
  }
}
