/**
 * r781：下拉菜单按文字自适应宽度（用户：数字菜单 200vp 太宽）。
 * 字号 16 估算单字宽：CJK/全角 16、% 14、大写 11、数字 10、小写 9、
 * 空格与窄标点 6、其他 10；固定开销 = 容器 padding 12 + 行 padding 28
 * + 余量 8，有选中 ✓ 再 +28（图标 16 + 间距 12）。向上取整到 8 栅格，
 * 夹紧 88~280。调用方把同一 menuW 同时给锚点偏移计算与
 * CustomDialogController.width（显式数字，防背板自适应挂空玻璃）。
 */
export function calcMenuWidth(labels: string[], hasCheck: boolean): number {
  let maxTextW: number = 0;
  for (const label of labels) {
    let w: number = 0;
    for (let i: number = 0; i < label.length; i++) {
      const code: number = label.charCodeAt(i);
      if ((code >= 0x4E00 && code <= 0x9FFF) || (code >= 0x3000 && code <= 0x303F) ||
        (code >= 0xFF00 && code <= 0xFFEF)) {
        w += 16;
      } else if (code === 0x25) { // %
        w += 14;
      } else if (code >= 0x41 && code <= 0x5A) { // A-Z
        w += 11;
      } else if (code >= 0x30 && code <= 0x39) { // 0-9
        w += 10;
      } else if (code >= 0x61 && code <= 0x7A) { // a-z
        w += 9;
      } else if (code === 0x20 || code === 0x3A || code === 0x2D || code === 0x2E || code === 0x2F) {
        w += 6;
      } else {
        w += 10;
      }
    }
    if (w > maxTextW) {
      maxTextW = w;
    }
  }
  const chrome: number = hasCheck ? 76 : 48;
  const raw: number = Math.ceil((maxTextW + chrome) / 8) * 8;
  return Math.min(280, Math.max(88, raw));
}
