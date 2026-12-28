# PinClip 滚动截图修复方案与双端验收清单

**交接对象**　macOS / Windows UI 开发、Rust Core / FFI 开发、测试人员

**当前状态**　双端已接入共享拼接核心。Windows 已运行 Rust 和 WPF 自动化测试，macOS 构建、Swift 测试及双端实机验收待完成。下方勾选项记录已实现的代码。

**目标**　用户能看清已捕获的范围，在失配时安全恢复，在导出失败时保住长图。两端采用相同的状态语义、操作结果和验收标准。

## 1. 先分工，再联调

| 顺序 | 负责人 | 要交付的结果 | 依赖 |
|---|---|---|---|
| P1 · UI | 双端 UI | 保护隐私遮罩、等待首帧、失配即停、导出失败可重试、完成与取消互斥 | 可直接使用现有五种状态，见第 2～4 节 |
| P1 · 核心 | Rust / FFI | 防止静默漏行和重复、隔离会话、校验输入缓冲区、修正高度上限 | 与 UI 并行，见第 5 节 |
| P1 · 联调 | 双端与核心 | 末帧确认、过期回调隔离、结果文件所有权、异常恢复 | 对齐接口后运行第 6 节用例 |
| P2 · 体验 | 双端与核心 | 自适应步长、窄屏布局、预览节流、内存优化 | 先保证每次提交的像素正确 |

**验收底线**　有歧义时保留最后一张可靠预览并暂停。任何失败都不能静默变成“已完成”。UI 无法通过修改提示语修复核心已返回 `stitched` 的错误像素。

## 2. 双端交互约定

下表第一列是建议的客户端状态名。反引号内的五种小写状态来自现有 `ScrollTickResult.status`。尺寸以核心返回的 `width × height` 为准，`added_rows` 只表示本次新增量。

| 界面状态 | 触发条件 | 展示和允许的操作 |
|---|---|---|
| 等待首帧 | 点击长截图或按 L，通过隐私检查后开始采集 | 显示正在准备，允许取消。禁用自动滚动、复制、保存、贴图和回车 |
| 手动采集 | 收到 `initialized` | 展示首帧和尺寸，启用自动滚动与导出。用户滚动时持续采集 |
| 已拼接 | 收到 `stitched` | 更新预览、尺寸和新增行数。无新预览字段时保留旧图。通过匹配后才能安排下一步自动滚动 |
| 等待变化 | 收到 `unchanged` | 保留预览。一次无变化不能推断触底。连续多次有效画面无变化后停止自动滚动，允许继续手动滚动 |
| 需要回滚 | 收到 `too_fast`，或后续核心明确报告匹配歧义 | 立即撤销待发滚轮事件，保留已拼接高度。提示缓慢向上回滚，再小幅向下滚动。保持采集，恢复匹配后回到手动模式 |
| 达到上限 | 收到 `limit_reached` | 停止注入和采样，保留导出、贴图与取消。不得继续请求预览 |
| 采集异常 | 启动失败、持续抓帧失败、推帧失败或屏幕不可用 | 停止自动滚动并提示。已有可靠结果时允许明确选择导出已有部分。无首帧时提供重试或取消 |
| 正在完成 | 复制、保存、贴图或回车 | 停止自动滚动，确认末帧，串行执行一次导出。拦截重复按键、截图热键和重复关闭请求 |
| 导出待重试 | 已生成 PNG，但复制、保存或贴图接管失败 | 保留结果，提供重试、另存为、放弃。禁止重新调用已消费会话的 `scroll_finish` |

**恢复规则**　在“需要回滚”状态下，`unchanged` 可表示已回到上次画面，但不能单独证明断点已经续上。收到可靠的新增行后再清除警告。恢复后由用户决定是否重新开启自动滚动。提前结束时明确告知只导出已拼接部分。

### 2.1 进入前保护隐私

