/**
 * 强力嗅探开关存储（r751 恢复）。
 * 独立于油猴的 userscript_prefs 偏好文件、键 strong_sniff（默认关）。
 * 初始化共享同一任务、失败可重试；保存串行排队，先落盘成功才改内存值，
 * 落盘失败回滚偏好缓存并抛错，不出现界面已开、重启又关的不一致。
 */
import preferences from '@ohos.data.preferences';
import { logInfo, logWarn } from '../utils/Logger';

export class StrongSniffStore {
  private static instance: StrongSniffStore = new StrongSniffStore();
  private pref: preferences.Preferences | undefined = undefined;
  private initPromise: Promise<void> | undefined = undefined;
  private saveTail: Promise<void> = Promise.resolve();
  strongSniff: boolean = false;

  static getInstance(): StrongSniffStore {
    return StrongSniffStore.instance;
  }

  init(context: Context): Promise<void> {
    if (this.initPromise !== undefined) {
      return this.initPromise;
    }
    this.initPromise = this.loadPreferences(context).catch((e: Error): never => {
      this.initPromise = undefined;
      logWarn(`强力嗅探设置初始化失败: ${e.message}`);
      throw e instanceof Error ? e : new Error(String(e));
    });
    return this.initPromise;
  }

  private async loadPreferences(context: Context): Promise<void> {
    const pref: preferences.Preferences =
      await preferences.getPreferences(context, 'userscript_prefs');
    const value: preferences.ValueType = await pref.get('strong_sniff', false);
    this.pref = pref;
    this.strongSniff = value === true;
    logInfo(`强力嗅探设置初始化完成，强力嗅探=${this.strongSniff}`);
  }

  /** 串行排队保存，多次连点按顺序落盘。 */
  setStrongSniff(on: boolean): Promise<void> {
    const task: Promise<void> = this.saveTail.then((): Promise<void> => {
      return this.doSetStrongSniff(on);
    });
    this.saveTail = task.catch((): void => {
    });
    return task;
  }

  private async doSetStrongSniff(on: boolean): Promise<void> {
    const pref: preferences.Preferences | undefined = this.pref;
    if (pref === undefined) {
      throw new Error('强力嗅探设置未初始化，无法保存');
    }
    const previous: boolean = this.strongSniff;
    try {
      await pref.put('strong_sniff', on);
      await pref.flush();
      this.strongSniff = on;
    } catch (e) {
      try {
        await pref.put('strong_sniff', previous);
      } catch (rollbackError) {
        logWarn(`强力嗅探开关缓存回滚失败: ${(rollbackError as Error).message}`);
      }
      logWarn(`强力嗅探开关保存失败: ${(e as Error).message}`);
      throw e instanceof Error ? e : new Error(String(e));
    }
  }
}
