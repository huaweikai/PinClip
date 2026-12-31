# PinClip 视觉与动效改版方案 · “Vivid Glass 灵动玻璃”

> [!IMPORTANT]
> 这是整个改版的**唯一参照文档**。写代码时每完成一项就勾选对应 `[ ]`，新决策追加到文末「决策记录」。所有颜色、尺寸、动效参数必须先进 `shared/design/tokens.json`，再通过 `gen-resources.py` 生成，**禁止在 Swift/C# 中硬编码**（遵守 AGENTS.md）。

---

## 0. 设计定位

**一句话**：通透的毛玻璃底子 + 一道会发光、会流动的品牌极光色 + 有弹性、有手感的动效，外加一个记得住的招牌动作「钉住」。

| 关键词 | 含义 | 反面（避免） |
|---|---|---|
| **灵动** | 弹簧动效、轻微回弹、元素“从哪来回哪去” | 拖沓、为动而动、超过 400ms 的常规动画 |
| **通透** | 分层毛玻璃、细描边、顶部内高光 | 大面积纯色块、厚重投影 |
| **有电感** | 品牌极光渐变只出现在“焦点”上：选中、主按钮、扫描线、成功反馈 | 满屏渐变、彩虹化 |
| **利落** | 键盘优先、反馈即时（≤16ms 响应，动画可打断） | 动画期间阻塞输入 |

**参考气质**：Raycast（键盘流 + 选中指示）、CleanShot X（截图后的飞行反馈）、Arc（品牌渐变的克制使用）、Linear（细描边 + 内高光）。

---

## 1. 视觉语言

### 1.1 色彩系统

**品牌极光渐变（Aurora）** —— 在现有蓝→靛基础上加一个紫色尾巴，增加个性：

| Token | Light | Dark | 用途 |
|---|---|---|---|
| `aurora.start` | `#2973FC` | `#3B82F6` | 渐变起点 |
| `aurora.mid` | `#4F66F2` | `#6366F1` | 渐变中段 |
| `aurora.end` | `#8B5CF6` | `#A78BFA` | 渐变终点（新增） |
| `aurora.glow` | `#4F66F2 @ 35%` | `#818CF8 @ 45%` | 焦点光晕、选中外发光 |

**语义色**：macOS 补齐与 Windows `windows_theme` 同一套命名，tokens 结构改为平台无关的 `theme.light / theme.dark`，两端都从这里生成（Windows 现有 Brush 名称保留映射）。

| 语义组 | Token |
|---|---|
| 表面 | `surface.base` `surface.raised` `surface.overlay` `surface.solid` |
| 卡片 | `card.rest` `card.hover` `card.selected` `card.pressed` |
| 描边 | `border.hairline` `border.strong` `border.highlight`（顶部内高光） `divider` |
| 文字 | `text.primary` `text.secondary` `text.tertiary` `text.onAccent` |
| 强调 | `accent.fg` `accent.fill` `accent.hover` `accent.soft` |
| 状态 | `success` `warning` `danger` + 各自 `.soft` |
| 控件 | `input.rest` `input.hover` `input.focusRing` `keycap` `toggle.off` `scrollThumb` |

**内容类型色（个性来源之一）** —— 剪贴板条目按类型着色的小徽章：

| 类型 | 颜色 | 图标语义 |
|---|---|---|
| 纯文本 | Slate `#64748B` | `text` |
| 链接 | Sky `#0EA5E9` | `link` |
| 代码 | Violet `#8B5CF6` | `code` |
| 图片 | Emerald `#10B981` | `image` |
| 颜色值 | 直接显示该颜色色块 | — |
| 文件 | Amber `#F59E0B` | `file` |

### 1.2 表面与层级（Glass Elevation）

| 层级 | 场景 | 材质 | 描边 | 阴影 |
|---|---|---|---|---|
| **L0** | 窗口底 | macOS `.hudWindow`/`.popover`；Win Mica/Acrylic | — | — |
| **L1** | 卡片、输入框 | `card.rest` 半透明叠加 | `border.hairline` 1px + 顶部 `border.highlight` 1px | 无 |
| **L2** | 浮动工具栏、Popover | 更强毛玻璃 + `surface.overlay` | `border.strong` | `shadow.float` |
| **L3** | Pin 贴图、HUD | 内容本体 / `surface.overlay` | `border.strong` | `shadow.lifted`（拖动时 → `shadow.dragging`） |

**阴影 tokens**：`shadow.float (y4 blur16 12%)`、`shadow.lifted (y10 blur30 22%)`、`shadow.dragging (y18 blur44 30%)`。
> [!WARNING]
> 遵守 AGENTS.md：列表行**禁止**逐行 `.shadow()`。阴影只用于窗口级/浮层级元素；macOS 用 `NSWindow.hasShadow` 或单个 `CALayer.shadowPath`（必须设 `shadowPath` 避免离屏渲染）。

### 1.3 圆角（同心原则）

外圆角 = 内圆角 + 内边距。

| Token | 值 | 用途 |
|---|---|---|
| `radius.window` | 16 | 剪贴板面板、翻译窗、编辑器外框 |
| `radius.card` | 11（保留） | 列表行、卡片 |
| `radius.control` | 8（保留） | 按钮、输入框 |
| `radius.chip` | 999 | 胶囊筛选、HUD、浮动工具栏 |
| `radius.pin_window` | 8（保留） | Pin 贴图 |

### 1.4 间距与字号

- **间距刻度**：`space.1=4  2=8  3=12  4=16  5=20  6=24  8=32`，所有 padding/gap 只从这里取。
- **字号层级**（macOS SF Pro / Windows Segoe UI Variable）：

| Token | 尺寸/字重 | 用途 |
|---|---|---|
| `type.display` | 22 / semibold | 设置页标题、空状态标题 |
| `type.title` | 15 / semibold | 窗口标题、分组标题 |
| `type.body` | 13 / regular | 正文、列表主文本 |
| `type.caption` | 11 / medium | 时间、来源 App、辅助信息 |
| `type.mono` | 12 / SF Mono · Cascadia Mono | 代码、颜色值、尺寸标签 |

### 1.5 图标

- 统一字重：SF Symbols `.medium`，Segoe Fluent 对应 Regular；尺寸档 `13 / 15 / 18`。
- 选中态图标可用 aurora 渐变填充（macOS `foregroundStyle(LinearGradient)`；Windows `OpacityMask`）。
- 继续通过 `shared/icons/icons.json` 维护映射，新增：`link`、`code`、`file`、`sparkles`（AI/翻译）、`scan`（OCR）。

### 1.6 空状态与插画

- 剪贴板空、搜索无结果、插件为空：一个大号线性图标 + aurora 渐变光晕 + 一行 `type.title` + 一行快捷键提示（Keycap 组件）。
- 不引入位图插画，全部代码绘制，保持包体与内存最小。

---

## 2. 动效语言

### 2.1 动效 Tokens（双端共用）

**时长**

| Token | 值 | 用途 |
|---|---|---|
| `motion.instant` | 90ms | 悬停、按下、颜色变化 |
| `motion.fast` | 140ms | 关闭/消失、Tooltip |
| `motion.normal` | 220ms | 出现、页面切换、指示器移动 |
| `motion.slow` | 340ms | 大面积布局变化 |
| `motion.signature` | 480ms | 招牌动作（飞行、钉住） |
| `motion.stagger` | 18ms/项，最多 6 项 | 依次入场 |

**弹簧**

| Token | macOS `spring(response:dampingFraction:)` | Windows 近似曲线 | 性格 |
|---|---|---|---|
| `spring.snappy` | 0.28 / 0.86 | `cubic-bezier(0.2, 0.9, 0.25, 1)` | 指示器、键盘导航 |
| `spring.bouncy` | 0.38 / 0.68 | `BackEase(EaseOut, Amplitude 0.35)` | 窗口弹出、钉住、成功反馈 |
| `spring.gentle` | 0.50 / 0.92 | `cubic-bezier(0.25, 0.8, 0.3, 1)` | 页面切换、大块内容 |
| `ease.exit` | `easeIn` 0.4,0,1,1 | 同 | 所有消失 |

### 2.2 编排规则

1. **出现慢、消失快**：入场 `normal + bouncy`，退场 `fast + ease.exit`。
2. **空间连续性**：元素从触发点出现（面板从光标位置、工具栏从选区底边、Pin 从截图选区），消失时回到/飞向目的地。
3. **只动 `opacity` / `transform`**：不动画 frame/layout（列表、窗口尺寸除外的特定场景需单独评审）。
4. **永远可打断**：新动画从当前呈现值继续（macOS `CASpringAnimation` + `presentation()`；SwiftUI 天然支持；WPF 用 `HandoffBehavior.SnapshotAndReplace`）。
5. **尊重系统设置**：macOS `NSWorkspace.shared.accessibilityDisplayShouldReduceMotion`、Windows `SystemParameters.ClientAreaAnimation`。开启时：位移/缩放→纯淡入淡出，扫描线/流光→静态。设置页另提供「动效强度：完整 / 简化 / 关闭」。
6. **空闲零开销**：窗口隐藏时停止所有循环动画（流光、扫描线、渐变流动），CPU 必须回到 0%。

### 2.3 招牌动效（个性核心，优先保证质量）

| # | 名称 | 描述 |
|---|---|---|
| ⭐1 | **钉住 Pin Drop** | 截图选区 → 选区“抬起”(scale 1.02 + 阴影加深) → 沿弧线飞到贴图位置 → 落下时 scale 1.04→1 回弹 + 阴影收紧 + 角落图钉图标 pop。`signature + bouncy` |
| ⭐2 | **极光选中条 Aurora Indicator** | 列表/工具栏/分段控件中唯一一块渐变指示器，在选项间用 `snappy` 弹簧滑动，带柔和外发光 |
| ⭐3 | **扫描光 Scan Beam** | OCR/翻译时一道 aurora 渐变光带自上而下扫过图片，识别出的文字框随光带依次浮现 |
| ⭐4 | **飞入去处 Fly-to-Destination** | 复制 → 缩略图缩小飞向菜单栏图标；保存 → 飞向右下并淡出，同时 HUD 显示文件名 |
| ⭐5 | **对勾变形 Check Morph** | 所有“复制”按钮点击后图标 morph 成对勾（scale 0.6→1.1→1 + 绿色），1.2s 后还原 |

---

## 3. 组件库（双端同名、同规格）