- [x] 工具栏与 L 快捷键共用同一检查。检查发生在关闭原截图窗口、清空标注或设置结束标记之前。
- [x] 检测到隐私遮罩、手工马赛克或正在处理的脱敏任务时，保留原选区和编辑内容，阻止直接切换。解释长截图会重新采集屏幕，原遮罩无法随正文移动。
- [x] 用户先返回编辑，主动处理遮罩后再进入。首屏遮罩不会按固定坐标复制到每一屏。

### 2.2 自动滚动与最后一帧

1. 首帧成功后才允许启动。先记录目标屏幕、选区和光标锚点，再启用自动模式。用户移动光标离开锚点、目标失效或点击停止时，立即撤销待发事件。
2. 一次只发一个滚动指令。等待对应画面稳定并拿到拼接反馈，再安排下一次。两端按实际新增行和可滚动区域高度调节步长，保留足够重叠。不要把 Windows 滚轮刻度直接当成 macOS 像素。
3. `too_fast` 必须在调度下一次输入之前处理。采集错误、无帧回调、成功采到相同画面分开计数。无回调超时先暂停，不能假报触底。
4. 点击完成后先停止滚轮，保留采集通道处理在途帧。滚轮发出后的早期未变化帧不解除等待。完成阶段有在途滚轮时，必须先确认新增行。双端从最新一次拼接重新计算稳定时间，Windows 在工作线程持续补帧确认未变化，macOS 在采样队列上确认静止期。若末帧仍不可信，让用户选择继续调整或仅导出已有部分。
5. 末帧确认后再关闭采集、调用一次 `scroll_finish`。预览解码、PNG 编码及磁盘操作避开 UI 线程，剪贴板交互遵循各平台线程要求。

### 2.3 结果文件由谁清理

| 情况 | 临时 PNG 处理 |
|---|---|
| 复制或保存成功 | 确认目标已接收后删除，显示成功反馈 |
| 复制、保存失败 | 保留路径和重试入口。重试复用同一 PNG，失败原因可见 |
| 贴图 | 贴图窗口成功接管后，由该窗口关闭时清理。接管失败回到待重试 |
| 用户明确放弃 | 仅清理本会话拥有的临时文件，关闭面板，释放采集资源 |
| 旧任务迟到 | 禁止修改新窗口或取消新会话。只回收旧任务独占且未交付的文件 |

PNG 编码或写入失败时，核心保留拼接数据供重试并清理不完整文件。生成成功后会话已消费。如果重试时临时 PNG 已被外部移除，双端提示文件不可用并禁用导出，用户可以关闭窗口。

## 3. UI 开发改动位置

### macOS · Swift + AppKit，最低 macOS 13

| 文件与入口 | 修复要点 |
|---|---|
| [ScreenshotOverlayView.swift](../apps/macos/Sources/PinClipMac/Platform/ScreenshotOverlayView.swift) · `triggerScroll` | 统一处理按钮与 L，复用 `hasActivePrivacyMasks`，补查手工马赛克 |
| [ScrollCaptureController.swift](../apps/macos/Sources/PinClipMac/Platform/ScrollCaptureController.swift) · `show`、`startCapturePipeline`、`stream` | 三个面板显式设置 `hidesOnDeactivate = false`。采集目标屏幕消失时暂停，避免回退到其他屏幕。处理推帧错误，串行管理跨线程停止状态 |
| 同上 · `installKeyMonitor`、`applyTickUI`、`tapAutoScroll`、`finish` | 本地按键监听只覆盖本应用。浏览器获焦后仍须能点击停止、完成和取消。验证 Esc / Return 的实际作用范围，避免拦截其他应用输入。完成期间先排空有效帧 |
| [AppCoordinator.swift](../apps/macos/Sources/PinClipMac/App/AppCoordinator.swift) · `triggerNativeMacScreenshot`、`handleScreenshotAction` | 热键需遵循完成状态。保存错误显式处理，移除失败路径上的无条件删除，确保关闭控制器后仍有结果接收者 |

### Windows · .NET 10 WPF x64

