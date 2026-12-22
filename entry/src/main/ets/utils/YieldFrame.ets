/**
 * r869：分片重活让帧——等下一帧回调再继续下一片。
 * setTimeout(0) 连环切片会饱和事件循环、饿死帧回调（真机 666ms 大帧），
 * DisplaySync 按帧让出保证每帧至多一片；超时兜底防后台无帧挂死。
 */
import displaySync from '@ohos.graphics.displaySync';

export function yieldToFrame(): Promise<void> {
  return new Promise<void>((resolve: () => void) => {
    let done: boolean = false;
    const finish = (): void => {
      if (!done) {
        done = true;
        resolve();
      }
    };
    try {
      const ds: displaySync.DisplaySync = displaySync.create();
      ds.on('frame', (_info: displaySync.IntervalInfo) => {
        try { ds.stop(); } catch (e) { /* 已停 */ }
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