| 组件 | 规格要点 | 动效 |
|---|---|---|
| `PinButton.primary` | aurora 渐变填充 + 内高光 + `text.onAccent` | 悬停亮度 +6%、按下 scale 0.97 (`instant`) |
| `PinButton.secondary / ghost / icon` | L1 卡片底 / 透明 | 悬停 `card.hover` 渐变过渡 |
| `PinCard` | L1：hairline + 顶部 highlight，`radius.card` | 悬停背景渐变；选中交给 Aurora Indicator |
| `PinSegmented` | 胶囊轨道 + 滑动指示块 | ⭐2 |
| `PinChip` | 筛选标签，类型色点 + 文本 | 选中时背景淡入类型色 soft |
| `PinSearchField` | 胶囊，聚焦时 `input.focusRing` aurora 光晕 | 光晕 opacity 0→1 `fast` |
| `PinFloatingToolbar` | L2，`radius.chip`，按钮 30×30 | 入场 scale 0.92→1 + 按钮 stagger |
| `PinHUD`（Toast） | 屏幕居中下方胶囊，图标 + 文本 | 自下 8px 弹入 `bouncy`，1.4s 后 `fast` 淡出 |
| `PinKeycap` | 快捷键显示 | 录制快捷键时呼吸脉冲 |
| `PinSkeleton` | 占位条 + 流光 | 流光 1.2s 循环，窗口隐藏即停 |
| `PinEmptyState` | 图标 + 光晕 + 标题 + Keycap 提示 | 入场 gentle 淡入 + 上移 6px |
| `PinTypeBadge` | 18×18 圆角徽章，类型色 soft 底 + 类型色图标 | — |

**落地位置**
- macOS：`apps/macos/Sources/PinClipMac/DesignSystem/`（新建）→ `Theme.swift`（语义色/阴影/字号解析）、`Motion.swift`（时长/弹簧 + ReduceMotion 判断）、`Components/*.swift`、`AppKit/WindowAnimator.swift`、`AppKit/AuroraIndicatorLayer.swift`。
- Windows：`Styles/DesignSystem.xaml` 拆分为 `Theme.xaml`、`Motion.xaml`（Storyboard 资源）、`Controls.xaml`；`Platform/WindowAnimator.cs`。

---

## 4. 逐界面方案

### 4.1 剪贴板面板（最高频，第一优先）

**视觉**
- 窗口 `radius.window`，L0 材质 + 1px `border.strong` 外描边 + 顶部内高光。
- 顶部：`PinSearchField` + 类型筛选 `PinChip` 行（全部/文本/链接/图片/代码/文件），筛选切换用 ⭐2 指示器。
- 行：左 `PinTypeBadge`，主文本 `type.body` 两行截断，副信息（来源 App 图标 + 时间）`type.caption`；图片行显示圆角缩略图；颜色行显示色块 + hex（`type.mono`）。
- 右侧 `⌘1–9` Keycap 只在按住 ⌘ 时淡入。
- 选中：**单个** `AuroraIndicatorLayer` 覆盖在 NSTableView 上（左侧 3px 渐变条 + `card.selected` 底 + 外发光），不进入 cell，符合“单一 tracking area / 无逐行效果”规则。
- 空状态 / 无结果：`PinEmptyState`。

**动效**
- [x] 呼出：从光标位置为锚点 scale 0.96→1 + opacity + y 6px，`normal + bouncy`；关闭 `fast` 反向。0ms 复开路径保持不变（隐藏不销毁）。
- [x] 键盘 ↑↓：指示器 `snappy` 滑动；长按连续滚动时指示器直接跟随，不排队。
- [x] 鼠标悬停：行背景 `instant` 渐变（table 级 tracking area 驱动）。
- [x] 新条目到达（面板打开时）：`insertRows(withAnimation: .slideDown)` + 该行一次 aurora 光晕脉冲。
- [x] 删除：行 `effectFade + slideLeft`。
- [x] 收藏/置顶：星标 `bouncy` 弹跳 + 粒子感微光（可选）。
- [x] 粘贴：选中行 120ms 高亮闪烁 → 面板 `fast` 收起 → 触控板 haptic。
- [x] 首次打开（ViewModel 冷启动）：前 6 行 `stagger` 入场；热启动不播放，保证 0ms 体感。

- [x] 双端剪贴板对比保留所选文本和相邻项。长文本折叠未变区域，超出预览预算显示提示，导出时生成完整内容。
- [x] 双端预览在全文就绪后启用二维码，切换记录或关闭预览会丢弃旧请求。
- [x] 剪贴板结果就绪后才接受粘贴，查询和筛选变化时立即停用旧结果。空历史、无匹配和加载失败分别提示。
- [x] `Tab` 保留常规焦点导航，`Ctrl+Tab` 和 `Ctrl+Shift+Tab` 循环筛选。删除快捷键仅在列表拥有焦点时生效。

### 4.2 截图遮罩

**视觉**
- 遮罩暗度 45%（Dark）/ 35%（Light）。
- 选区描边：1.5px aurora 渐变描边（静态），8 个控制点为白色圆点 + 细阴影。
- 尺寸标签：选区左上角外侧 `PinHUD` 迷你胶囊，`type.mono`。
- 放大镜 Loupe：圆形 L2，像素网格 + 中心十字 + 底部 hex 色值，可直接复制颜色（已有 `copyColor`）。
- 工具栏：`PinFloatingToolbar`，吸附选区下方，空间不足时翻到上方。

**动效**
- [x] 进入：遮罩 opacity 0→1 `fast`（定格画面瞬间出现，暗层渐入）。
- [x] 选区拖动：零延迟跟手；松手时描边一次轻微“呼吸”确认。
- [x] 工具栏：从选区底边 `bouncy` 弹出 + 按钮 stagger；选区移动时工具栏 `snappy` 跟随。
- [x] 工具切换：⭐2 指示器。
- [x] 确认动作：60ms 白闪 → 根据动作播放 ⭐1 钉住 / ⭐4 飞入去处 / ⭐3 扫描（翻译）。
- [x] 取消（Esc）：遮罩 + 选区 `fast` 淡出。
- [x] Windows 工具栏在可用宽度内换行。复制、保存和贴图直接可见，表格 OCR、录屏、长截图及更多选项通过文字菜单进入。

### 4.3 Pin 贴图窗口（招牌所在）

**视觉**
- `radius.pin_window` + 1px `border.strong` + `shadow.lifted`；聚焦时描边改为 aurora 细光边（可设置关闭）。
- 悬停时右上角出现迷你 L2 工具条（缩放%、透明度、OCR、翻译、复制、关闭）。

**动效**
- [x] 出现：⭐1 钉住。
- [x] 拖动：抬起（scale 1.01 + `shadow.dragging`），松手 `bouncy` 落下；靠近屏幕边缘/其他 Pin 时磁吸 + haptic。
- [ ] 滚轮缩放：平滑插值，HUD 显示百分比；透明度调整同理。
- [x] 悬停工具条：`fast` 淡入，离开延迟 400ms 淡出。
- [x] 关闭：scale 0.92 + opacity `fast`，然后立即释放图片与临时 PNG（保持 AGENTS 生命周期规则）。
- [ ] 双击折叠为小缩略图（可选，P2）：`gentle` 缩放。

### 4.4 编辑器

- [x] 工具栏改为底部居中悬浮 `PinFloatingToolbar`（L2 胶囊），工具切换 ⭐2。
- [x] 颜色色板：选中色 scale 1.15 + 白色外环 `snappy`；描边粗细预设用 `PinSegmented`。
- [x] 撤销/重做：无可撤销时按钮轻微左右摇晃（`instant` ×3）。
- [x] 导出/复制成功：⭐5 + `PinHUD`。
- [x] 画布本身保持 AppKit `NSView` + 离屏 `CGImage` 合成，不加任何 SwiftUI 动画（性能规则）。

### 4.5 翻译 / OCR

- [x] OCR 进行中：⭐3 扫描光；识别结果框按阅读顺序 stagger 浮现（最多前 20 个做动画，其余直接显示）。
- [x] 翻译加载：`PinSkeleton` 3 行流光。
- [x] 译文到达：按段落淡入 + 上移 4px；若插件为流式输出，逐段追加淡入。
- [ ] 语言互换按钮：点击旋转 180° `bouncy`，两侧语言标签交叉淡入。
- [x] 复制按钮：⭐5。
- [x] 错误态：`danger.soft` 卡片 + 重试按钮，卡片入场轻微左右摇晃一次。

### 4.6 设置

- 保留原生 `NavigationSplitView` + `.listStyle(.sidebar)`（AGENTS 规则）。
- 侧栏每项前加 22×22 圆角彩色图标徽章（类似系统设置），颜色取类型色/aurora，形成个性。
- [x] 页面切换：内容区 opacity + x 8px `gentle`。
- [ ] 页面头部：大号渐变图标徽章 + `type.display` 标题。
- [x] 快捷键录制：`PinKeycap` 呼吸脉冲；录制成功 `bouncy` 定格；冲突 `danger` 摇晃。
- [x] 插件卡片：`PinCard`，启用切换时左侧色条淡入。
- [x] 关于页：App 图标 + aurora 渐变缓慢流动背景（仅该页可见时运行）。
- [x] 新增设置项：「动效强度」「Pin 聚焦光边」「音效」——文案走 `shared/i18n`。（动效强度 + Pin 聚焦光边已双端落地；音效待资源补齐）
- [x] Windows 剪贴板策略、快捷键和备份设置显示未保存状态，切页保留草稿。关闭前确认是否放弃。

### 4.7 菜单栏 / 托盘图标

- [x] 新剪贴条目捕获：图标一次极轻微的“点头”动画（可在设置中关闭，默认开）。
- [ ] ⭐4 飞入去处的目的地。

### 4.8 声音与触感（个性加分项）

| 事件 | 触感（macOS 触控板） | 音效（默认关，可开启） |
|---|---|---|
| 截图确认 | `.generic` | 轻快门声 |
| Pin 落下 / 磁吸 | `.alignment` | 轻“嗒” |
| 粘贴 | `.levelChange` | — |
| 错误 | — | 系统 `NSSound.beep` 替代为柔和提示音 |

音效文件放 `shared/sounds/`（新建，需在生成器/README 中登记），体积每个 < 30KB。

---

## 5. Tokens 结构调整（`shared/design/tokens.json`）

```jsonc
{
  "brand":   { "aurora": { "start": "...", "mid": "...", "end": "...", "glow": "..." } },
  "theme": {
    "light": { "surface.base": "...", "card.rest": "...", "text.primary": "...", /* ... */ },
    "dark":  { /* 同名 key，生成器校验 light/dark key 一致 */ }
  },
  "content_types": { "text": "#64748B", "link": "#0EA5E9", "code": "#8B5CF6",
                     "image": "#10B981", "file": "#F59E0B" },
  "radii":   { "window": 16, "card": 11, "control": 8, "chip": 999, "pin_window": 8 },
  "spacing": [4, 8, 12, 16, 20, 24, 32],
  "type":    { "display": [22, "semibold"], "title": [15, "semibold"], "body": [13, "regular"],
               "caption": [11, "medium"], "mono": [12, "regular"] },
  "shadow":  { "float": { "y": 4, "blur": 16, "opacity": 0.12 }, "lifted": {...}, "dragging": {...} },
  "motion": {
    "duration": { "instant": 90, "fast": 140, "normal": 220, "slow": 340, "signature": 480, "stagger": 18 },
    "spring":   { "snappy": { "response": 0.28, "damping": 0.86, "bezier": [0.2, 0.9, 0.25, 1] },
                  "bouncy": { "response": 0.38, "damping": 0.68, "back_amplitude": 0.35 },
                  "gentle": { "response": 0.50, "damping": 0.92, "bezier": [0.25, 0.8, 0.3, 1] } }
  },
  "annotation_palette": [ /* 保留 */ ], "stroke_presets": [ /* 保留 */ ]
}
```

