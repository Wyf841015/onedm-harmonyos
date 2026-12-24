/**
 * r869：分片重活让帧——等下一帧回调再继续下一片。
 * setTimeout(0) 连环切片会饱和事件循环、饿死帧回调（真机 666ms 大帧），
 * DisplaySync 按帧让出保证每帧至多一片；超时兜底防后台无帧挂死。
 */
import displaySync from '@ohos.graphics.displaySync';

export function yieldToFrame(): Promise<void> {
  return new Promise<void>((resolve: () => void) => {
    let done: boolean = false;
    let ds: displaySync.DisplaySync | null = null;
    const finish = (): void => {
      if (!done) {
        done = true;
        // r890：超时兜底先到时也要停 DisplaySync——此前只在帧回调里停，
        // 后台无帧时每次让帧都漏一个常驻帧同步，持续唤醒发烫
        if (ds !== null) {
          try { ds.stop(); } catch (e) { /* 已停 */ }
          ds = null;
        }
        resolve();
      }
    };
    try {
      ds = displaySync.create();
      ds.on('frame', (_info: displaySync.IntervalInfo) => {
        finish();
      });
      ds.start();
    } catch (e) {
      setTimeout(finish, 16);
      return;
    }
    setTimeout(finish, 50);
  });
}
