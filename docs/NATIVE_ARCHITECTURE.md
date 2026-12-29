# PinClip 原生客户端架构提案

**评审稿 · 基线 `9c19aca`**　本文描述目标结构。当前目录见 [项目全景](PROJECT_OVERVIEW.md)，拆分顺序和性能验证见 [任务单](NATIVE_REFACTOR_PLAN.md)。第一批只拆 macOS 的窗口所有权和流程，保留现有 SwiftPM target、WPF 工程和 Rust 工作区。性能调优单独测量、单独提交。

## 1. 哪些代码放在一起

按**功能和资源寿命**组织源码。改一个功能时，开发者应当在同一个目录里找到入口、窗口、状态和视图。只在两个功能确实共用实现时，才把代码提到公共目录。

| 要做的事 | 放在哪里 | 边界 |
| --- | --- | --- |
| 启动、退出、菜单、全局热键分发、连接功能 | `App/` | 只持有应用服务和功能入口，不保存具体窗口、选区、图片或草稿 |
| 窗口的创建、复用、互斥与销毁 | `Features/<功能>/` | 每个窗口只有一个直接所有者。需要协调多个窗口或异步流程时使用 Coordinator |
| 单个窗口行为、显示状态与交互 | 同一功能内的 Controller、ViewModel、View | Controller 管系统窗口，ViewModel 管展示状态，View 处理绘制与输入 |
| 截图与编辑器共用的标注几何、历史、渲染 | `Annotation/` | 不创建窗口，不依赖截图会话或贴图列表 |
| AppKit、Carbon、Win32 等通用系统适配 | `Platform/` | 只封装平台能力，某个功能专用的 AppKit 代码跟随该功能 |
| 原生端访问 Rust、数据模型、事件解码 | `Core/` | 保留一份客户端和回调注册，不持有视图 |
| 持久化、搜索、翻译、OCR、粘贴队列规则 | `crates/pinclip-core/` | 双端共用规则。C ABI 与 JSON 分发留在 `pinclip-ffi` |
| 文案、设计参数、图标、插件模板、版本 | `shared/` 和根目录 `VERSION` | 继续由生成器同步。平台的可复用控件留在原有设计系统 |

## 2. macOS 目标目录

相对 `apps/macos/Sources/PinClipMac/`。下面列出主要文件的最终位置，未列出的文件保持原位。新增目录只是 SwiftPM 源码目录，不增加库、服务进程或常驻线程。