**生成器改动**
- [x] `gen-resources.py` 生成 Swift `DesignTokens.Theme / Aurora / ContentType / Radius / Space / TypeScale / Shadow / Motion`（分组 `static let`，不用巨型 switch）。
- [x] 生成 C# 对应常量 + 一份 `Generated/ThemeBrushes.xaml`（ResourceDictionary），替代手写 Brush。
- [x] 保持 `windows_theme` 旧 key → 新语义 key 的映射期，迁移完成后删除。
- [x] 校验：light/dark key 一致；保持幂等（内容不变不写文件）。

---

## 6. 技术实现要点

### macOS（13.0+ 约束）

> [!CAUTION]
> 不可用（macOS 14+）：`PhaseAnimator`、`keyframeAnimator`、`.spring(duration:bounce:)` 新签名、`@Observable`、双参数 `onChange`、`symbolEffect`。需要时一律 `#available(macOS 14.0, *)` 包裹并提供 13 的降级。

- **窗口出现/消失**：`WindowAnimator` 对 `contentView.layer` 做 `CASpringAnimation`（transform scale/translation）+ `NSAnimationContext` 动画 `window.alphaValue`；**不要**动画 `window.setFrame`（开销大、易掉帧）。锚点设为光标/选区相对位置。
- **Aurora Indicator**：`CAGradientLayer` + `CAShapeLayer` mask，作为 `NSTableView` 的 overlay 子层，位置用 `CASpringAnimation` 驱动；行高从已有 O(1) 高度缓存取。
- **扫描光**：单个 `CAGradientLayer` 做 `position.y` 动画，`speed` 由 ReduceMotion 控制；结束 `removeAllAnimations` + 移除图层。
- **飞行动画（钉住/飞入去处）**：使用一个临时透明无边框 `NSPanel` 承载快照 `CALayer`（直接复用 `CGImage`，不复制位图），动画结束即关闭释放。
- **SwiftUI 部分**：`withAnimation(.spring(response:dampingFraction:))`、`matchedGeometryEffect`、`.transition(.asymmetric(...))`，全部从 `Motion` 取参数。
- **触感**：`NSHapticFeedbackManager.defaultPerformer`。
- **内存**：所有动画闭包 `[weak self]`；`CAAnimationDelegate` 用弱代理包装避免循环引用。

### Windows（.NET 10 WPF）

- 动画只作用于 `RenderTransform` / `Opacity`，禁止 `LayoutTransform`；动画元素开启 `CacheMode=BitmapCache`。
- 弹簧用 `BackEase` / 自定义 `IEasingFunction`（实现阻尼弹簧公式，参数来自生成的 Motion 常量），双端手感一致。
- 窗口入场：`Window.Opacity` + 根 Grid `ScaleTransform`；Mica 窗口注意 `AllowsTransparency` 兼容性（保持现有 DWM 方案，只动内容层）。
- ReduceMotion：`SystemParameters.ClientAreaAnimation == false` 时切换到纯淡入淡出 Storyboard。

### 不引入 Lottie

`shared/animations/` 保留，但本期全部代码驱动：零新依赖、静态链接不受影响、可被参数化和打断。只在未来的引导页考虑 Lottie。

---

## 7. 性能与内存预算（验收硬指标）

| 指标 | 预算 |
|---|---|
| 剪贴板面板滚动 / 指示器移动 | ProMotion 下稳定 120fps（Instruments Animation Hitches：0 hitch） |
| 面板呼出首帧 | 热启动 ≤ 16ms 开始动画 |
| 空闲 CPU（所有窗口隐藏） | 0.0%，无活动 `CADisplayLink` / Timer |
| 动画引入的额外常驻内存 | ≤ 2MB |
| 飞行动画 | 不复制位图，结束后临时窗口与图层立即释放 |
| 包体增量（含音效） | ≤ 200KB |
| `otool -L` | 仍只引用系统库 |

---

## 8. 实施路线图

```mermaid
flowchart LR
  P0["P0 规范与生成器"] --> P1["P1 组件库与动效基建"]
  P1 --> P2["P2 剪贴板面板"]
  P2 --> P3["P3 截图 + Pin 招牌动效"]
  P3 --> P4["P4 编辑器 + 翻译/OCR"]
  P4 --> P5["P5 设置 + 托盘 + 声音触感"]
  P5 --> P6["P6 Windows 对齐与总验收"]
```

### P0 · 规范与生成器
- [x] 按第 5 节重构 `tokens.json`
- [x] 扩展 `gen-resources.py`（Swift + C# + ThemeBrushes.xaml），通过幂等与 key 一致性校验
- [x] 更新 `shared/README.md` 与 AGENTS.md 中的 token 说明
- [ ] 给每个界面截图存档作为「改版前」对照

### P1 · 组件库与动效基建
- [x] macOS `DesignSystem/`：Theme、Motion（含 ReduceMotion）、WindowAnimator、AuroraIndicatorLayer
- [ ] 组件：PinButton / PinCard / PinSegmented / PinChip / PinSearchField / PinFloatingToolbar / PinHUD / PinKeycap / PinSkeleton / PinEmptyState / PinTypeBadge
- [ ] 一个 Debug 专用组件预览窗口（仅 Debug 构建）用于调参
- [ ] 清理各 View 中硬编码的 `Color(...)` / `.opacity(...)`，改用语义 token
- [x] Windows 动效基建：`Platform/Motion.cs` 门面（时长 / 弹簧 / ReduceMotion / Transform 辅助）+ `SpringEasingFunction`（阻尼弹簧解析解）+ `CubicBezierEasingFunction`（WPF 无此内置类，Newton-Raphson 求解）+ `Platform/WindowAnimator.cs`（只动根内容层，保住 Mica 材质）
- [x] Windows 组件：PinSegmented / PinEmptyState / PinSkeleton / PinHUD / PinTypeBadge / PinKeycap（`Controls/`，纯 C# 构建，不依赖 XAML 模板）
- [x] Windows 样式拆分：`Styles/Theme.xaml`（字体 + 窗口框架）/ `Styles/Motion.xaml`（Storyboard）/ `Styles/Controls.xaml`（控件样式）；旧 `Styles/DesignSystem.xaml` 移除
- [x] 生成器扩展：产出 `Generated/Tokens.xaml`（时长 / 缓动 / 圆角 / 间距 / 字号），XAML 不再硬编码这些值

### P2 · 剪贴板面板（4.1 全部条目）
- [x] Windows：面板呼出 / 收起弹簧（锚定光标，`normal + bouncy`）
- [x] Windows：筛选切换改为 `PinSegmented`（⭐2 极光滑动指示器）
- [x] Windows：新条目到达 → 单元格下滑入场 + 极光描边脉冲
- [x] Windows：删除 → 淡出 + 左滑后再真正删除
- [x] Windows：置顶 / 取消置顶 → 星标 `bouncy` 弹跳 + HUD 提示
- [x] Windows：粘贴 → 选中行 120ms 高亮闪烁 → 面板 `fast` 收起
- [x] Windows：首次打开前 6 行 `stagger` 入场（热启动不播放）
- [x] Windows：空状态 / 无结果 → `PinEmptyState`（图标 + 极光光晕 + Keycap 提示）
- [x] macOS：新条目到达 / 删除 / 置顶 / 粘贴 / 首开 stagger + `PinEmptyState` + `PinHUD`
### P3 · 截图遮罩 + Pin 贴图（4.2、4.3，含 ⭐1 ⭐4 ⭐5）
- [x] Windows 截图遮罩：暗层 `fast` 淡入、aurora 选区描边、松手呼吸确认、悬浮操作栏 / 样式栏弹入、色板 `Pop`、空撤销/重做 `Shake`、60ms 白闪确认、Esc 淡出退出、⭐1 传递选区屏幕坐标
- [x] Windows Pin 贴图：⭐1 Pin Drop 原位落地弹跳 + 角落图钉徽章、聚焦/悬停 aurora 光边（受设置控制）、拖动抬起 + 14pt 边缘磁吸回弹、悬停工具条 `fast` 淡入与 400ms 延时淡出、OCR ⭐3 扫描光 + 前 20 框 stagger、复制 ⭐5 对勾变形、`PinHUD` 反馈、关闭 `0.92` 缩放淡出并即时释放资源
- [x] macOS：截图遮罩（暗层 `fast` 淡入、极光渐变选区描边、松手呼吸确认、⭐2 极光工具/粗细指示器、悬浮栏 `bouncy` 弹入、色板 Pop + 1.15 缩放、空撤销/重做 Shake、60ms 白闪防重复确认 + 触感、Esc 淡出）+ Pin 贴图（⭐1 Pin Drop 原位落地弹跳 + 角落图钉徽章 + 触感、实时联动聚焦/悬停极光边、14pt 屏幕边缘磁吸 + 触感、悬停工具条 400ms 延时淡出、OCR ⭐3 扫描光 + 前 20 框 stagger、复制 ⭐5 对勾变形 + `PinHUD`、`0.92` 缩放淡出关闭并即时释放资源）

- [x] 双端隐私打码重扫保留当前遮罩，直到新遮罩可用才替换。扫描期间暂停截图导出，扫描无结果时保留原遮罩。
- [x] 双端隐私打码从截图选区直接读取内存像素。同一选区切换模式时复用检测结果，右键可切换实色遮挡。
- [x] `M` 仅切换隐私遮罩预览，复制、保存和贴图均包含完整遮罩。

### P4 · 编辑器 + 翻译/OCR（4.4、4.5，含 ⭐3）
- [x] Windows 编辑器：底部居中悬浮 `PinFloatingToolbar` + `PinSegmented`（工具与粗细 ⭐2）、色板选中缩放与 `Pop`、空撤销/重做 `Shake`、OCR ⭐3 扫描光 + 前 20 框 stagger、复制 ⭐5 对勾变形 + `PinHUD`
- [x] Windows 翻译/OCR：窗口入场、图译视图切换改为 `PinSegmented`（⭐2）、文本翻译加载 3 行 `PinSkeleton` + 译文淡入上移、OCR/图译 ⭐3 扫描光 + 前 20 框 stagger、复制 ⭐5 对勾变形 + `PinHUD`、错误横幅 `Shake`
- [x] macOS：编辑器（底部居中 L2 悬浮胶囊 + ⭐2 `PinSegmented` 工具/粗细 + 色板缩放 + 空撤销/重做 Shake + ⭐3 扫描光 + ⭐5 对勾变形 + `PinHUD`，画布保持纯 AppKit 无 SwiftUI 动画）+ 翻译/OCR（窗口弹簧入场、⭐2 `PinSegmented` 图译切换、3 行 `PinSkeleton`、⭐3 扫描光 + 前 20 框 stagger、⭐5 对勾变形 + `PinHUD`、错误横幅 `Shake`）

