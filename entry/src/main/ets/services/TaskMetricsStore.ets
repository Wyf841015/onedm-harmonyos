/**
 * 任务成功率遥测（原创实现）——本地、不上传。
 * 在关键路径记录结构化事件，供“诊断/统计”面板回答：哪条通道贡献了成功、
 * 哪些 host 正在劣化、判死阈值是否误杀。只记可确证的事实，不编造通道。
 *
 * 落盘独立于运行日志（runtime-log.txt），用 metrics.jsonl，每行一个事件，
 * 追加写、按大小滚动，避免影响主日志缓冲。
 */
import fs from '@ohos.file.fs';
import util from '@ohos.util';
import { logInfo } from '../utils/Logger';

/** 事件类型——与失败归因分层对应 */
export type MetricEvent =
  'task_start' |          // 任务开始（L0 之后真正进入下载）
  'route_selected' |      // 选定下载通道
  'route_failed' |        // 某通道失败（含判死）
  'fallback_triggered' |  // 触发降级/换通道
  'task_complete' |       // 任务成功完成
  'task_failed' |         // 任务终局失败
  'resume_truncated';     // 续传截断重写

/** 一条指标事件 */
export interface MetricRecord {
  /** 事件时间戳（毫秒） */
  ts: number;
  /** 事件类型 */
  event: MetricEvent;
  /** 任务 id */
  taskId: string;
  /** 站点 host（拿不到为空） */
  host: string;
  /** 通道：aria2 / native / native-session / utls / webview / cdp / hls */
  route: string;
  /** 耗时（毫秒，适用时） */
  durationMs: number;
  /** 状态码或失败类别（适用时） */
  code: string;
}

/** host × route 的成功/失败计数（诊断面板用，显式接口避免对象字面量类型错误） */
export interface MetricStat {
  host: string;
  route: string;
  success: number;
  fail: number;
}

const METRICS_FILE: string = 'metrics.jsonl';
const MAX_BYTES: number = 512 * 1024; // 512KB 滚动
const MAX_IN_MEMORY: number = 500;

export class TaskMetricsStore {
  private static instance: TaskMetricsStore | null = null;
  private records: MetricRecord[] = [];
  private filePath: string = '';
  private initialized: boolean = false;
  private writeChain: Promise<void> = Promise.resolve();
  /** 磁盘文件当前字节数（-1=未知，追加前先 reloadDiskState 核实）；串行写链内维护 */
  private fileBytes: number = 0;
  /** 磁盘上最近的事件行（滚动时保留后半，封顶 MAX_IN_MEMORY） */
  private diskLines: string[] = [];
  /** 文件尾不是换行时，下一条追加前先补换行，避免与残行粘连 */
  private needsNewline: boolean = false;
  /** 同一 (taskId,event,route,code) 的重复事件去重窗口，避免刷屏 */
  private seen: Set<string> = new Set<string>();

  static getInstance(): TaskMetricsStore {
    if (!TaskMetricsStore.instance) {
      TaskMetricsStore.instance = new TaskMetricsStore();
    }
    return TaskMetricsStore.instance;
  }

  async init(context: Context): Promise<void> {
    if (this.initialized) {
      return;
    }
    this.initialized = true;
    try {
      this.filePath = `${context.filesDir}/${METRICS_FILE}`;
      this.fileBytes = 0;
      this.diskLines = [];
      this.needsNewline = false;
      if (fs.accessSync(this.filePath)) {
        const st: fs.Stat = fs.statSync(this.filePath);
        this.fileBytes = st.size;
        if (st.size <= MAX_BYTES) {
          const text: string = fs.readTextSync(this.filePath);
          this.needsNewline = text.length > 0 && text.charAt(text.length - 1) !== '\n';
          this.restoreMetricLines(text);
        } else {
          // 超上限不整文件截断丢全部历史：只读尾部 MAX_BYTES，丢弃首个残行，
          // 恢复最近事件；fileBytes 记真实大小，下次追加触发滚动保留后半。
          const tail: string = this.readTailText(st.size);
          this.restoreMetricLines(tail);
        }
      }
      logInfo(`TaskMetricsStore初始化完成，恢复记录数：${this.records.length}`);
    } catch (e) {
      this.records = [];
      this.fileBytes = -1;
    }
  }