```text
PinClipApp.swift                         应用委托
App/
  AppCoordinator.swift                  组装依赖、连接回调、启停
  AppMenuController.swift               主菜单、状态栏、菜单动作和显示摘要
  DebugBootstrap.swift                  仅 DEBUG 的目录与初始配置
  AutoBackupScheduler.swift             一份备份定时器
  MemoryTrimScheduler.swift             合并回收请求，退出时取消
Features/
  Clipboard/
    ClipboardCoordinator.swift          面板、前台应用恢复、文件权限提示
    ClipboardPanelController.swift      按键监听、隐藏、闲置销毁
    ClipboardViewModel.swift
    ClipboardPanelView.swift
    ClipboardTableView.swift
    ClipboardEditOverlayView.swift
    ClipboardDiffOverlayView.swift
    ThumbnailCache.swift
    PasteStack/
      PasteStackCoordinator.swift       队列悬浮窗、临时热键、串行粘贴
      PasteStackHudController.swift
  Capture/
    CaptureCoordinator.swift            倒计时、冻结、框选、录屏与长截图互斥
    CaptureRegion.swift                 上次选区、屏幕坐标转换
    CaptureExport.swift                 选择输出策略，复用 ScreenFreezeCapture 的裁切实现
    CaptureRecognition.swift            静默 OCR、表格、二维码的一次性任务
    ScreenFreezeCapture.swift
    DelayCaptureCountdownController.swift
    CaptureHudComponents.swift          录屏与长截图共用的控件
    Overlay/
      ScreenshotOverlayController.swift
      ScreenshotOverlayView.swift
    Recording/RecordRegionController.swift
    Scroll/
      ScrollCaptureController.swift
      ScrollCaptureStateMachine.swift
  Pins/
    PinCoordinator.swift                图文贴图集合、隐藏、穿透、菜单计数
    PinPanelController.swift
    TextPinPanelController.swift
    PinViewModel.swift
    PinImageView.swift
    LiveTextImageView.swift
    PinClickThroughControlPanel.swift
  Editor/
    EditorCoordinator.swift             按来源贴图 ID 复用编辑草稿
    EditorWindowController.swift
    EditorViewModel.swift
    EditorView.swift
  Translate/
    TranslateCoordinator.swift          划词请求、目标应用与单窗复用
    TranslatePanelController.swift
    TranslateViewModel.swift
    TranslateView.swift
  Settings/
    SettingsCoordinator.swift           分区跳转、快捷动作与单窗复用
    SettingsWindowController.swift
    SettingsViewModel.swift
    SettingsView.swift
    Sections/                           后续按现有 SettingsSection 逐页拆
Annotation/
  AnnotationCanvasView.swift
  AnnotationGeometry.swift
  AnnotationHistory.swift
  AnnotationRenderer.swift
ImageText/
  OcrTextOverlayView.swift              贴图、翻译与编辑器共用的选字层
  ImageGeometry.swift                   从选字层文件提取的图像适配计算
Core/
  PinClipClient.swift                   句柄、锁、调用和事件桥
  PluginTemplates.swift
Platform/
  SingleInstanceGuard.swift
  HotKeyManager.swift
  ThemeLocaleService.swift
  FullDiskAccess.swift
  SpeechService.swift
  TransientHUDPresenter.swift           跨窗口短提示，单实例展示与撤销
  VisualEffectView.swift                现有 FloatingPanel 等窗口基础设施
DesignSystem/                            通用控件、动效及主题
Generated/                               生成物，路径固定
```

**落地顺序**　先把六个文件内私有控制器移到上面的最终路径。接着按功能迁移所有权，再把相关的 View、ViewModel 和专用平台文件随该功能一起移动。已有文件移动与内部改写分开提交，方便审查历史。不要一次搬完整棵树。

**后续加功能时**　先找谁负责创建资源、谁负责取消任务、谁在关闭时释放资源。三个答案都在同一功能里时，改动通常只涉及该功能目录和测试。比如新增一种表格导出格式应沿用现有截图识别流程，菜单、根协调器和其他窗口无需了解格式细节。新增全局快捷键时，应用层只增加动作映射，具体流程仍由功能入口处理。

**依赖方向**　应用入口连接各功能。功能可以使用 `Core`、`Platform`、`DesignSystem` 和共用的图像处理代码。底层不反向引用功能协调器。跨功能只传动作参数和结果，不传对方的窗口或 ViewModel。测试放在 `apps/macos/Tests/PinClipMacTests/` 下对应功能目录，SwiftPM 同一 target 内保持源文件名唯一。

## 3. macOS 上谁持有谁

下图实线表示强持有，虚线表示动作请求。图中省略通用服务。所有回调向上或跨功能时弱引用接收方，AppKit 对象在主线程创建、显示和释放。

```mermaid
flowchart TB
    App[AppCoordinator] --> Menu[AppMenuController]
    App --> Clip[ClipboardCoordinator]
    App --> Stack[PasteStackCoordinator]
    App --> Cap[CaptureCoordinator]
    App --> Pins[PinCoordinator]
    App --> Edit[EditorCoordinator]
    App --> Trans[TranslateCoordinator]
    App --> Prefs[SettingsCoordinator]
    Clip --> Panel[可隐藏的剪贴板面板]
    Stack --> HUD[启用期间的队列悬浮窗]
    Cap --> Session[当前截图、录屏或长截图会话]
    Pins --> Windows[图片与文字贴图]
    Edit --> Drafts[编辑器草稿窗口]
    Cap -.->|请求接收截图| Pins
    Pins -.->|请求编辑副本| Edit
    Edit -.->|请求新贴图| Pins
    Clip -.->|请求翻译文字| Trans
    Clip -.->|请求翻译图片| Pins
    Prefs -.->|快速启动| Cap
```