### P5 · 设置 + 托盘 + 声音触感（4.6、4.7、4.8）
- [x] Windows 设置：侧栏 22×22 彩色图标徽章、页面切换 `gentle` 滑入、新增「动效强度（完整/简化/关闭）」`PinSegmented` 与「贴图聚焦极光边」开关（持久化至 Rust `AppSettings` 并全局实时联动）、快捷键录制呼吸脉冲 / 录入 `bouncy` / 冲突 `Shake`、插件卡片左侧色条
- [x] macOS：设置（原生 `NavigationSplitView` + 22×22 彩色图标徽章、`gentle` 页签切换、「动效强度」`PinSegmented` + 「贴图聚焦极光边」开关实时联动 Rust FFI 与全应用、快捷键录制呼吸脉冲 / 录入 `bouncy` + 触感 / 冲突 `Shake`、插件卡片左侧色条）+ 菜单栏图标点头 + 触控板触感反馈
- [ ] 双端：音效资源（`shared/sounds/`）与托盘 ⭐4 飞入落点

### P6 · Windows 对齐与总验收
- [x] Windows 各窗口按同一组件规格与 Motion 参数对齐
- [x] 双端滚动截图浮层使用共享状态配色、图标和双语提示，末帧未确认时暂停采样并提供导出选择
- [ ] 第 7 节全部指标通过
- [ ] ReduceMotion / 动效强度三档逐界面走查
- [ ] Light / Dark × 中 / 英 截图对照「改版前」存档

**每个阶段的完成定义**：功能无回归 · `cargo clippy` 与构建通过 · 新文案已进 i18n 双语 · 无硬编码颜色/时长 · Instruments 无 hitch、无泄漏。

---

## 9. 待定决策

| # | 问题 | 默认建议 |
|---|---|---|
| ~~D1~~ | ~~aurora 是否加入紫色尾巴 `#8B5CF6`~~ | ✅ 已定：加入（见决策记录） |
| D2 | Pin 聚焦时 aurora 光边默认开还是关 | 默认开，可关闭 |
| D3 | 音效默认开关 | 默认关，触感默认开 |
| D4 | 菜单栏图标“点头”动画默认开关 | 默认开 |
| D5 | 剪贴板面板是否新增类型筛选行 | 新增 |
| D6 | 编辑器工具栏移到底部悬浮 | 是 |

---

## 10. 决策记录

