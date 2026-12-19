/**
 * 站点解析器插件注册表（原创实现，r585）
 * 把 ShareParser 的平台分发从 if 链改成注册表：每个平台是一个 ShareResolver，
 * 新增平台只需 register 一个解析器，不再往 ShareParser.parse 里堆 if。
 *
 * 现有平台解析器（小红书/YouTube/推特）仍是 ShareParser 里的静态方法，
 * 这里用薄适配器委托过去——不搬迁 2000 行 helper，行为逐字不变。
 * 抖音走独立的跟跳 + 隐藏 Web 流程（HomeTab），不进本注册表。
 */
import { ShareParser, ShareParseResult } from './ShareParser';

/** 解析函数类型：吃链接，返回解析结果 */
export type ResolveFn = (url: string) => Promise<ShareParseResult>;

/** 一个站点解析器插件 */
export interface ShareResolver {
  /** 平台标识（日志/统计用），如 xhs / youtube / twitter */
  platform: string;
  /** 能否处理这个链接 */
  canHandle: (url: string) => boolean;
  /** 实际解析 */
  resolve: ResolveFn;
}

export class ShareResolverRegistry {
  private static resolvers: ShareResolver[] = [];
  private static initialized: boolean = false;

  /** 注册一个解析器（同 platform 覆盖，便于插件替换） */
  static register(resolver: ShareResolver): void {
    const idx: number = ShareResolverRegistry.resolvers.findIndex(
      (r: ShareResolver): boolean => r.platform === resolver.platform);
    if (idx >= 0) {
      ShareResolverRegistry.resolvers.splice(idx, 1, resolver);
    } else {
      ShareResolverRegistry.resolvers.push(resolver);
    }
  }

  /** 内置三个平台，首次查找时惰性注册（避免在模块加载期形成循环依赖） */
  private static ensureBuiltin(): void {
    if (ShareResolverRegistry.initialized) {
      return;
    }
    ShareResolverRegistry.initialized = true;
    ShareResolverRegistry.registerBuiltinIfAbsent({
      platform: 'xhs',
      canHandle: (url: string): boolean => ShareParser.detectPlatform(url) === 'xhs',
      resolve: (url: string): Promise<ShareParseResult> => ShareParser.parseXiaohongshu(url)
    });
    ShareResolverRegistry.registerBuiltinIfAbsent({
      platform: 'youtube',
      canHandle: (url: string): boolean => ShareParser.detectPlatform(url) === 'youtube',
      resolve: (url: string): Promise<ShareParseResult> => ShareParser.parseYoutube(url)
    });
    ShareResolverRegistry.registerBuiltinIfAbsent({
      platform: 'twitter',
      canHandle: (url: string): boolean => ShareParser.detectPlatform(url) === 'twitter',
      resolve: (url: string): Promise<ShareParseResult> => ShareParser.parseTwitter(url)
    });
  }

  /** 内置解析器仅在同平台尚无解析器时注册，不覆盖先注册的自定义解析器 */
  private static registerBuiltinIfAbsent(resolver: ShareResolver): void {
    if (!ShareResolverRegistry.resolvers.some(
      (r: ShareResolver): boolean => r.platform === resolver.platform)) {
      ShareResolverRegistry.register(resolver);
    }
  }

  /** 找一个能处理该链接的解析器，找不到返回 null */
  static find(url: string): ShareResolver | null {
    ShareResolverRegistry.ensureBuiltin();
    for (const r of ShareResolverRegistry.resolvers) {
      if (r.canHandle(url)) {
        return r;
      }
    }
    return null;
  }

  /** 已注册平台列表（诊断/设置页展示用） */
  static platforms(): string[] {
    ShareResolverRegistry.ensureBuiltin();
    return ShareResolverRegistry.resolvers.map((r: ShareResolver): string => r.platform);
  }
}