**单窗口入口**　翻译与设置各自只持有一个可选的活动控制器，首次显示才创建，关闭回调清空引用。翻译入口负责划词任务和目标应用，设置入口接收已有的 `SettingsQuickActions`。根对象不直接保存这两个窗口。

**动作与通知分开**　菜单与全局热键复用同一组功能入口。设置、剪贴板和编辑器只接收需要的动作闭包。保留 `PinClipClient.onEvent` 一个订阅点，按已有事件枚举转发给功能入口，避免窗口各自重复绑定 FFI 或引入全局事件总线。

| 输入 | 接收者和行为 |
| --- | --- |
| 菜单或热键触发翻译 | 菜单打开空白窗，划词热键先保存目标应用再取词。两条路径复用翻译窗口，切换请求、关窗或退出时作废旧划词请求 ID |
| 剪贴板变化 | 菜单可反馈。面板可见才请求列表刷新，隐藏时不因通知创建面板 |
| 队列变化 | 队列协调器更新悬浮窗和下一条热键，菜单只接收是否启用及条数 |
| 插件、历史、日志、流式增量 | 只通知相关的活动窗口。流式增量交给当前翻译任务，迟到结果不能重新打开窗口 |
| 贴图数量、穿透、隐藏、上次选区变化 | 各自的所有者提供菜单摘要，菜单不持有窗口集合或完整队列 |
| 退出 | 先标记停止并断开事件分发，禁止关闭回调重新注册热键、创建窗口或安排回收。撤销观察者、热键和定时器，取消或排空任务，关闭窗口，最后销毁 FFI 句柄 |

**在途回调**　Rust 在锁内复制回调后于锁外调用，Swift 传入的客户端指针没有额外强引用。解除注册后，已取出的回调仍可能运行。退出时保持回调上下文有效，主线程避免同步等待需要回主线程完成的任务。现有取消流接口作用于当前全局任务，旧窗口的延迟清理不得取消新窗口的翻译。

### 用一次截图检查边界

1. `CaptureCoordinator` 处理权限、重复热键、倒计时和冻结请求 ID。录屏过渡期和长截图导出锁仍由现有控制器判断。
2. 框选结束立即关闭遮罩。只有本次裁切持有冻结图。上次选区只保存显示器 ID 和归一化矩形。录屏与长截图复用同一套 AppKit 和 Quartz 坐标转换。
3. `CaptureExport` 依据动作选择输出。贴图、选字、复制、保存沿用标注与美化。图片翻译、静默 OCR 和表格识别保留标注且关闭美化。二维码沿用原始裁切。
4. 图片翻译仍交给贴图的翻译模式。静默识别只返回内容和反馈。文字翻译才进入翻译面板。避免把这三条路径合成一个会创建窗口的操作。
5. 贴图请求显式返回是否成功接收文件。编辑器按贴图 ID 复用草稿，剪贴板来源每次创建独立副本。编辑后生成的新贴图有新 ID。