| 日期 | 决策 | 备注 |
|---|---|---|
| 2026-12-17 | 风格方向选「更有个性」 → Vivid Glass 灵动玻璃 | 用户确认 |
| 2026-12-17 | 先出完整方案，再分阶段实施 | 用户要求 |
| 2026-12-17 | D1：aurora 渐变加入紫色尾巴（蓝 `#2973FC` → 靛 `#4F66F2` → 紫 `#8B5CF6`） | 用户确认 |
| 2026-12-17 | 方案文档迁入仓库 `docs/design-overhaul.md`，AGENTS.md 引用 | 用户确认 |
| 2026-12-17 | 实施节奏：P0 地基 + 剪贴板面板垂直切片 | 用户确认 |
| 2026-12-17 | 语义键统一为 `group.member`：`divider` → `border.divider`，`keycap`/`toggle.off`/`scrollThumb` → `control.*`；新增 `control.track` / `control.active` 承接 Windows 旧 Pill 画刷 | 生成器可无特例分组 |
| 2026-12-17 | Windows 迁移期：`windows_legacy_map` 由生成器同时产出旧 key 与新语义 key，`ThemeService` 无需改动即可注入 | 迁移完成后删除 map |
| 2026-12-17 | 剪贴板选中态改为**单个** `AuroraIndicatorLayer` 覆盖层，移除 cell 内的选中背景/描边 | 符合「无逐行效果」与 120fps 纪律 |
| 2026-12-17 | Aurora 指示器的 glow `shadowPath` 直接取目标尺寸，不随弹簧插值 | 避免路径动画开销；滚动时本就逐帧跟随 |
| 2026-12-17 | 本期筛选行**不含「文件」类型**：核心无文件分类来源；`link` / `code` 筛选需核心侧按 `visual_kind` 过滤（该字段非索引列，需 over-fetch 或加列） | 留待 P2 后续 |
| 2026-12-17 | 预览遮罩沿用固定黑色 28% 透明度，不进 token | 双模式通用，无对应语义色 |
| 2026-12-17 | 图标仅新增 `link`；`file` / `sparkles` / `scan` 随对应功能落地再补 | 避免未验证的 Segoe 字形 |
| 2026-12-17 | 本轮先做 Windows（P1 组件库 + P2 剪贴板收尾），macOS 端暂不动 | 用户当前手上只有 Windows；Windows 侧原本零动效基建 |
| 2026-12-17 | Windows 动效参数全部由生成器产出 `Generated/Tokens.xaml`（时长 / 贝塞尔控制点 / 阻尼弹簧参数 / 圆角 / 间距 / 字号），`Styles/Motion.xaml` 只放 Storyboard | 满足「不在 XAML 硬编码」约束，参数仍以 tokens.json 为唯一来源 |
| 2026-12-17 | WPF 没有 `CubicBezierEasingFunction`（那是 UWP API），自建 Newton-Raphson 求值类；`spring.bouncy` 用阻尼弹簧解析解并放大自然过冲 | 与 macOS `CASpringAnimation` 手感对齐，两端共用同一组 token |
| 2026-12-17 | Windows 窗口动画只作用于根内容层（Opacity + ScaleTransform），不动 Window 本身 | 避免破坏 Win11 Mica / Acrylic 材质与非分层窗口 |
| 2026-12-17 | 剪贴板「新条目到达」用「重排 + 单元格入场动画」而非增量插入 ItemsSource | 虚拟化回收 ListBox 上做增量插入会与容器回收冲突 |
| 2026-12-17 | `PinSegmented` 指示器用 `Canvas` + `TranslateTransform` + `snappy` 贝塞尔；位置变化 < 0.5px 时跳过写入 | 避免 `LayoutUpdated` 反复写 Canvas 触发布局循环 |
| 2026-12-17 | WPF `FillBehavior.Stop` 要求 base 值必须等于动画结束后的静止值，否则播完属性回落 | 剪贴板首开动效结束后整列 item 隐身（Opacity 回落为 0）的根因 |
| 2026-12-17 | 单选语义一律用 `RadioButton` + 共享 `GroupName`，不用 `ToggleButton` | `ToggleButton` 允许再次点击取消选中，全取消时无选中项，指示器随之消失 |
| 2026-12-17 | `PinSegmented` 指示器位移动画：base 固定为 `0`（动画 From=偏移 → To=0），偏移量只作为 From 值 | base 若设为起点值，指示器播完会弹回旧位置 |
| 2026-12-17 | 预览/验收用离屏宿主必须直接链接真实工程资源文件，不得拷贝副本 | 副本会陈旧，导致误报「资源缺失」并掩盖真实缺陷 |
| 2026-12-17 | WPF 新主题 API（`Application.ThemeMode`）加载的 Fluent 主题会给所有 `RadioButton` 设 `MinWidth=120`；代码构建的自定义控件必须显式覆盖 `MinWidth` / `HorizontalAlignment`，否则主题默认值会撑爆整行布局 | 剪贴板 4 个 tab 各占 120pt（合计 480 > 面板 468），第 4 个 tab 与计数徽章被挤出窗口 |
| 2026-12-17 | 自定义 ControlTemplate 里的 `ContentPresenter` 必须显式写 `HorizontalAlignment/VerticalAlignment=Center` | 拆分 `DesignSystem.xaml` 时漏写，标题栏最小化/关闭图标贴到按钮左上角、被窗口上沿裁掉 |
| 2026-12-17 | 布局验收必须在**真实运行的进程**里做（离屏宿主不加载应用主题，会漏掉主题带来的度量差异） | 离屏宿主量到 197pt、实机 480pt，差了整整一轮排查 |
| 2026-12-17 | 卡片描边即选中线：到达/粘贴动效**复用卡片自身边框**做一次渐隐闪光，不再叠加第二圈极光环 | 原先 `Margin=-1` 的覆盖层会压在卡片边框上，叠成「内外两条线」 |
| 2026-12-17 | 「新条目到达」判定必须与筛选解耦：跨筛选累计 `_seenIds`，且切换筛选/搜索时抑制到达动效 | 切 tab 后新筛选结果里的条目被误判成新剪贴板条目 → 第一条闪一下极光描边 |
| 2026-12-17 | Rust `AppSettings` 新增 `motion_level`（`full`/`simplified`/`off`，默认 `full`）与 `pin_focus_glow`（默认 `true`），向后兼容旧 JSON；Windows 设置页实时持久化并广播到全应用 | D2 确认默认开；后续 macOS 直接复用同一套 FFI RPC 与字段 |
| 2026-12-17 | Windows 侧共用 `Controls/PinScanBeam.cs`（⭐3 扫描光）与 `Platform/CheckMorph.cs`（⭐5 对勾变形），覆盖 Pin / Editor / Translate 三处重复需求 | 避免多窗口复制粘贴动效代码，统一遵循 `AllowsLoops` 与卸载停播规则 |
| 2026-12-18 | macOS 完成 Vivid Glass P1–P5 全量对齐（严格保持 macOS 13.0+ 兼容与纯 AppKit 剪贴板面板零 SwiftUI 常驻）：新增 `DesignSystem/Components/`（`PinScanBeam` / `PinCheckMorph` / `PinHUD` / `PinSegmented` / `PinSkeleton` / `PinEmptyState` / `PinShakeEffect`），`NSVisualEffectView` 工具栏内的 `AuroraIndicatorLayer` 放进独立非翻转宿主视图避免干扰系统毛玻璃私有子层，Pin 窗口仅在真实位移 ≥ 1pt 后触发 14pt 边缘磁吸与触感 | `PinScanBeam` 与 `PinSkeleton` 均由 GPU `CAGradientLayer` 驱动且在 `viewDidMoveToWindow(nil)` 时清空动画，确保空闲 0% CPU；`otool -L` 保持仅链接系统库 |
| 2026-12-18 | macOS `AuroraIndicatorLayer.glow.shadowPath` 必须使用本地坐标 `CGRect(origin: .zero, size: ...)`，且 `.row` 覆盖层改用 2pt 描边路径（`copy(strokingWithWidth:)`）并把左侧极光条上下内缩 `max(12, h * 0.22)`；`QuickPreviewOverlayView` 预览图改用 `NonExpandingImageView`（`noIntrinsicMetric`） | 修复父坐标导致阴影双重偏移漂浮、实心阴影糊住卡片文字、左侧条顶到 11pt 圆角，以及高分图 `intrinsicContentSize`（优先级 750）撑大剪贴板窗口的问题 |
| 2026-12-18 | 统一版本号管理：仓库根目录 `VERSION` 为唯一版本号来源；`shared/gen-resources.py` 同步/校验根 `Cargo.toml` `[workspace.package] version`（两个 Rust crate 改为 `version.workspace = true`），并产出 Swift `AppInfo` / C# `AppInfo`；`build-macos.sh`、`build-windows.ps1`、`PinClip.Windows.csproj`、`installer.iss` 与 `.github/workflows/build.yml` 全部改为读取 `VERSION`；双端设置页新增「关于软件」页签（App 图标 + 仅该页可见时运行的极光流动背景 + 版本号复制 + 系统信息） | 升级版本只需修改 `VERSION` 并执行一次 `gen-resources.py`，CI `--check` 自动拦截任何漂移 |
| 2026-12-19 | 翻译历史：core 在 `clipboard.db` 新增 `translate_history` 表（仅文本翻译，同原文+目标语言刷新置顶，上限 200 条）；FFI 暴露 `translate_history_list/delete/clear` 并在写入/删除/清空后广播 `translate:history-changed`；双端设置页新增「翻译历史」分区，列表实时刷新，行内支持复制译文/原文、在翻译窗口打开、删除及清空 | 用户选定：仅文本、放设置页、双端同步 |
| 2026-12-20 | Windows `PinHUD` 圆角改为按实际渲染高度的一半动态计算（WPF 对超大 `CornerRadius` 会缩放成左右尖角的梭形）；文本翻译点「复制译文」后 0.7s 自动关闭翻译弹窗（双端），重新翻译/重开弹窗会取消关闭 | 用户反馈 toast 变形与复制后自动关窗 |
| 2026-12-20 | 剪贴板第一档便利性升级（核心）：`clipboard_items` 迁移新增 `source_app` / `source_app_name`（Windows 取剪贴板所有者进程、macOS 取前台 App；PinClip 自身不记录）；搜索支持空格分词 AND + `type:image|text|link|code|color|pinned` + `app:<名称/标识>`；新增 FFI `clipboard_copy_text`（编辑后粘贴不写回历史，用 `last_hash` 防止监听器回录） | 拼音首字母搜索本轮未做（需额外词典依赖与包体预算评估）；`visual_kind` / `app` 过滤在 core 侧后过滤并截断 limit |
| 2026-12-20 | 剪贴板面板双端同步：行内来源 App（Windows 图标 + 名称，macOS 名称）、命中词高亮（`PinAccentBrush` / `accent.fg`）、`⌘E` / `Ctrl+E` 编辑后粘贴浮层（遮罩沿用固定黑 28%）、拖出（图片为文件、文本为纯文本）；macOS 剪贴板图片条目翻译动作直接打开图片翻译 | 编辑浮层不展示在图片条目上；高亮只作用于正文预览，过滤 token 不参与高亮 |
| 2026-12-20 | WebDAV 手动备份与恢复（双端设置页新增「备份」分区）：备份包 `pinclip-backup.pcb`（zip：设置/快捷键/插件/剪贴板库快照/可选图片），口令可选 PBKDF2-HMAC-SHA256 + AES-256-GCM 加密且不落盘；恢复先校验、留存 `restore_safety/`，再以 SQLite `ATTACH` 导入（重写图片路径、重置自增序列）并重载各管理器、广播事件刷新界面 | 仅手动触发、单文件覆盖远端；图片默认不备份；口令不保存 |
| 2026-12-20 | iCloud 云盘备份（macOS 设置页「备份」新增 WebDAV / iCloud 云盘切换）：`backup_config.json` 新增 `provider`（`webdav` 默认 / `icloud`，未知值回落 `webdav`）；core 复用同一 `.pcb` 打包/加密/恢复流程，仅传输层改为原子写入 `~/Library/Mobile Documents/com~apple~CloudDocs/<remote_dir>/pinclip-backup.pcb`，新增 FFI `backup_icloud_status`，`backup_run` / `backup_restore` 按 provider 路由；不引入 entitlement / 沙盒 / CloudKit | 非沙盒 Developer ID 构建可直接读写 iCloud Drive 目录；`remote_dir` 复用为子目录名；仅手动、单文件覆盖；Windows 仍为 WebDAV（配置向后兼容） |
| 2026-12-20 | 自动备份 + 历史版本 + 口令入系统安全存储：`backup_config.json` 新增 `auto_enabled` / `auto_interval_minutes`（默认 1440，UI 每天/3 天/每周）/ `version_count`（默认 5，0=仅最新）/ `save_passphrase`；每次成功备份写 UTC 时间戳版本 `pinclip-backup-YYYYMMDD-HHMMSS.pcb` 再覆盖 `pinclip-backup.pcb`，超出保留数自动清理（WebDAV `PROPFIND`/`DELETE`、iCloud `read_dir`/`remove_file`）；`backup_state.json` 记录最近成功时间、数据指纹（DB 行 + 小 JSON + 可选图片清单）与失败信息；`backup_auto_tick` 仅在到期、指纹变化且不在 30 分钟失败冷却内时执行，双端启动 60s 后、每 30 分钟后台调用；口令可保存到 macOS Keychain（`security-framework`）/ Windows DPAPI（`CryptProtectData` 密文文件 `backup_passphrase.bin`）；新增 FFI `backup_auto_tick` / `backup_list_versions` / `backup_get_state`，`backup_restore` 支持指定版本 | 自动备份不引入后台常驻进程；核心 `auto_decision` 纯函数决定是否执行（开关 → 间隔 → 失败冷却 → 指纹 → 并发忙）；版本名白名单防路径穿越；自动/手动共用同一加密流程；`version_count=0` 只留最新 |
| 2026-12-20 | 翻译历史搜索与双语对照预览：`translate_history_list` 新增可选 `query`（空格分词 AND，`source_text LIKE OR translated_text LIKE`，`%`/`_` 转义）；双端设置页历史分区新增防抖搜索框、无结果空态与行内预览按钮；预览并排展示原文/译文全文（语言标签、引擎、时间，可选中滚动、复制原文/译文），Windows 用页内遮罩（Esc/点遮罩关闭），macOS 用 sheet（Esc/关闭按钮）；删除/清空/事件刷新后条目不存在时自动关闭预览 | 搜索放核心层统一口径并覆盖单测；「清空全部」按全量是否存在判断可用性，避免搜索无结果时误禁用；搜索框沿用 150ms 防抖 |
| 2026-12-20 | 剪贴板拼音搜索：`clipboard_items` 新增 `pinyin_index`（`<首字母> <全拼>`，仅 CJK 字符，取前 2000 字）；写入时计算，旧库迁移与旧备份恢复后自动回填；`content LIKE` 扩为 `(content LIKE OR pinyin_index LIKE)`，AND 分词 / `type:` / `app:` 不变；引入 `pinyin` crate（`default-features = false, features = ["plain"]`） | 多音字暂取主读音；命中仍按 `updated_at` 排序且不做拼音高亮；搜索框 placeholder 双端同步提示支持拼音首字母 |
| 2026-12-21 | 操作小图标与菜单栏图标重构（不引入 Lottie/Rive，保持零外部依赖与 120fps）：新增 `shared/icons/vectors.json`（24×24 统一圆角 1.85px 描边、`base`+`accent` 双部件矢量路径），由 `gen-resources.py` 同源生成 Swift / C# `PinVectorIcons`；macOS 落地纯 CALayer `PinAppKitIconButton`（剪贴板 `NSTableView` 零 SwiftUI 常驻）与 SwiftUI `PinActionIconButton` / `PinCheckMorphVectorIcon`，Windows 落地 `Controls/PinVectorIcon.cs` + `CheckMorph` 矢量重载，统一悬停底托、按压回弹与按语义定制的多部件点击微动效（眨眼、铅笔书写、垃圾桶掀盖、图钉斜钉、外链弹出、保存落入、撤销/重做倾转、刷新旋转、复制对勾变形，并区分翻译历史「复制原文/译文」图标）；macOS 菜单栏图标由 `"paperclip"` 替换为 18×18 矢量模板 `brand_menubar`（PinClip 剪贴板+图钉剪影） | 严格遵循 `otool -L` 仅系统库、Windows Lite 体积预算及 `PinMotion` 三档动效设置 |
| 2026-12-21 | 开发者提效第一批（零新依赖，纯 Rust 核心 + 双端原生对齐）：① 新增 `pinclip-core::dev_tools`（FFI `dev_inspect_text` / `dev_identifier_cases`），离线自动解析 JWT（含 `exp` 有效/过期状态）、Unix 时间戳 ↔ 日期、JSON 格式化/压缩/反转义、URL 解码/Query 转 JSON、Base64 编解码、标识符命名转换、单行清洗与敏感信息脱敏（`***`）；② 双端剪贴板快速预览浮层接入智能解析条与横向一键转换药丸，支持预览区直接复制或粘贴转换结果（不污染历史）；③ 双端文本翻译结果卡底部按需呈现「变量命名」条（`camelCase`/`snake_case`/`PascalCase`/`kebab-case`/`UPPER_SNAKE`），点击一键复制并沿用 0.7s 自动关窗；④ 双端截图遮罩工具栏新增「提取文字 (`O`)」纯 OCR 直拷动作，macOS 用独立轻量 `PinHUDAppKitView` 浮层反馈、Windows 用托盘气泡反馈 | 剪贴板面板继续保持 macOS 100% 纯 AppKit 零 SwiftUI 常驻；全部新文案统一进 `shared/i18n/` |
| 2026-12-21 | 开发者提效第二批（第一梯队，双端原生对齐）：① **贴图鼠标穿透（Click-through）+ 文本贴图（Text Pin）**：图片贴图与新增的轻量文本贴图（macOS 纯 AppKit `TextPinPanelController` / Windows `TextPinWindow`）均支持 `X` 键与工具栏按钮切换鼠标穿透（macOS `ignoresMouseEvents` + 虚线极光边，Windows `WS_EX_TRANSPARENT`），菜单栏/托盘菜单动态出现「解除贴图鼠标穿透 (N)」作为零权限保底解锁入口；剪贴板文本预览区与 `⌘⇧P` 支持将原文或转换后的 JSON/JWT 一键贴成可复制悬浮便签；② **截图二维码识别 (`Q`) + 放大镜 `Shift` 切色值**：macOS 复用 `native/vision_ocr.m` 零新增依赖调用 `VNDetectBarcodesRequest`，非 macOS 引入轻量纯 Rust `rqrr` 暴露 FFI `detect_qr_in_image_file`；放大镜支持 `Shift` 循环切换 `#HEX` / `rgb(...)` / `hsl(...)`；③ **截图标注序号气泡 (`6`) + 聚焦遮罩 (`7`) + 美化边距 (`B`)**：序号气泡自动递增且随撤销回退；聚焦遮罩以统一 EvenOdd 压暗非选区并保持高亮区清晰；美化边距开关将导出图包进 Vivid Glass 柔和极光渐变圆角阴影卡片，默认关闭不影响像素原图 | `EditorViewModel.drawAnnotation` 去重统一复用 `AnnotationRenderer`；全部新文案与 `click_through` 矢量图标由 `shared/` 生成 |
| 2026-12-21 | 修复贴图鼠标穿透开启后右上角工具栏无法点击/关闭的交互缺陷：macOS 改用独立可点击子窗口 `PinClickThroughControlPanel`（`addChildWindow` 贴合右上角，保留「解锁穿透 + 关闭」胶囊，正文面板保持 `ignoresMouseEvents = true`）；Windows 改用 `WM_NCHITTEST`（正文返回 `HTTRANSPARENT` 透传、右上角胶囊/操作区返回正常命中）；解除穿透时自动恢复因穿透而降低的透明度，同时保留菜单栏/托盘一键解除入口 | 0% 空闲 CPU、零额外系统权限、无强引用循环（macOS 使用 `WeakControllerBox`） |
| 2026-12-25 | 实况文本（WeChat 风格）与贴图就地翻译统一：macOS 贴图窗默认后台运行系统 `VisionKit` (`ImageAnalyzer` 单例暖机 + `ImageAnalysisOverlayView`，无蓝框、原图字形级精准跨行拖选、原生半透明高亮，非文本区保留 120fps 拖窗与 14pt 磁吸、按住 Option 任意处可拖窗）；不支持 VisionKit 的机型与其余视图改用自绘无框半透明选区（32% alpha）`CustomLiveTextOverlayNSView`；截图「OCR / 翻译」与剪贴板图片翻译统一进入贴图预览窗（顶部 L2 毛玻璃胶囊切换原图/译文、引擎与语言）；优化 `vision_ocr.m`（>2400px 限宽解码提速 + macOS 13+ Revision 3 自动语种检测）；Windows 同步去除三处 OCR 蓝框并强制 `SeamlessTextBoxStyle` + `SelectionOpacity = 0.30` 且贴图自动开启静默选字 | 零三方依赖、`otool -L` 仅链接 Apple 系统库（含 `VisionKit`）、窗口关闭即释放 `ImageAnalysis` 缓冲 |
| 2026-12-25 | 贴图 OCR 与翻译交互修正：macOS 在 VisionKit 失败后切换到自绘选区，译文视图使用系统复制命令，译文按引擎和目标语言匹配。Windows 截图提示明确标注「提取并复制文字」，贴图的静默识别与手动 OCR 共用一次识别。 | 显示译文时仍可通过贴图工具栏复制图片。 |
| 2026-12-25 | macOS 直接打开译文时只启动翻译流程的 OCR。切回原图或按 `O` 时才启动原图选字分析，翻译完成后保留用户所选的视图。 | 普通贴图打开时在后台识别原图。 |
| 2026-12-25 | 双端贴图在 OCR 按钮右键菜单提供「精细重扫」，也可按 `Shift+O`。重扫按原图分块识别并合并重叠文字，小图在像素预算内放大后识别。 | 只有手动入口启用精细重扫，空结果或失败时保留已有选字结果。 |
| 2026-12-26 | Windows 截图 OCR 与 macOS 对齐：工具栏 OCR 按钮（`O`）不再把整段文字直拷进剪贴板，而是把选区 PNG 原位落成贴图窗并以 OCR 选字模式打开（扫描光 + 就绪/空/失败 HUD 反馈），移除 `RunQuickOcrCopy` 与不再使用的 `capture_action_ocr_copy` / `capture_ocr_*` 文案键。 | 贴图窗内仍可悬停工具栏 OCR / `Shift+O` 精细重扫；普通贴图保持静默识别。 |
| 2026-12-26 | Windows 实况文本按段落合并支持跨行拖选：新增 `LiveTextParagraphs`（按行距 `[-0.35, 0.65]×行高`、水平重叠 ≥ 50%、行高差 ≤ 1.6× 将连续 OCR 行合并为段落块）与 `PinLiveTextBox`（透明多行 `TextBox`，`FontSize = 块高/行数 × 0.72`），贴图窗、编辑器 OCR 模式与翻译窗「原图」视图统一改用一个段落一个可拖选文本框；译文覆盖视图与双语列表保持逐行不变。 | 段落启发式在客户端显示层合并，不改 Rust 核心行级 OCR 输出；不同段落之间仍为独立文本块，无法跨段拖选。 |
| 2026-12-26 | 双端截图标注可编辑（选中/移动/缩放）：画完标注自动选中并显示独立手柄图层（不参与导出），拖形状内部移动、拖 8 个手柄缩放，均限制在截图选区内；无工具时点击已有标注即可选中，`Esc` 依次取消选中→取消工具→退出，`Delete/Backspace` 删除选中标注并从撤销/重做栈移除，方向键微调 1px（`Shift` 10px）；矩形/聚光改几何、箭头改端点、画笔/马赛克缩放点集、文字/序号按比例改字号与直径。 | 只改截图遮罩（编辑器窗口无入口未动）；移动/缩放不单独记撤销步，撤销仍按整条标注；macOS 侧仅静态核对，需回 Mac 构建验证。 |
| 2026-12-26 | 隐私自动打码 MVP（双端截图遮罩）：新增 `pinclip-core::privacy` + FFI `detect_privacy_regions`，本地 OCR 行框 + 正则/校验识别手机号、座机（区号规则）、18 位身份证（GB 11643 校验码+出生日期+省级代码）、银行卡（16–19 位 + Luhn + 常见 BIN）、邮箱、护照（`E/G`+8 位），并带「手机/电话/身份证/银行卡/账号」等标签上下文兜底（容错校验失败的 OCR 误识别），按 CJK/ASCII 字宽估算行内子框并合并重叠区域；双端工具栏新增隐私打码按钮（`M`，shared 图标 `redact` 与文案），检测原始选区后为每处生成不可逆像素化马赛克块（Windows 像素块组复用 `mosaic` 变换，macOS 新增 `AnnotationItem.redaction` 绘制降采样马赛克图），支持点选移动/缩放/删除/撤销与重复点击位置去重，HUD 提示扫描中/已遮挡 N 处/未发现/失败。 | 参考 CN PII Anonymization / Presidio 的规则与校验思路（全部本地 Rust 实现，无模型无联网）；不做头像/昵称/地址，不跨行匹配；子框按字宽估算可能多遮；撤销仍按单块。 |
| 2026-12-26 | 通用可选能力包底座（`pinclip-core::packs`）+ 隐私 NER 能力包（`privacy-ner`，AstrLink Guard int8，Apache-2.0，ONNX Runtime 1.23.0 + `ort` `load-dynamic`）：将原单包实现重构为可扩展的 `PackSpec` 注册表、通用清单（`kind` + `config` + `files`）、流式 zip 校验安装（64KB 分块 + `.take()` 防 OOM + 替换前完整目录校验）与通用 FFI（`packs_list` / `pack_install` / `pack_remove`），内置目录统一为 `packs/<id>`（Windows）与 `Contents/Resources/Packs/<id>`（macOS），双端设置页改为数据驱动的「扩展能力包」列表；同步修复 macOS `codesign` 改写 `libonnxruntime.dylib` 大小导致清单校验失败（签完 dylib 后 `--refresh-manifest` 再签 `.app` 并 `--verify-manifest`）、NER 会话空闲 90s 自动释放、去重短文本二次分词、长文本重叠切块+二分防超长、BIO 均值置信度、Windows 异步扫描选区变更竞态与双端扫描中 Toast 提前消失。 | macOS 侧本机无 Swift 工具链仅静态核对，需回 Mac 构建手测；`ORT_ENV` 进程内仅初始化一次，未来升级 ORT 大版本需重启生效；NER 仅消费 `private_person` / `private_address` / `common_secret` 三类实体，阈值取 `config.threshold`（默认 0.8） |
| 2026-12-26 | 本地高精度 OCR 能力包（`ocr-ppocr`，PP-OCRv5 Mobile ONNX，Apache-2.0）：抽出共享 `ort_runtime.rs`（`privacy-ner` 与 `ocr-ppocr` 共用全局 `ORT_ENV` 与 Windows DLL 内容寻址防锁缓存），新增 `ocr_pack.rs` 注册到 `packs.rs` 及纯 Rust `ocr_onnx.rs`（16px 边缘复制补边 + DBNet 连通域与解析式 unclip 扩框 + 按宽高比排序动态批处理 SVTR/CRNN 识别 + CTC 贪心解码 + 90s 空闲卸载）；接入 `ocr.rs`、`privacy.rs`、`translate/mod.rs` 及 FFI `ocr_image_file` / `translate_image_file` 优先调用并无感回退系统 OCR，新增 `scripts/prepare_ocr_pack.py`（ModelScope 主源 + HuggingFace 备源 + SHA256 校验）并同步集成到双端发布构建与设置页能力包列表。 | 暂不加载 `cls` 180° 方向分类模型（面向桌面正向截图）；macOS 侧仅静态核对需回 Mac 构建验证；Windows x64 完成真实 PP-OCRv5 模型端到端识别实测 |
| 2026-12-27 | 剪贴板开发工具双端同步。对比和二维码入口位于预览标题栏，Windows 英文按钮组可换行。对比层接管焦点，重新计算期间禁用复制和贴图。差异配色统一取自共享主题的 `diff` 组。 | 长文本按相同行折叠，预览最多 1200 行、512 KiB 正文。复制或贴图用原始快照重新生成完整对比。两侧共用 2 MiB 输入限制，每侧最多 10 万行，比较过于复杂时明确提示。二维码保留原文首尾空白。 |
| 2026-12-28 | 滚动截图控制栏与预览统一采用共享 `capture` 深色背景和状态色，保证控件在不同桌面背景上可辨识。末帧未确认时冻结采样，继续调整后以手动模式恢复，保留已拼接内容。 | 采集通道中断后仅允许返回或导出已有部分。Windows 离屏测试已通过，双端实机焦点、多屏和缩放仍需验收。 |
| 2026-12-28 | macOS 录屏与滚动截图悬浮控制栏统一抽取共享 AppKit 组件 `CaptureHudComponents.swift`（40pt 栏高、28pt 等高控件、对称 8pt 外边距与 8pt 分隔线双侧留白、`VerticallyCenteredTextFieldCell` 消除文本偏上、自绘 `CaptureHudButton` 精确居中图标+文案与悬停态并按文本实测动态排版）；同步修复录屏 `recRow` 初始宽度导致停止/取消按钮超出 `hitTest` 边界、两块 `NSPanel` 缺少 `hidesOnDeactivate = false` 失活消失，以及滚动截图侧边预览窗与绿框上沿对齐及 8pt 内边距一致化 | 颜色/圆角/间距/字号全量取自 `DesignTokens`，`RecordRegionController` 移除全部硬编码 `srgbRed` 颜色与 Unicode 符号 `●`/`■` |
| 2026-12-28 | 隐私打码新增人脸与聊天/列表头像自动识别及可选开关（双端同步）：`pinclip-core::privacy_avatar` 融合 macOS Apple Vision `VNDetectFaceRectanglesRequest`（零新增依赖）与跨平台纯 Rust 视觉+OCR 上下文头像检测（支持微信/飞书/钉钉/Slack 等写真、动漫与彩色首字母头像，过滤横排图标栏与灰色按钮）；`AppSettings` 新增 `privacy_redact_avatars`（默认开启）、FFI `detect_privacy_regions` 支持 `include_text` / `include_avatars` 参数并新增 `set_privacy_redact_avatars`；双端设置页新增开关，截图工具栏隐私打码按钮（`M`）支持右键菜单快速切换「隐私文字 + 头像 / 仅隐私文字 / 仅头像 / 默认包含头像」 | 仍保持单块马赛克可点选移动/缩放/删除与 `M` 键 0ms 隐藏对比切换；`otool -L` 仅依赖系统库 |
| 2026-12-28 | 隐私打码性能优化 + 聊天名字打码 + 外置 YuNet 人脸模型：① `privacy_ner` 改为将短 OCR 行按 `\n` 打包批量推理（≤280 字/批，60~100 行缩减至 1~3 次前向推理并补足跨行上下文）且冷启动改用 `GraphOptimizationLevel::Level1`；② `Cargo.toml` 启用 `[profile.dev.package."*"] opt-level = 2`，`privacy_avatar` 改用 640px 步进降采样并与 NER、人脸检测经 `std::thread::scope` 并行执行；③ `privacy_avatar` 基于左侧头像锚点识别聊天发送者/联系人昵称（剥离同行时间戳、避开单聊气泡正文，归类为 `Person` 随文本开关生效）；④ `privacy-ner` 能力包可选内置 OpenCV YuNet（`model/face_yunet.onnx`，~230KB，复用 `ort_runtime`），`privacy_face_onnx.rs` 实现跨平台毫秒级人脸检测并向后兼容旧版 `privacy-ner` 包 | Debug 模式下输出 `[privacy] ocr=... ner=... visual=... face=... total=...` 分段耗时便于实测；Windows 与 macOS 均受益于 YuNet 外置模型；ONNX 引擎（OCR / NER / YuNet）空闲卸载 TTL 统一调整为 300s（5 分钟）以减少连续截图时的重复冷加载 |
| 2026-12-28 | 双端隐私打码重扫期间保留原遮罩并暂停截图导出，生成新遮罩后一次替换。扫描失败或未生成新遮罩时保留原结果。 | 扫描用 PNG 在后台编码，人脸检测与 OCR 同时启动。旧版用户能力包仍可提供 NER，YuNet 优先从含该模型的有效用户包加载，其次使用内置包。 |
| 2026-12-28 | 双端隐私打码使用选区内存像素。人脸和头像候选与 OCR 并行开始，文字规则、NER 和聊天上下文使用同一份 OCR 结果。选区变化或关闭时释放缓存，旧结果丢弃。 | 大图根据文字位置复查有限数量的高分辨率局部区域。识别部分失败时保留现有遮罩并提示。右键「使用实色遮挡」立即更新当前截图中的自动遮罩，导出时合成实色像素。Debug 日志记录点击到遮罩提交的耗时。 |
| 2026-12-28 | 双端 `M` 对比只切换预览，保留遮罩和标注历史。导出仍合成全部遮罩，滚动截图继续受已有遮罩限制。 | Debug 的 `[privacy-ui]` 记录像素准备、扫描、遮罩应用和总耗时，`[privacy-stage]` 记录检测阶段及 NER、YuNet 的冷加载耗时。PP-OCR 冷加载使用 `[ocr-ppocr]`。并行阶段的耗时有重叠。 |
| 2026-12-28 | 双端截图取字、编辑器、贴图选字、精细重扫、图译与隐私扫描通过共享核心选择 OCR。macOS 贴图选字复用 AppKit 选区。打码按字词框定位，聊天 `@` 提及独立识别。 已识别的发送者昵称可补全含空格的提及，大图局部复查同时换算文字行和字词框坐标。 | 优先使用 PP-OCRv5 Mobile。没有有效能力包时使用 Apple Vision 或 WinRT。已选能力包运行失败时返回错误。 |
| 2026-12-28 | 双端截图复制遵循当前显示状态。按 `M` 隐藏自动遮罩后，复制只合成可见标注，再按 `M` 恢复。 | 保存和贴图合成已有遮罩，保留手绘马赛克与撤销历史。 |
| 2026-12-28 | 双端长截图完成时观察迟到的滚动帧，每次新增行都会重置稳定期。 | 最后一次自动滚动未确认或画面一直变化时，继续使用「继续调整 / 仅导出已拼接部分」交互。 |
| 2026-12-28 | 截图/标注/贴图升级第 1 批（双端对齐）：① 新增 **椭圆 (`8`，按住 Shift 正圆)**、**直线 (`9`，按住 Shift 45° 对齐)**、**半透明荧光笔 (`0`，38% 透明且置于不透明标注下层)**，全链路支持选中、移动、8 手柄缩放、微调、删除、撤销重做及导出；② 双击已有文字标注原位二次编辑（回车更新，清空则删除，Esc 恢复原状）；③ **贴图二次标注（Pin → Editor）**：双端贴图工具栏新增编辑图标并支持 `E` 键打开独立标注编辑器（独立临时副本，互不影响关闭清理），macOS 补齐 `EditorWindowController`（关闭即释放 `EditorViewModel` 与临时图） | 新工具图标（`tool_ellipse`/`tool_line`/`tool_highlighter`）与文案全部统一由 `shared/` 生成；编辑图标复用矢量 `PinVectorIcons.edit` |
| 2026-12-28 | 截图/标注/贴图升级第 2 批（双端对齐）：① **复用上次选区**：记录同显示器上次有效选区，截图悬停态按 `Space` 一键恢复，菜单栏/托盘同步提供「复用上次选区」直达入口；② **延时截图（3s / 5s）**：支持菜单栏/托盘入口与截图悬停态按 `3`/`5` 快捷触发，顶居中无焦点倒计时浮层（`DelayCaptureCountdownController` / `DelayCaptureCountdownWindow`）支持点击、Esc 或再次按截图热键取消，归零先撤层再延迟 75ms 截屏防穿帮；③ **像素标尺测量（`D`）**：截图悬停态按 `D` 切换无遮罩清晰测距模式，拖拽显示极光标尺线+端线+虚线正交分量（按住 `Shift` 对齐 0°/45°/90°）与物理像素/角度读数，按 `C` 复制尺寸，按 `D`/右键/`Esc` 退出 | 全部文案进 `shared/i18n/`；倒计时浮层配色与字号沿用 `CaptureHudMetrics` / `DesignTokens` |
| 2026-12-28 | 截图/标注/贴图升级第 3 批（核心 + 双端对齐）：① **全局热键一键贴剪贴板（默认 `Alt+P` / `⌥P`）**：`ShortcutConfig` 新增 `pin_clipboard`（向后兼容旧 `shortcuts.json`，冲突时自动顺延至 `Alt+Shift+P`），支持设置页录制、菜单栏/托盘入口与全局热键直接把剪贴板图片/图片文件/文本贴到桌面；② **贴图一键全显隐**：存在任意图片/文本贴图时，菜单栏/托盘动态展示「隐藏/显示所有贴图 (N)」，隐藏保留状态与内存不销毁，关闭全部贴图自动复位；③ **贴图 90° 顺时针旋转（`R`）与水平翻转（`H`）**：贴图右键菜单与快捷键支持对底层图像做物理像素变换并刷新临时 PNG（首次变换不覆盖剪贴板历史原图）、同步交换宽高尺寸并失效重算 OCR/译文，确保复制/保存/二次编辑结果一致 | 新增 `shortcuts::tests::migrates_legacy_shortcuts_json_without_pin_clipboard` 单测覆盖迁移兼容；`otool -L` 仍仅链接 Apple 系统库 |
| 2026-12-28 | 截图/标注/贴图升级第 4 批（核心 + 双端对齐）：① **表格 OCR 还原导出（TSV / Markdown）**：新增纯 Rust `pinclip-core::table_ocr`（零新依赖，按纵轴行聚类 + 1D 水平区间投影还原行列并过滤超宽标题行、处理稀疏空单元格及 Markdown 竖线转义），暴露 FFI `ocr_blocks_to_table`（命中贴图已缓存 OCR 时 0ms 瞬时转换）与 `ocr_table_from_image_file`，双端**截图工具栏 OCR 按钮右键**可直接框选转表格（无需先贴图），**贴图窗右键菜单**及 OCR 图标右键同样支持「复制为表格 (TSV · Excel)」与「复制为表格 (Markdown)」（macOS 贴图经由 AppKit `CustomLiveTextOverlayNSView` / `PinLiveTextContainerView.menu(for:)` 注入，避免 Live Text 层吞掉右键菜单）；② **美化导出（Beautify）多套风格预设**：双端新增 4 套预设（极光浅色 / 深邃极光 / 纯白极简 / 透明圆角阴影），截图工具栏美化按钮（`B`）支持右键菜单选预设及 `Shift+B` 循环切换并弹 Toast 反馈，记住上次所选预设 | `table_ocr::tests` 4/4 单测覆盖稀疏 3×3 表格、同格片段拼接与转义、超宽标题行与空输入；零新增外部依赖 |
| 2026-12-29 | 双端按贴图保留独立编辑草稿，重复打开时回到该草稿。文字修改及清空删除进入标注撤销历史。Windows 编辑器按同一比例显示底图和标注，导出沿用画布坐标。 | 菜单复用上次选区时以原显示器和选区比例为准。延时截图仅在倒计时期间注册全局 `Esc`，注册失败时提示点击取消。旋转或翻转后丢弃旧图片的 OCR 结果，表格还原保留与其他单元格同行的宽文字块。 |
| 2026-12-29 | 双端编辑器复用截图标注的几何规则，支持点选、拖动、八手柄缩放、方向键微调和删除，编辑操作可撤销。单击选择已有文字，双击进入编辑。截图中文字的点选遵循可见隐私遮罩的叠放顺序。Windows 编辑窗口按显示器工作区限宽限高，工具栏空间不足时换行。 | 标尺仅在有读数时复制。直线和标尺按鼠标原始方向吸附，到达边界后沿吸附方向缩短。隐藏全部贴图后新贴图沿用隐藏状态。美化导出配色、渐变和尺寸由共享资源生成。 |
| 2026-12-29 | 剪贴板升级第 1 批（核心 + 双端对齐）：① **自定义应用黑名单（App Ignore List）**：`ClipboardSettings` 新增 `ignored_apps`（向后兼容旧配置），监听线程在文本与图片入库前按精确大小写无关匹配应用名称、macOS Bundle ID 或 Windows 可执行文件名/去后缀名，跳过命中应用；新增 FFI `clipboard_list_known_apps` 查询历史最近来源应用，双端设置页「剪贴板策略」支持手动添加、一键删除及从最近来源应用一键勾选，备份恢复后同步热更新监听规则；② **密钥与口令自动防录制（Auto-skip Secrets）**：`ClipboardSettings` 新增可选开关 `ignore_secrets`（默认关闭，不误伤普通邮箱/IP/占位符），纯 Rust `dev_tools::contains_secret_material` 精准识别 PEM 私钥、主流 API Key 前缀、Bearer Token 及非占位敏感键值 | 新增 `settings::tests`、`dev_tools::tests::contains_secret_material_*`、`clipboard::tests::matches_ignored_apps_*` 与 `store::tests` 单测；双端标签胶囊统一使用 `DesignTokens` 语义色 |
| 2026-12-29 | 剪贴板升级第 2 批（核心 + 双端对齐）：**粘贴队列 / 顺序粘贴（Paste Stack）**：新增纯 Rust 状态机 `clipboard::paste_stack`（支持 FIFO 顺序 / LIFO 倒序实时切换、自动录制新复制文本/图片、从历史手动入队、删除自动剔除失效项、上限 100 项）与不切窗原位粘贴 `paste::trigger_paste_in_place_async`（等待修饰键释放后再发 `⌘V`/`Ctrl+V`，且通过 `suppress_capture_for` + `set_last_hash` 避免自粘贴回环入队）；双端新增底部无焦点可拖拽毛玻璃浮窗（macOS 纯 AppKit `PasteStackHudController`，Windows `WS_EX_NOACTIVATE` + `MA_NOACTIVATE` `PasteStackWindow`），仅在开启期间动态注册 `⌥⇧V` / `Alt+Shift+V` 全局粘贴下一条热键；菜单栏/托盘与剪贴板面板底部提供快捷入口，面板内支持 `⌘⇧Q` / `Ctrl+Shift+Q` 将选中历史条目直接加入队列 | 新增 `paste_stack::tests` 覆盖 FIFO/LIFO 切换、手动入队与删除剔除；HUD 全程不抢焦点且关闭即释放窗口与热键 |
| 2026-12-29 | 剪贴板升级第 3 批（核心 + 双端对齐）：**剪贴板图片 OCR 后台索引（以文搜图）**：`ClipboardSettings` 新增可选开关 `index_image_ocr`（默认关闭，关闭时零后台线程与零额外内存）；SQLite `clipboard_items` 新增 `ocr_text` 列（向后兼容自动迁移与备份恢复），写入时同步生成中文拼音索引，搜索同时匹配原文、拼音与图片 `ocr_text`；开启后按需懒启动单后台低优先级线程 `pinclip-clip-ocr-indexer`（macOS 包裹 `autoreleasepool`，优先复用本地 `ocr-ppocr` 能力包并自动回退系统 OCR，自动补扫最近 25 张未索引截图，空闲阻塞 Condvar 0% CPU）；双端剪贴板列表图片卡片右侧直接展示带关键词高亮的 OCR 摘录（不改变既有 O(1) 行高） | 新增 `store::tests` 覆盖图片 OCR 原文检索与拼音以文搜图；通过 `clipboard_set_bundled_packs_dir` 自动透传内置能力包路径 |
| 2026-12-29 | 剪贴板升级第 4 批（核心 + 双端对齐）：① **文件条目支持（`ClipKind::File`）**：监听线程优先读取系统文件剪贴板（macOS `NSPasteboard` 文件 URL、Windows `CF_HDROP`），避免 Finder/资源管理器文件图标或文件名覆盖真实文件；支持 `type:file` 筛选、中文文件名拼音检索、按 `Enter` 原样粘贴文件、`Shift+Enter` 一键粘贴 Shell 转义后的文件路径；② **轻量 Snippet（备注 / `#标签` / 动态占位符）**：SQLite 新增 `note` 列（兼容迁移与备份恢复），支持在 `⌘E` / `Ctrl+E` 编辑浮层中为任意条目添加备注/别名与 `#标签`（如 `#sql` `#常用`）并同步构建中文拼音索引（搜索 `#tag` 或备注拼音均可直达）；新增纯 Rust `clipboard::snippet` 模块，在粘贴时实时展开 `{{date}}`、`{{time}}`、`{{datetime}}`、`{{uuid}}` 而不污染历史模板原文 | 新增 `snippet::tests` 与 `store::tests` 覆盖文件条目、`#tag` 过滤、备注拼音检索及占位符展开；零新增外部依赖 |
| 2026-12-29 | 剪贴板复核修正：粘贴队列串行写入系统剪贴板和发送粘贴快捷键，Windows 文件粘贴使用有窗口所有者的 CF_HDROP。文本全文就绪后才启用内容保存，备注可单独保存，显式保存的模板才展开占位符。双端补齐文件筛选和多文件拖出，备注浮层支持紧凑布局，长应用标签省略后仍可移除。 | 队列浮窗使用同一组共享尺寸与图标，初始显示在鼠标所在屏幕底部。后台图像索引逐行缩放，最长边为 2048 像素，通过系统 OCR 识别。关闭索引或恢复数据库时丢弃旧任务结果。macOS 在应用退出前台时记录剪贴板序号，补充忽略名单的轮询判断。 |
| 2026-12-29 | macOS 剪贴板面板在输入法完成后统一处理 Return 与数字键盘 Enter。历史文件通过文件 URL、Finder 文件引用和文件名列表写入剪贴板。面板退场后，确认原目标应用已回到前台且剪贴板内容未被替换，再向该进程发送粘贴。 | 入库保存文件路径。粘贴前区分文件访问被拒绝和原路径不可用，面板收起后发生的剪贴板写入错误通过浮层提示。 |
| 2026-12-29 | macOS 设置的权限卡增加可选的「完全磁盘访问权限」入口，说明它可用于粘贴受保护位置的历史文件。每次启动后首次因权限拒绝而粘贴失败时，提供打开系统设置或取消的选择。 | 用户在系统设置中自行授权。PinClip 在启动时不探测受保护文件，也不通过读取特定目录猜测授权状态。 |
| 2026-12-29 | **翻译 & 跨模块联动 Batch 1**：(1) 翻译引擎失败自动降级：已配置的主引擎运行时失败时按优先级自动降级至下一个已启用且已配置引擎，并在翻译窗口底栏提示来源与目标引擎（未配置凭证的主引擎与「测试」按钮不降级，保留明确报错）；(2) 翻译结果「替换原文」（macOS `⌘⇧↩` / Windows `Ctrl+Shift+Enter`）与一键「贴到桌面（Text Pin）」；(3) 剪贴板历史图片行与快速预览增加「标注 / 隐私打码」入口，基于临时副本打开标注编辑器，并在双端标注编辑器中补齐一键隐私打码（`M` 快捷键 + 右键范围/实色切换）；(4) 新增「截图提取文字 (OCR)」静默直拷模式（菜单栏 / 托盘入口，且常规截图框选后支持 `Shift+O` 直拷），识别后直接写入剪贴板并弹出 HUD，不打开贴图窗口。 | `translate/mod.rs`、`pinclip-ffi`、`shared/i18n` + `icons.json`、macOS 与 Windows 双端同步实现；剪贴板图片标注始终复制临时副本 (`ownsTempFile: true`)，绝不修改剪贴板原始图片。 |
| 2026-12-29 | **翻译 Batch 2（生词本收藏 + 词典视图 + 系统原生朗读 TTS）**：(1) `translate_history` 新增 `starred` 列（自动平滑迁移 + 备份恢复兼容），重译同词保留收藏状态，200 条滚动上限与「清空未收藏」均豁免已收藏条目；翻译窗结果栏与设置页翻译历史均支持一键星标、按「全部 / 已收藏」筛选及导出 Markdown / CSV（UTF-8 BOM）；(2) Google 免费引擎查询单词/短语时附带 `dt=bd&dt=rm` 解析音标与按词性分组释义，在双端翻译窗展示紧凑词典卡片（点击释义即可复制）；(3) 零第三方依赖接入系统原生朗读（macOS `AVSpeechSynthesizer`、Windows SAPI5 COM `SAPI.SpVoice`），支持原文与译文独立朗读/停止与语种自动匹配。 | macOS 依赖系统 `AVFoundation`（不引入第三方库，`otool -L` 保持纯 Apple 系统框架）；Windows 通过 Late-Bound COM 调用内置 `SAPI.SpVoice`（零额外 NuGet 依赖）。 |
| 2026-12-29 | **翻译 Batch 3（场景模式 + 自定义术语表 Glossary + 多引擎并行对照）**：(1) 翻译窗新增场景胶囊（「精准翻译 / 地道润色 / 技术文档 / 解释代码」），支持 `{{scene_instruction}}` 模板变量并对现有 LLM 插件自动注入系统提示词，润色与代码解释模式不触发同语种自动翻转，传统机翻引擎给出轻量提示；(2) 自定义术语表持久化于 `plugin_state.json`（自动纳入 WebDAV / iCloud 备份），LLM 插件按需注入命中术语（支持 `{{glossary}}`），传统机翻引擎采用大小写不敏感占位符保护与还原（词边界匹配防误伤）；(3) 新增「多引擎对照」开关与 `translate_text_multi` 并发接口（`JoinSet` 并发请求最多 3 个已启用且已配置引擎），译文区展示带耗时的堆叠对照卡片，每张卡片支持独立复制、替换原文、贴到桌面、朗读与局部错误隔离。 | `translate/mod.rs`、`translate/http_adapter.rs`、`pinclip-ffi`、`shared/`、macOS 与 Windows 双端同步实现。 |
| 2026-12-29 | **翻译 Batch 4（LLM 插件 SSE / NDJSON 流式输出）**：`CustomHttpResponseSpec` 新增可选 `stream` 与 `stream_delta_path`（未显式配置时自动识别 OpenAI / DeepSeek / Ollama / Anthropic 大模型模板并开启流式；若服务端返回普通 JSON 则平滑降级解析，零破坏性）。FFI 新增 `translate_stream_start` / `translate_stream_state` / `translate_stream_cancel` 与 `translate:stream-updated` 节流事件（首字立即推送、后续 ~35ms 合并刷新，避免 120fps 主线程抖动），新请求或关闭窗口时立即中止底层 HTTP 流并释放缓冲；若流式引擎在首字输出前失败且允许降级，自动平滑回退到下一个已配置引擎。 | 复用了现有事件回调与状态快照机制，零 C ABI 破坏；双端 `TranslateViewModel` / `TranslateWindow` 统一接入流式管线。 |
| 2026-12-29 | Windows 普通截图与延时截图在取屏前立即隐藏剪贴板面板，关闭预览、编辑和对比浮层，并安排隐藏后的缓存回收。 | 常规关闭仍使用既有退场动效。两种隐藏路径共用回收逻辑，重开会取消待执行的回收。 |
| 2026-12-31 | 双端剪贴板在当前查询返回前停用粘贴，区分无历史、无匹配和加载失败。筛选快捷键改用 `Ctrl+Tab`，删除仅从列表焦点触发。 | 保留输入法编辑和平台原生焦点顺序，空状态提供清除筛选或重试。隐藏面板时取消仍在等待的粘贴。 |
| 2026-12-31 | Windows 截图主操作排在可换行工具栏的起始位置，次要动作和原右键选项通过「更多」进入。Windows 设置将剪贴板策略、快捷键和备份作为可显式保存的草稿。 | 截图工具和动作原有快捷键继续可用。切页保留设置草稿。备份位置变更后先保存设置，再从新位置选择恢复版本。 |
