/**
 * 定时下载管理页（原创实现）
 * 对应原 1DM 的定时任务：到指定时间自动开始下载（一次 / 每天重复）。
 * 从下载列表移到设置里，入口在 设置 → 其他 → 定时下载。
 * 注意：鸿蒙无 AlarmManager 等价物，定时靠应用在前台时每分钟轮询 + 启动时检查；
 * 应用被彻底杀掉后，到点不会自动执行，打开应用后会补执行。
 */
import promptAction from '@ohos.promptAction';
import { Scheduler, ScheduledTask } from '../services/Scheduler';
import { Theme } from '../services/Theme';
import { Immersive } from '../services/Immersive';
import { PageScrollers } from '../services/PageScrollers';
import { hostnameOf } from '../utils/UrlUtils';

@Component
export struct SchedulerPage {
  @State url: string = '';
  @State fileName: string = '';
  @State timeText: string = '';
  @State repeatDaily: boolean = false;
  /** r751：提交中标记，防连点并发添加同一任务 */
  @State submitting: boolean = false;
  @State tasks: ScheduledTask[] = [];
  @StorageProp('topInsetVp') topInsetVp: number = 48;

  aboutToAppear(): void {
    this.refresh();
  }

  private refresh(): void {
    this.tasks = Scheduler.getInstance().getAllTasks();
  }




