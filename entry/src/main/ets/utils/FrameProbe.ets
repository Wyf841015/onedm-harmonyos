/**
 * r850 掉帧探针（临时，定位完删）：DisplaySync 逐帧回调统计帧间隔。
 * r859：按交互窗口切片——beginSession/endSession 包住转场/刷选会话，
 * 采集期不打日志、结束一次输出 max/jank/帧数；前后台启停（切后台
 * stop、回前台 resume 并复位时间戳，修切后台后探针不恢复）。
 * 无会话时仍每秒汇总一行（整机巡检用）。
 */
import displaySync from '@ohos.graphics.displaySync';
import { logInfo } from './Logger';

class ProbeStats {
  frames: number = 0;
  maxMs: number = 0;
  jank16: number = 0;
  jank25: number = 0;
  jank50: number = 0;
  reset(): void {
    this.frames = 0; this.maxMs = 0;
    this.jank16 = 0; this.jank25 = 0; this.jank50 = 0;
  }
  add(delta: number): void {
    this.frames++;
    if (delta > this.maxMs) { this.maxMs = delta; }
    if (delta > 50) { this.jank50++; }
    else if (delta > 25) { this.jank25++; }
    else if (delta > 16) { this.jank16++; }
  }
}

export class FrameProbe {
  private static ds: displaySync.DisplaySync | null = null;
  private static running: boolean = false;
  private static lastTs: number = 0;
  private static windowStart: number = 0;
  private static windowStats: ProbeStats = new ProbeStats();
  private static sessionName: string = '';
  private static sessionStats: ProbeStats = new ProbeStats();
  private static sessionStartWall: number = 0;
  /** 当前上下文，由 MainTabs 周期更新（页签下标等） */
  static context: string = '';

  static start(): void {
    if (FrameProbe.ds === null) {
      try {
        const ds: displaySync.DisplaySync = displaySync.create();
        ds.setExpectedFrameRateRange({ min: 0, max: 120, expected: 120 });
        ds.on('frame', (info: displaySync.IntervalInfo) => {
          FrameProbe.onFrame(info.timestamp / 1000000);
        });
        FrameProbe.ds = ds;
      } catch (e) {
        logInfo(`[帧探针] 启动失败: ${(e as Error).message}`);
        return;
      }
    }
    FrameProbe.resume();
  }

  /** 回前台恢复（r859）：复位时间戳防后台间隔计入 max */
  static resume(): void {
    if (FrameProbe.ds === null || FrameProbe.running) {
      return;
    }
    FrameProbe.lastTs = 0;
    FrameProbe.windowStart = 0;
    FrameProbe.windowStats.reset();
    try {
      FrameProbe.ds.start();
      FrameProbe.running = true;
      logInfo('[帧探针] 已启动');
    } catch (e) {
      logInfo(`[帧探针] 恢复失败: ${(e as Error).message}`);
    }
  }

  /** 切后台停（r859）：会话未结束则先输出切片再停 */
  static suspend(): void {
    if (FrameProbe.sessionName.length > 0) {
      FrameProbe.endSession(FrameProbe.sessionName);
    }
    if (FrameProbe.ds !== null && FrameProbe.running) {
      try { FrameProbe.ds.stop(); } catch (e) { }
      FrameProbe.running = false;
    }
    FrameProbe.lastTs = 0;
    FrameProbe.windowStart = 0;
  }

  static beginSession(name: string): void {
    if (FrameProbe.sessionName.length > 0) {
      FrameProbe.endSession(FrameProbe.sessionName);
    }
    FrameProbe.sessionName = name;
    FrameProbe.sessionStats.reset();
    FrameProbe.sessionStartWall = Date.now();
  }

  static endSession(name: string): void {
    if (FrameProbe.sessionName !== name) {
      return;
    }
    const s: ProbeStats = FrameProbe.sessionStats;
    const dur: number = Date.now() - FrameProbe.sessionStartWall;
    logInfo(`[帧探针] 会话 ${name} dur=${dur}ms frames=${s.frames} max=${Math.round(s.maxMs)}ms ` +
      `jank16=${s.jank16} jank25=${s.jank25} jank50=${s.jank50} ctx=${FrameProbe.context}`);
    FrameProbe.sessionName = '';
    s.reset();
  }

  private static onFrame(ts: number): void {
    if (FrameProbe.lastTs > 0) {
      const delta: number = ts - FrameProbe.lastTs;
      // 后台/挂起造成的超长间隔不计入
      if (delta < 1000) {
        FrameProbe.windowStats.add(delta);
        if (FrameProbe.sessionName.length > 0) {
          FrameProbe.sessionStats.add(delta);
        }
      }
    }
    FrameProbe.lastTs = ts;
    if (FrameProbe.windowStart === 0) {
      FrameProbe.windowStart = ts;
    }
    // 会话采集期不打日志；无会话时每秒汇总
    if (ts - FrameProbe.windowStart >= 1000) {
      if (FrameProbe.sessionName.length === 0) {
        const span: number = (ts - FrameProbe.windowStart) / 1000;
        const s: ProbeStats = FrameProbe.windowStats;
        const fps: number = Math.round(s.frames / span);
        const sub: string = AppStorage.get<string>('settingsSubMenu') ?? '';
        const seg: number = AppStorage.get<number>('homeBarSegmentIndex') ?? -1;
        logInfo(`[帧探针] fps=${fps} max=${Math.round(s.maxMs)}ms ` +
          `jank16=${s.jank16} jank25=${s.jank25} jank50=${s.jank50} ` +
          `ctx=${FrameProbe.context} sub=${sub} seg=${seg}`);
      }
      FrameProbe.windowStats.reset();
      FrameProbe.windowStart = ts;
    }
  }
}