| 文件与入口 | 修复要点 |
|---|---|
| [ScreenshotOverlayWindow.xaml.cs](../apps/windows/PinClip.Windows/Windows/ScreenshotOverlayWindow.xaml.cs) · `PerformScrollCapture` | 复用 `HasActivePrivacyMasks`，在 `Close()` 前完成检查，覆盖快捷键和按钮 |
| [ScrollCaptureWindow.xaml.cs](../apps/windows/PinClip.Windows/Windows/ScrollCaptureWindow.xaml.cs) · `CaptureWorker`、`AutoScrollBtn_Click`、`ApplyTickUi` | 在工作线程处理失配并阻止下一次注入，不能只等 Dispatcher 刷新。处理 `CaptureFrame() == false`，连续失败后进入异常状态 |
| 同上 · `FinishAsync`、`OnClosed` | 先补末帧再退出工作线程。用异步完成信号协调关闭，避免 UI 线程同步等待。超时后仍在运行的任务不得继续写入新会话 |
| [ScrollCaptureWindow.xaml](../apps/windows/PinClip.Windows/Windows/ScrollCaptureWindow.xaml) · `ControlBar` 与 `PositionControlBar` | 以当前显示器工作区和 DPI 测量真实宽度。先折叠提示，再使用带辅助名称的图标按钮或更多菜单。保留停止与取消入口 |
| [App.xaml.cs](../apps/windows/PinClip.Windows/App.xaml.cs) · `StartScreenshotFlow`、`OpenScrollCaptureWindow` | 热键、关闭、重试采用同一状态。将复制或保存的无条件文件删除改为按结果清理 |

## 4. 视觉、文案与预览

- 遵守 [AGENTS.md](../AGENTS.md) 和 [Vivid Glass 设计方案](design-overhaul.md)。工具栏沿用 L2 浮层，操作顺序统一。正常、警告、失败同时用文字或图标表达，避免只靠颜色。落地时同步勾选对应设计项并记录新增决策。
- 默认将工具栏和预览放在选区外。空间不足先收起预览，工具栏进入紧凑布局。全屏选区必须验证工具栏、边框和预览不会写入最终 PNG。预览不可见时跳过生成与解码。
- 颜色、字号、间距、圆角、阴影和动效取自 [tokens.json](../shared/design/tokens.json)，图标取自 [icons.json](../shared/icons/icons.json)。适配浅色、深色、减少动态效果及键盘操作。
- 复用 `scroll_hint`、`scroll_too_fast`、`scroll_limit_reached`、`scroll_auto_on`、`scroll_auto_stop`、`scroll_finish_*`。以下为文案提案，实施时先查找可复用键，再同步更新 [zh-CN.json](../shared/i18n/zh-CN.json) 和 [en.json](../shared/i18n/en.json)。禁止直接改生成文件。

| 建议资源键 | 中文 | English |
|---|---|---|
| `scroll_preparing` | 正在准备长截图… | Preparing capture… |
| `scroll_privacy_blocked` | 长截图会重新采集屏幕，无法保留当前遮罩。请返回检查。 | Scrolling capture cannot keep your redactions. Go back to review them. |
| `scroll_too_fast`（修改现有键） | 拼接已暂停，请稍向上回滚，再缓慢向下滚动 | Stitching paused. Scroll up a little, then slowly down. |
| `scroll_capture_interrupted` | 采集已中断，已保留拼接结果 | Capture interrupted. Your stitched image is still available. |
| `scroll_export_partial` | 仅导出已拼接部分 | Export captured portion only |
| `scroll_export_retry` | 导出失败，长图已保留。请重试或另存为。 | Export failed. Your image is still available. Retry or save as. |

## 5. Rust / FFI 配合项

### 现有契约与兼容改法

双端调用 `scroll_start` → `pinclip_scroll_push_bgra_v2` → `scroll_finish` 或 `scroll_cancel`，使用启动时返回的 `session_id`。旧推帧 ABI 仍可用。匹配不可靠时用 `too_fast` 提示回滚，过期会话的推帧和完成请求返回 `scroll_session_stale`，过期取消请求不影响新会话。