  /** r424：新增表单卡本体（原 build 内联卡抽出，代码逐项不变）。
   * inList=true 作 List 首部条目时去掉自有横向 margin（List padding
   * 承担），余逐项不变 */
  @Builder
  private schedulerFormCard(inList: boolean) {
    Column({ space: 12 }) {
      TextInput({ placeholder: '下载链接（http/https 开头）', text: this.url }).width('100%').enabled(!this.submitting)
        .onChange((value: string) => {
          this.url = value;
        })
      TextInput({ placeholder: '文件名（空 = 自动）', text: this.fileName }).width('100%').enabled(!this.submitting)
        .onChange((value: string) => {
          this.fileName = value;
        })
      // 原三件挤一行：两个按钮各占约 110vp，时间框只剩约 90vp，
      // 占位文字被截成「时…」。改为时间+重复一行、添加按钮独占一行
      Row({ space: 12 }) {
        TextInput({ placeholder: '时间，如 22:30', text: this.timeText })
          .enabled(!this.submitting)
          .layoutWeight(1)
          .height(40)
          .onChange((value: string) => {
            this.timeText = value;
          })
        Button(this.repeatDaily ? '每天重复' : '仅一次').enabled(!this.submitting).border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).height(40).flexShrink(0).onClick(() => {
          this.repeatDaily = !this.repeatDaily;
        }).systemMaterial(Theme.material()).backgroundColor(Theme.glass()).fontColor(Theme.text()).backgroundBlurStyle(BlurStyle.Thin)
      }.width('100%')
      Button('添加定时任务').enabled(!this.submitting).border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).width('100%').height(40).onClick(() => {
        this.addTask();
      }).systemMaterial(Theme.material())
      Text('到点自动开始下载。应用在前台时每分钟检查一次；被杀掉后不会自动执行，打开应用后补执行。')
        .width('100%')
        .fontSize(12)
        .fontColor(Theme.muted())
    }.padding(12).backgroundColor(Theme.surface()).borderRadius(8)
    .margin({ left: inList ? 0 : 16, right: inList ? 0 : 16, bottom: 8 }).alignItems(HorizontalAlign.Start)
  }

  build(): void {
    Stack() {
      Column() {
        // r424：栏高占位改住进 List 首部（见 List 内注）；空态没有
        // List，占位仍在根列渲染（不滚动、无穿栏需求）
        if (this.tasks.length === 0) {
          Column().width('100%').height(this.topInsetVp + 56)
        }

        if (this.tasks.length === 0) {
          this.schedulerFormCard(false)
        }

        if (this.tasks.length === 0) {
          Text('暂无定时任务').padding(16).fontColor(Theme.text()).layoutWeight(1)
        } else {
          List({ space: 8, scroller: PageScrollers.scheduler }) {
            // r424：栏高占位 + 表单卡作 List 首部条目（HomeTab r422
            // 同式）——滚动时表单卡随列表滑走、任务卡钻到宿主标题栏下
            // 成为渐变模糊的作用面（r423 根列形态实测无此效）
            ListItem() {
              Column().width('100%').height(this.topInsetVp + 56)
            }
            ListItem() {
              this.schedulerFormCard(true)
            }
            ForEach(this.tasks, (task: ScheduledTask) => {
              ListItem() {
                Column() {
                  Text(new Date(task.runAt).toLocaleString())
                    .fontSize(14)
                    .fontWeight(FontWeight.Bold)
                    .fontColor(Theme.text())
                  Text(task.url)
                    .width('100%')
                    .fontSize(12)
                    .fontColor(Theme.muted())
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                  Row() {
                    Text(task.repeat === 'daily' ? '每天重复' : '仅一次')
                      .fontSize(12)
                      .fontColor(Theme.muted())
                    Blank()
                    Toggle({ type: ToggleType.Switch, isOn: task.enabled })
                      .onChange(async (v: boolean) => {
                        await Scheduler.getInstance().setEnabled(task.id, v);
                        this.refresh();
                      })
                    Button('删除').border({ width: 1, color: Theme.controlBorder() }).padding({ left: 18, right: 18 }).height(32).fontSize(13).onClick(async () => {
                      await Scheduler.getInstance().removeTask(task.id);
                      this.refresh();
                    }).systemMaterial(Theme.material())
                  }
                }.width('100%').padding(12).backgroundColor(Theme.surface()).borderRadius(8)
                .alignItems(HorizontalAlign.Start)
              }
            })
          }.layoutWeight(1).padding({ left: 16, right: 16 })
        }
      }
    }.padding({ bottom: Immersive.navBarHeightVp }).backgroundColor(Theme.background())
  }

  /** 新建定时任务：今天指定时间（已过就明天），到点自动开始下载。
   * r751：submitting 防重 + 输入快照（成功只清未被改动的输入框）；
   * 链接除协议前缀外还要 hostnameOf 解析出有效主机；
   * Scheduler.addTask 未加载会抛错，这里 catch 提示（第 3 批顺延项） */
  private async addTask(): Promise<void> {
    if (this.submitting) {
      return;
    }
    const urlInput: string = this.url;
    const fileNameInput: string = this.fileName;
    const timeInput: string = this.timeText;
    const url: string = urlInput.trim();
    if ((!url.startsWith('http://') && !url.startsWith('https://')) ||
      hostnameOf(url).length === 0) {
      promptAction.showToast({ message: '请输入有效的 http(s) 下载链接' });
      return;
    }
    const m: RegExpExecArray | null = /^(\d{1,2}):(\d{2})$/.exec(timeInput.trim());
    if (!m) {
      promptAction.showToast({ message: '时间格式不对，如 22:30' });
      return;
    }
    const hour: number = parseInt(m[1], 10);
    const minute: number = parseInt(m[2], 10);
    if (hour > 23 || minute > 59) {
      promptAction.showToast({ message: '时间不对' });
      return;
    }
    const now: Date = new Date();
    const target: Date = new Date(now.getFullYear(), now.getMonth(), now.getDate(), hour, minute, 0);
    if (target.getTime() <= now.getTime()) {
      target.setDate(target.getDate() + 1);
    }
    this.submitting = true;
    try {
      await Scheduler.getInstance().addTask(url, fileNameInput.trim(), target.getTime(),
        this.repeatDaily ? 'daily' : 'once');
      promptAction.showToast({ message: `已安排 ${target.toLocaleString()} 开始下载` });
      if (this.url === urlInput) {
        this.url = '';
      }
      if (this.fileName === fileNameInput) {
        this.fileName = '';
      }
      if (this.timeText === timeInput) {
        this.timeText = '';
      }
      this.refresh();
    } catch (e) {
      promptAction.showToast({ message: `定时失败: ${(e as Error).message || ''}` });
    } finally {
      this.submitting = false;
    }
  }
}