  /** 读文件尾部 MAX_BYTES 并解码；首字节可能落在多字节字符/行中间，由调用方丢残行 */
  private readTailText(size: number): string {
    const offset: number = size - MAX_BYTES;
    const buf: ArrayBuffer = new ArrayBuffer(MAX_BYTES);
    const file: fs.File = fs.openSync(this.filePath, fs.OpenMode.READ_ONLY);
    try {
      let done: number = 0;
      while (done < MAX_BYTES) {
        const chunk: ArrayBuffer = done === 0 ? buf : new ArrayBuffer(MAX_BYTES - done);
        const n: number = fs.readSync(file.fd, chunk, { offset: offset + done, length: MAX_BYTES - done });
        if (n < 0) {
          throw new Error('任务指标文件尾部读取失败');
        }
        if (n === 0) {
          throw new Error('任务指标文件尾部读取不完整');
        }
        if (n > MAX_BYTES - done) {
          throw new Error('任务指标文件尾部读取长度异常');
        }
        if (done > 0) {
          new Uint8Array(buf, done, n).set(new Uint8Array(chunk, 0, n));
        }
        done += n;
      }
    } finally {
      fs.closeSync(file);
    }
    const bytes: Uint8Array = new Uint8Array(buf);
    this.needsNewline = bytes[MAX_BYTES - 1] !== 10;
    const text: string = new util.TextDecoder().decodeToString(bytes);
    const firstNewline: number = text.indexOf('\n');
    return firstNewline >= 0 ? text.substring(firstNewline + 1) : '';
  }

  /** 从 jsonl 文本恢复 records 与 diskLines（坏行跳过，只留最近 MAX_IN_MEMORY 条） */
  private restoreMetricLines(text: string): void {
    const restored: MetricRecord[] = [];
    const lines: string[] = [];
    for (const line of text.split('\n')) {
      if (line.trim().length === 0) {
        continue;
      }
      try {
        const obj: MetricRecord = JSON.parse(line) as MetricRecord;
        if (obj && obj.event) {
          restored.push(obj);
          lines.push(line + '\n');
        }
      } catch (e) {
        // 坏行跳过
      }
    }
    this.records = restored.slice(-MAX_IN_MEMORY);
    this.diskLines = lines.slice(-MAX_IN_MEMORY);
  }

  /** fileBytes 未知（写失败后）时重新核实磁盘状态，避免滚动判断失真 */
  private reloadDiskState(): void {
    try {
      if (!fs.accessSync(this.filePath)) {
        this.fileBytes = 0;
        this.diskLines = [];
        this.needsNewline = false;
        return;
      }
      const st: fs.Stat = fs.statSync(this.filePath);
      const text: string = st.size <= MAX_BYTES ? fs.readTextSync(this.filePath) : this.readTailText(st.size);
      const lines: string[] = [];
      for (const line of text.split('\n')) {
        if (line.length === 0) {
          continue;
        }
        try {
          const obj: MetricRecord = JSON.parse(line) as MetricRecord;
          if (obj && obj.event) {
            lines.push(line + '\n');
          }
        } catch (e) {
          // 坏行跳过
        }
      }
      this.diskLines = lines.slice(-MAX_IN_MEMORY);
      if (st.size <= MAX_BYTES) {
        this.needsNewline = text.length > 0 && text.charAt(text.length - 1) !== '\n';
      }
      this.fileBytes = st.size;
    } catch (e) {
      this.fileBytes = -1;
    }
  }

  /** 字符串 UTF-8 字节数（滚动预算按字节算，不按字符数） */
  private static utf8Bytes(text: string): number {
    let bytes: number = 0;
    for (let i: number = 0; i < text.length; i++) {
      const code: number = text.charCodeAt(i);
      if (code <= 0x7f) {
        bytes += 1;
      } else if (code <= 0x7ff) {
        bytes += 2;
      } else if (code >= 0xd800 && code <= 0xdbff && i + 1 < text.length) {
        const next: number = text.charCodeAt(i + 1);
        if (next >= 0xdc00 && next <= 0xdfff) {
          bytes += 4;
          i++;
        } else {
          bytes += 3;
        }
      } else {
        bytes += 3;
      }
    }
    return bytes;
  }