- [x] **会话隔离**　每个 handle 独立持有会话。两端检查回调的会话标识和关闭状态。销毁无关 handle 不影响当前截图。
- [x] **缓冲区边界**　在构造 Rust slice 前检查非空、最小尺寸、`stride >= width × 4`、乘法溢出及 `isize::MAX`。v2 推帧函数同时核验 `stride × height <= buffer_len`。
- [x] **匹配与回滚**　从 BGRA 提取分散在多个区域的特征。候选位移包含 0、1～3 px 和反向移动。低置信度时逐行补搜并复核重叠区。多个相距较远的候选同样可信时，即使误差为零也先暂停。失败和回滚期间保留最后成功的参考帧。
- [x] **固定页脚**　用多帧证据确认边界，允许局部变化和重新识别。单行变化不能把整个固定栏永久写入正文。首帧、页脚变化和新增长度一起核算，始终满足 `正文高度 + 页脚高度 ≤ max_height`。
- [x] **低内存**　按行转换需要追加的内容，PNG 编码器流式写入文件，总像素预算为 5200 万。Windows Debug DLL 合成帧测试使用 3840×2160 视口，输出高 13541 px，关闭预览。无页脚和 40 行页脚的测试进程峰值工作集分别为 246.8 MiB 和 247.1 MiB。