| 资源 | 持有和释放约定 |
| --- | --- |
| 剪贴板历史原图 | 数据库存储层持有。编辑、翻译和贴图使用副本，不删除原件 |
| 普通截图的临时 PNG | 现有 `openPinPanel` 默认在创建失败时删除。迁移后由贴图入口保留这项职责，创建成功后由窗口负责。静默识别、复制、保存由任务结束时清理 |
| 长截图待导出的 PNG | 状态机持有。只有贴图创建成功才转移所有权，失败保留文件供重试。复制、保存、另存为成功或主动丢弃、强制退出时由状态机清理 |
| 贴图、编辑、翻译、设置窗口 | 关闭时撤销监听与任务，释放视图、模型和自有图片，移除所有者的强引用。隐藏全部贴图仍保留内容 |
| 剪贴板面板 | 隐藏时停按键监听、预览和无用查询。重开取消回收。现为 20 秒，仓库规范要求 120 秒，分开验证后调整 |
| 粘贴队列和延时截图 | 各自拥有临时热键的注册周期。停止、取消和退出都必须撤销 |

## 4. 第一批改动范围

基于 [AppCoordinator.swift](../apps/macos/Sources/PinClipMac/App/AppCoordinator.swift) 的原始行号。优先把状态和改变它的方法一起迁走。用同一个类的多个 extension 拆文件，仍会让所有功能共享可变状态。

| 原位置 | 迁往 | 完成判据 |
| --- | --- | --- |
| 1574–2491 | 六个对应功能的 Controller 文件 | 原类行为保持，按需调整文件级可见性，保留私有实现细节 |
| 230–452、1312–1363 | 菜单、DebugBootstrap、短提示展示 | 主菜单编辑快捷键不丢失，Debug 数据目录隔离，菜单不反查具体窗口 |
| 473–551、628–707 | Clipboard 与 PasteStack | 普通面板关闭不影响队列，权限提示仍能恢复焦点 |
| 552–627、1378–1537 | Pins 与 Editor | 贴图与草稿的字典由各自功能管理，关闭任一窗口不误删另一份文件 |
| 708–747、1538–1569 | Translate、Settings 入口 | 各自保持单窗，关闭即释放，设置页快速动作仍可用 |
| 748–1311、1364–1377 | Capture，含选区、输出和识别 | 截图入口只管理会话，保留导出重试和任务取消 |
| 45–229、454–472 | 根对象与独立调度器 | 根对象只做组装、启停和转发。没有窗口数组、PNG 路径、图像处理或菜单构造 |

首批不改视觉、热键含义、存储格式或 FFI 协议。按职责验收，不用文件行数作硬门槛。

## 5. 其他工程怎么放

- **Windows**　保留 `App.xaml` 和 `App.xaml.cs` 作为 WPF 入口。后续先把窗口调度放进 `Features/{Clipboard,Capture,Pins,Editor,Translate,Settings}/`。已有 `Windows/*.xaml` 与配对的 `.xaml.cs` 可先留原位，迁移时成对移动并核对资源 URI。复用现有 `Core/ScrollCaptureCoordinator.cs`，保留 `Controls/`、`Styles/`、`Platform/` 和 `Generated/`。
- **Windows 平台差异**　图片翻译走 `TranslateWindow`，剪贴板原图只读借用，传 `ownsTempFile: false`。编辑器修改副本。截图前立即隐藏面板也应走统一清理入口。长截图退出时先执行 `ShutdownAndDrain()`，再释放核心句柄。
- **Rust**　沿用 `clipboard/`、`translate/` 等领域。先保留 `TranslateManager` 的对外 API，后续按测试边界拆 `translate/stream.rs`、`translate/glossary.rs` 和 `translate/http_adapter/{auth,template,response}.rs`。HTTP 协议解析与翻译任务生命周期分开。FFI 保留创建、调用、销毁和事件 ABI，按领域迁移 action 处理函数。
- **后续大文件**　截图遮罩将选区交互、标注输入、浮动工具栏分开。设置页按现有七个分区拆子视图。剪贴板优先提取快速预览，保留现有 AppKit 单表与单个跟踪区域。每次只拆一个拥有明确输入、输出和测试边界的部分。
- **保持原位**　`shared/`、`VERSION`、静态库链接方式、旧版 `src/` 与 `src-tauri/` 不随这次调整迁移。
