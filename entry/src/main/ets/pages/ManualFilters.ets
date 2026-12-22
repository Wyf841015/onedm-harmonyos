/**
 * 手动过滤规则编辑器（原创实现）
 * 对应原 1DM 的 ManualFilterSourceActivity：手写/粘贴自定义拦截规则，
 * 一行一条（域名或 ||域名^），增删改、搜索、批量删除、清空，防重复。
 */
import promptAction from '@ohos.promptAction';
import { FilterSourceStore } from '../services/FilterSourceStore';
import { Theme } from '../services/Theme';
import { Immersive } from '../services/Immersive';

@Component
export struct ManualFilters {
  @State rules: string[] = [];
  @State ruleInput: string = '';
  @State searchText: string = '';
  @State searchToggleOn: boolean = false; // r825 Toggle 真材质宿主
  @State selecting: boolean = false;
  @State selected: Set<string> = new Set<string>();

  async aboutToAppear(): Promise<void> {
    // r751：规则源懒加载接线——进页先确保 FilterSourceStore 已载入再读手动规则
    await FilterSourceStore.getInstance().ensureLoaded('manual-filters');
    await this.reload();
  }

  private async reload(): Promise<void> {
    this.rules = FilterSourceStore.getInstance().getManualRules();
  }

  private filteredRules(): string[] {
    const q: string = this.searchText.trim().toLowerCase();
    if (q.length === 0) {
      return this.rules;
    }
    return this.rules.filter((r: string) => r.toLowerCase().includes(q));
  }




  build(): void {
    Column() {
      Row() {
        Text('手动过滤规则').fontSize(20).fontWeight(FontWeight.Bold).fontColor(Theme.text()).layoutWeight(1)
        Button(this.selecting ? '取消多选' : '多选').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).onClick(() => {
          this.selecting = !this.selecting;
          if (!this.selecting) {
            this.selected.clear();
          }
        })/* r819 内容区假挂载删，统一玻璃回落 */.backgroundColor(Theme.glass()).fontColor(Theme.text()) /* r859 去实时模糊，保留半透明玻璃色 */}.padding({ left: 16, right: 16, top: 12, bottom: 12 }).width('100%')

      Text('手写拦截规则，一行一条：域名（如 ads.example.com）或 AdBlock 格式（||example.com^）。保存后立即生效。')
        .fontSize(13).fontColor(Theme.muted()).padding({ left: 16, right: 16, bottom: 8 })

      Toggle({ type: ToggleType.Button, isOn: $$this.searchToggleOn }) {
        TextInput({ placeholder: '搜索规则', text: this.searchText }).height(40).width('100%')
          .backgroundColor(Color.Transparent).border({ width: 0 })
          .fontColor(Theme.text()).placeholderColor(Theme.muted())
          .onChange((v: string) => {
            this.searchText = v;
          })
      }.height(40).borderRadius(20).margin({ left: 16, right: 16, bottom: 8 })
      .selectedColor(Color.Transparent).backgroundColor(Color.Transparent)
      .systemMaterial(Theme.barMaterial())
      .onChange(() => { this.searchToggleOn = false; })
      .priorityGesture(PanGesture({ fingers: 1, direction: PanDirection.Horizontal, distance: 12 }))

      Text('新增规则').fontSize(16).fontWeight(FontWeight.Bold).fontColor(Theme.text()).width('100%').padding({ left: 16, right: 16, bottom: 4 }) // r873
      Row({ space: 8 }) {
        TextInput({ placeholder: '新增规则，如 ||ads.example.com^', text: this.ruleInput }).backgroundColor(Theme.inputBg())
          .layoutWeight(1)
          .height(40)
          .onChange((v: string) => {
            this.ruleInput = v;
          })
        Button('添加').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).height(40).onClick(async () => {
          const ok: boolean = await FilterSourceStore.getInstance().addManualRule(this.ruleInput);
          if (ok) {
            this.ruleInput = '';
            await this.reload();
          } else {
            promptAction.showToast({ message: '规则无效或已存在' });
          }
        })/* r819 内容区假挂载删，统一玻璃回落 */.backgroundColor(Theme.glass()).fontColor(Theme.text()) /* r859 去实时模糊，保留半透明玻璃色 */}.padding({ left: 16, right: 16, bottom: 8 })

      if (this.selecting && this.selected.size > 0) {
        Row() {
          Text(`已选 ${this.selected.size} 条`).fontSize(14).fontColor(Theme.text()).layoutWeight(1)
          Button('删除选中').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).onClick(async () => {
            for (const r of this.selected) {
              await FilterSourceStore.getInstance().removeManualRule(r);
            }
            this.selected.clear();
            await this.reload();
          })/* r819 内容区假挂载删，统一玻璃回落 */.backgroundColor(Theme.glass()).fontColor(Theme.text()) /* r859 去实时模糊，保留半透明玻璃色 */}.padding({ left: 16, right: 16, bottom: 8 })
      }

      Text('已有规则').fontSize(16).fontWeight(FontWeight.Bold).fontColor(Theme.text()).width('100%').padding({ left: 16, right: 16, top: 8, bottom: 4 })
      List() {
        ForEach(this.filteredRules(), (rule: string) => {
          ListItem() {
            Row() {
              if (this.selecting) {
                Checkbox({ name: rule, group: 'manual_rules' })
                  .select(this.selected.has(rule))
                  .onChange((v: boolean) => {
                    if (v) {
                      this.selected.add(rule);
                    } else {
                      this.selected.delete(rule);
                    }
                  })
              }
              Text(rule).fontSize(14).fontColor(Theme.text()).layoutWeight(1)
              Button('删除').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).onClick(async () => {
                await FilterSourceStore.getInstance().removeManualRule(rule);
                await this.reload();
              }).systemMaterial(Theme.material())
            }.padding(12).backgroundColor(Theme.surface()).borderRadius(8)
          }
        })
      }.layoutWeight(1).width('100%').padding({ left: 16, right: 16 })

      Row() {
        Button('清空全部规则').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).onClick(async () => {
          await FilterSourceStore.getInstance().clearManualRules();
          await this.reload();
          promptAction.showToast({ message: '已清空手动规则' });
        })/* r819 内容区假挂载删，统一玻璃回落 */.backgroundColor(Theme.glass()).fontColor(Theme.text()) /* r859 去实时模糊，保留半透明玻璃色 */
        Text(`${this.rules.length} 条规则`).fontSize(13).fontColor(Theme.muted()).layoutWeight(1)
      }.padding(12)
    }.padding({ top: Immersive.statusBarHeightVp, bottom: 8 }).width('100%').height('100%').backgroundColor(Theme.background())
  }
}
