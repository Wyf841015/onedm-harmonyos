/**
 * 规则源解析的 TaskPool 任务入口（r751 恢复）。
 * 大订阅列表 JSON 解析放并发线程，主线程只收普通对象结果。
 */
import { parseFilterSourcesText, FilterSourceParseResult } from './FilterSourceCodec';

export function parseFilterSourcesTask(text: string): FilterSourceParseResult {
  'use concurrent';
  return parseFilterSourcesText(text);
}
