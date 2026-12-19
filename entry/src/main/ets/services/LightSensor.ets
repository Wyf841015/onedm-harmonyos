/**
 * 环境光感应自动切换主题（原创实现）
 * 订阅鸿蒙环境光传感器（SensorId.AMBIENT_LIGHT，单位 lux）：
 * 环境很暗（< 25 lux）切深色主题，很亮（> 120 lux）切浅色主题，
 * 中间亮度保持不动，避免在临界点来回跳。只在设置里打开“跟随环境光”时才工作，
 * 切换后落库并通知各页面刷新，状态栏图标颜色也跟着换。
 */
import sensor from '@ohos.sensor';
import common from '@ohos.app.ability.common';
import { SettingsStore, ThemeMode } from './SettingsStore';
import { Theme } from './Theme';
import { Immersive } from './Immersive';
import { logInfo, logWarn } from '../utils/Logger';

export class LightSensor {
  private static started: boolean = false;
  private static context: common.Context | null = null;
  private static lastMode: string = '';
  private static switching: boolean = false;

  /** 暗到多少 lux 算黑 */
  private static readonly DARK_LUX: number = 25;
  /** 亮到多少 lux 算亮 */
  private static readonly LIGHT_LUX: number = 120;

  static start(context: common.Context): void {
    if (LightSensor.started) {
      return;
    }
    LightSensor.context = context;
    LightSensor.lastMode = SettingsStore.getInstance().themeMode;
    try {
      sensor.on(sensor.SensorId.AMBIENT_LIGHT, LightSensor.onLight, { interval: 1000000000 });
      LightSensor.started = true;
      logInfo('光感已启动：环境光自动切换主题');
    } catch (e) {
      logWarn(`光感启动失败: ${(e as Error).message}`);
    }
  }

  static stop(): void {
    if (!LightSensor.started) {
      return;
    }
    try {
      sensor.off(sensor.SensorId.AMBIENT_LIGHT, LightSensor.onLight);
    } catch (e) {
      logWarn(`光感停止失败: ${(e as Error).message}`);
    }
    LightSensor.started = false;
    LightSensor.context = null;
  }

  private static onLight(response: sensor.LightResponse): void {
    const s: SettingsStore = SettingsStore.getInstance();
    if (!s.followLightSensor || LightSensor.switching) {
      return;
    }
    const lux: number = response.intensity;
    let mode: string = LightSensor.lastMode;
    if (lux < LightSensor.DARK_LUX) {
      mode = 'dark';
    } else if (lux > LightSensor.LIGHT_LUX) {
      mode = 'light';
    }
    if (mode === LightSensor.lastMode) {
      return;
    }
    const oldMode: string = s.themeMode;
    const nextMode: string = mode;
    LightSensor.switching = true;
    s.themeMode = nextMode as ThemeMode;
    s.save().then(() => {
      LightSensor.lastMode = mode;
      Theme.notifyThemeChanged();
      if (LightSensor.context) {
        Immersive.applyCurrent(LightSensor.context);
      }
    }, (e: Error) => {
      if (s.themeMode === nextMode) {
        s.themeMode = oldMode as ThemeMode;
      }
      logWarn(`光感切换主题保存失败: ${e.message}`);
    }).catch((e: Error) => {
      logWarn(`光感切换主题刷新失败: ${e.message}`);
    }).finally(() => {
      LightSensor.switching = false;
    });
  }
}