**代码位置**　[拼接与会话管理](../crates/pinclip-core/src/scroll_stitch.rs) · [FFI 实现](../crates/pinclip-ffi/src/lib.rs) · [C 头文件](../crates/pinclip-ffi/include/pinclip.h) · [Swift 客户端](../apps/macos/Sources/PinClipMac/Core/PinClipClient.swift) · [C# 原生声明](../apps/windows/PinClip.Windows/Core/PinClipNative.cs) · [C# 客户端](../apps/windows/PinClip.Windows/Core/PinClipClient.cs) · [C# 返回模型](../apps/windows/PinClip.Windows/Core/Models.cs)

## 6. 回归测试与验收

### 6.1 双端必须跑同样的操作序列

用可替换的采集源、滚轮发送器和导出器记录调用次数，避免单元测试真实滚动桌面。macOS 在 [PinClipMacTests](../apps/macos/Tests/PinClipMacTests) 增加状态测试，Windows 复用 [WPF 测试入口](../apps/windows/PinClip.Windows.Tests/Program.cs) 的 STA、Dispatcher 与离屏测量方式。真实窗口加载会开始采集，布局测试要隔离该副作用。

| 编号 | 操作或模拟输入 | 必须满足 |
|---|---|---|
| UI-01 | 首帧延迟时点自动、按回车，随后取消 | 零次滚轮、零次导出，迟到的帧不重开窗口 |
| UI-02 | 首帧 → 自动 → `too_fast` → 多次 `unchanged` → `stitched` | 从失配开始新增滚轮事件为零，预览不倒退，成功续接后仍是手动模式 |
| UI-03 | 分别模拟静止页面、无回调、采集失败、达到上限 | 只有有效不变帧参与触底判断。异常可见，到上限后不再采样 |
| UI-04 | 已脱敏时分别点击按钮和按 L | 保留已有遮罩和选区，零次启动实时采集 |
| UI-05 | 最后一次滚动后立即按回车，再连按回车与截图热键 | 最后一段存在且只出现一次，结束操作只调用一次，旧结果不会关闭新窗口 |
| UI-06 | 模拟剪贴板及回退均失败、桌面不可写、贴图打开失败 | 同一 PNG 可重试或另存。成功、明确放弃或贴图关闭后临时文件释放 |
| UI-07 | 点击浏览器使 PinClip 失焦，再继续滚动 | 控制栏仍可见，可停止、完成、取消。验证焦点及快捷键没有误操作目标应用 |
| UI-08 | 1080 px 竖屏、Windows 200% 缩放、英文警告状态，另测 Mac Retina 与多屏 | 540 DIP 宽下取消与停止仍可操作。全屏选区结果没有工具栏、边框或预览 |
| UI-09 | 采集、取消、重开循环，模拟旧会话迟到 | 不串图、无残留定时器或监听器、旧回调不影响新会话，临时文件按归属清理 |
| UI-10 | 自动滚轮发出后立即按回车，先收到旧画面，再连续两次拼接；另测始终只有旧画面 | 两次新增内容都收进长图，最后一段稳定后导出一次。滚轮始终未确认时，请用户确认只导出已拼接部分 |

### 6.2 核心复现用例与边界检查

R-01～06 在修复前用合成 BGRA 帧调用真实 FFI 复现，R-07 来自静态审查。应补充 Rust 自动化测试，针对成图用例逐行比较导出 PNG 的像素。仅断言高度或 `stitched` 会漏掉正文被覆盖的错误。

| 编号 | 输入 | 修复前 | 验收目标 |
|---|---|---|---|
| R-01 | 240×256，每 32 行循环，左 8 列标记分组，偏移 0、40、80 | 每次只加 8 行，得到 272 行 | 匹配成功时应为 336 行且分组连续。无法唯一定位时应暂停 |
| R-02 | 240×100，文档第 y 行灰度为 2y，偏移 0、2、4、6 | 输出 112 行 | 输出 106 行，无重复行 |
| R-03 | 240×360，底部固定 20 行，偏移 0、80、160、240。从偏移 160 起仅改变页脚最后一行 | 总高度 600 正确，按零计数的 420～439、500～519 行错误 | 600 行与基准逐像素相同，固定栏只出现一次 |
| R-04 | 上限 512，首帧高 480、固定页脚 40、下滚 64。另测首帧高 600 | 先后得到 544、600 行 | 两种情况都不越限，导出高度与 UI 一致 |
| R-05 | 240×360 高频随机纹理，分别测试 60～99 px 位移 | 40 个位移仅 10 个匹配 | 对有唯一精确重叠的样本逐一还原真实位移。该样本用于压力测试 |
| R-06 | handle A 开始并提交首帧，销毁独立 handle B，再给 A 推帧 | A 报会话不存在 | A 可正常继续。另测旧会话的取消与结束均不能影响新会话 |
| R-07 | 合法行填充、过短 stride、长度不足、尺寸溢出 | 静态审查发现边界风险 | 合法输入通过，非法输入在创建 slice 前返回错误。用长度校验单测，禁止传入无效指针 |

复现 R-01 时，每行主体灰度取 `(y % 32) × 8`，左 8 列灰度取 `floor(y / 32) × 16`。R-03～R-05 的随机正文可用 Python 的 `random.Random(42).randbytes(2000 * 240 * 4)`，按 BGRA 自上而下截取。R-03 固定栏灰度为 128，变动行改为 60，同时保留完全静态的对照用例。R-04 视口宽 240，固定栏填黑。R-05 视口为 240×360，每个位移单独新建会话，先输入偏移 0 的首帧再输入目标帧。

### 6.3 从仓库根目录验证

修改共享资源后先运行 `python3 shared/gen-resources.py`，提交两端生成结果。以下命令供修复后执行。

```sh
python3 shared/gen-resources.py --check
cargo test -p pinclip-core scroll_stitch
cargo test -p pinclip-ffi ffi_lifecycle_and_invoke_roundtrip
cargo test --workspace
cargo clippy --workspace --all-targets -- -D warnings
git diff --check
```

Windows 使用 .NET 10 的可执行测试工程。

```powershell
cargo build -p pinclip-ffi
dotnet build apps/windows/PinClip.Windows/PinClip.Windows.csproj -c Debug
dotnet run --project apps/windows/PinClip.Windows.Tests/PinClip.Windows.Tests.csproj -c Debug
```

macOS 先更新本机架构的静态库，再运行 Swift 测试。发布前覆盖 arm64、x86_64 和 macOS 13 兼容性。

```sh
export MACOSX_DEPLOYMENT_TARGET=13.0
./apps/macos/dev-macos.sh --build-only
swift test --package-path apps/macos
```

**待实机验收**　运行 macOS 构建和 Swift 测试。双端用合成内容或已脱敏样例走查 UI-01～09，重点核对浏览器失焦操作、多屏坐标、全屏排除浮层和高 DPI 窄屏布局。Windows 的离屏布局测试只覆盖模拟尺寸。