  /**
   * 滚动：保留 diskLines 后半（且总字节不超 MAX_BYTES 减新行）+ 新行，
   * 写临时文件校验完整后原子替换；失败清理临时文件并把 fileBytes 置未知。
   */
  private async rollFile(incomingLine: string): Promise<void> {
    const tmpPath: string = `${this.filePath}.tmp`;
    try {
      const budget: number = MAX_BYTES - TaskMetricsStore.utf8Bytes(incomingLine);
      const maxKeep: number = Math.ceil(this.diskLines.length / 2);
      const keptReversed: string[] = [];
      let keptBytes: number = 0;
      for (let i: number = this.diskLines.length - 1; i >= 0 && keptReversed.length < maxKeep; i--) {
        const lineBytes: number = TaskMetricsStore.utf8Bytes(this.diskLines[i]);
        if (keptBytes + lineBytes > budget) {
          break;
        }
        keptBytes += lineBytes;
        keptReversed.push(this.diskLines[i]);
      }
      keptReversed.reverse();
      const content: string = keptReversed.join('') + incomingLine;
      const file: fs.File = await fs.open(tmpPath,
        fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.READ_WRITE);
      try {
        const written: number = await fs.write(file.fd, content);
        if (written !== TaskMetricsStore.utf8Bytes(content)) {
          throw new Error('遥测滚动文件写入不完整');
        }
      } finally {
        await fs.close(file);
      }
      fs.renameSync(tmpPath, this.filePath);
      this.fileBytes = TaskMetricsStore.utf8Bytes(content);
      this.diskLines = incomingLine.length > 0 ? keptReversed.concat([incomingLine]) : keptReversed;
      this.needsNewline = false;
    } catch (e) {
      try {
        if (fs.accessSync(tmpPath)) {
          fs.unlinkSync(tmpPath);
        }
      } catch (cleanupError) {
        // 清理失败忽略
      }
      this.fileBytes = -1;
      throw e as Error;
    }
  }

  /**
   * 记一条事件。dedup=true 时同一 (taskId,event,route,code) 只记一次，
   * 防止重试刷屏；纯事件统计用 dedup=false。
   */
  record(event: MetricEvent, taskId: string, host: string = '', route: string = '',
    durationMs: number = 0, code: string = '', dedup: boolean = true): void {
    const key: string = `${event}|${taskId}|${route}|${code}`;
    if (dedup && this.seen.has(key)) {
      return;
    }
    if (dedup) {
      this.seen.add(key);
      if (this.seen.size > 1000) {
        this.seen.clear();
      }
    }
    const rec: MetricRecord = {
      ts: Date.now(), event, taskId, host, route, durationMs, code
    };
    this.records.push(rec);
    if (this.records.length > MAX_IN_MEMORY) {
      this.records = this.records.slice(-MAX_IN_MEMORY);
    }
    this.appendToFile(rec);
  }

  private appendToFile(rec: MetricRecord): void {
    if (this.filePath.length === 0) {
      return;
    }
    const line: string = JSON.stringify(rec) + '\n';
    this.writeChain = this.writeChain.then(async (): Promise<void> => {
      try {
        if (this.fileBytes < 0) {
          this.reloadDiskState();
        }
        const lineBytes: number = TaskMetricsStore.utf8Bytes(line);
        if (lineBytes > MAX_BYTES) {
          return;
        }
        const prefixBytes: number = this.needsNewline ? 1 : 0;
        if (this.fileBytes + prefixBytes + lineBytes > MAX_BYTES) {
          // 运行期间持续追加也要滚动，不等重启超限丢全部历史
          await this.rollFile(line);
          return;
        }
        const payload: string = this.needsNewline ? '\n' + line : line;
        const file: fs.File = await fs.open(this.filePath,
          fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.APPEND);
        try {
          const written: number = await fs.write(file.fd, payload);
          if (written !== prefixBytes + lineBytes) {
            throw new Error('遥测事件追加写入不完整');
          }
        } finally {
          await fs.close(file);
        }
        this.fileBytes += prefixBytes + lineBytes;
        this.needsNewline = false;
        this.diskLines.push(line);
        if (this.diskLines.length > MAX_IN_MEMORY) {
          this.diskLines = this.diskLines.slice(-MAX_IN_MEMORY);
        }
      } catch (e) {
        // 遥测写失败不影响下载主流程；字节数置未知，下次追加先核实磁盘
        this.fileBytes = -1;
      }
    });
  }

  /** 取全部事件（诊断面板用） */
  getAll(): MetricRecord[] {
    return this.records.slice();
  }

  /** 按 host × route 汇总成功率（诊断面板用） */
  summarize(): MetricStat[] {
    const out: Map<string, MetricStat> = new Map();
    for (const r of this.records) {
      if (r.event !== 'task_complete' && r.event !== 'task_failed') {
        continue;
      }
      const key: string = `${r.host || '-'} × ${r.route || '-'}`;
      let s: MetricStat | undefined = out.get(key);
      if (!s) {
        s = { host: r.host, route: r.route, success: 0, fail: 0 };
        out.set(key, s);
      }
      if (r.event === 'task_complete') {
        s.success++;
      } else {
        s.fail++;
      }
    }
    const result: MetricStat[] = [];
    out.forEach((v: MetricStat): void => { result.push(v); });
    return result;
  }

  clear(): void {
    this.records = [];
    this.seen.clear();
    this.diskLines = [];
    if (this.filePath.length > 0) {
      this.writeChain = this.writeChain.then(async (): Promise<void> => {
        try {
          await this.rollFile('');
        } catch (e) {
          // 忽略
        }
        this.fileBytes = -1;
      });
    }
  }
}
