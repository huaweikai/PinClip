# PinClip 项目全景文档（AI / 开发者速读指南）

> 本文档旨在让后续 AI 会话或开发者无需全量扫描代码仓库，即可快速掌握 PinClip 的整体架构、目录职责、已实现功能、平台差异与数据协议。

---

## 1. 项目概览

**PinClip** 是一个面向 **macOS / Windows** 的轻量级桌面效率工具，集成了三大核心能力：
1. **键盘流剪贴板历史**（文本 + 图片持久化、隐私过滤、搜索、自动粘贴）
2. **截图标注与置顶贴图（Pin）**（多工具标注、置顶悬浮窗缩放/透明、图片内 Live-Text OCR 选字）
3. **插件式翻译**（划词无污染取词翻译、截图 OCR 原位覆盖翻译、内置引擎 + 声明式 JSON HTTP 自定义插件）

### 技术栈
- **应用框架**：Tauri v2（`src-tauri`），常驻系统托盘 / 菜单栏，单实例运行（`tauri-plugin-single-instance`）
- **后端（Rust）**：`rusqlite`（bundled SQLite）、`arboard`（系统剪贴板）、`xcap`（非 macOS 截屏）、`image`、`reqwest`（rustls）、`tokio`、`tauri-plugin-global-shortcut`、`tauri-plugin-autostart`、`tauri-plugin-opener`
- **平台原生桥接**：
  - macOS：Objective-C（`native/vision_ocr.m`，通过 `cc` 编译链接 Apple `Vision` / `AppKit` / `QuartzCore`）+ `objc2-app-kit` + `/usr/sbin/screencapture` + `CoreGraphics` FFI
  - Windows：`windows` crate v0.58（WinRT `Windows.Media.Ocr` / `Graphics.Imaging`）+ `user32` / `kernel32` FFI
- **前端**：React 19 + TypeScript 5.8 + Vite 6 + Tailwind CSS v4 + `lucide-react`

---

## 2. 目录结构与文件索引

```text
PinClip/
├── package.json                          # 前端依赖与脚本 (dev / build / tauri)
├── vite.config.ts                        # Vite + Tailwind v4 配置（端口 1420）
├── index.html                            # 单入口 HTML（所有 Tauri 窗口共用）
├── README.md                             # 项目简介与默认快捷键
├── .github/workflows/build.yml           # macOS (ARM/Intel) + Windows CI 测试/Clippy/打包
├── docs/
│   ├── PROJECT_OVERVIEW.md               # 本文档：项目结构与能力全景
│   └── TRANSLATOR_PLUGIN_SPEC.md         # 自定义翻译插件 JSON Schema (v1) 规范
│
├── src/                                  # React 前端（按窗口标签分发）
│   ├── main.tsx                          # 挂载 ThemeProvider -> I18nProvider -> App
│   ├── App.tsx                           # 根据 Tauri window label 路由到 6 类窗口组件
│   ├── index.css                         # 全局样式 / Tailwind 入口
│   ├── theme/index.tsx                   # 主题上下文 (auto/light/dark) + 跨窗口事件同步
│   ├── i18n/
│   │   ├── index.tsx                     # 国际化上下文 (auto/zh-CN/en) + 内置插件名本地化
│   │   └── locales/{zh-CN,en}.ts         # 中英文文案字典
│   ├── lib/
│   │   ├── tauri.ts                      # 所有 Tauri invoke 命令封装与 TypeScript 类型定义
│   │   └── pluginTemplates.ts            # 预设插件模板 (OpenAI/DeepSeek、Ollama、DeepLX、空白)
│   ├── components/
│   │   └── OcrTextOverlay.tsx            # 图片 Live-Text 透明可选文字层 (Canvas measureText + scaleX)
│   └── windows/
│       ├── ClipboardWindow.tsx           # 剪贴板历史浮窗（键盘流导航/搜索/过滤/置顶/翻译/删除）
│       ├── ScreenshotWindow.tsx          # 非 macOS 全屏截图选区遮罩（Canvas 60fps 框选）
│       ├── EditorWindow.tsx              # 截图标注编辑器（矩形/箭头/画笔/马赛克/文字/OCR/贴图）
│       ├── PinWindow.tsx                 # 置顶贴图悬浮窗（滚轮缩放/拖拽/半透明/OCR/复制/翻译）
│       ├── TranslateWindow.tsx           # 翻译窗口（文本模式 + 图片覆盖/原文/双语模式）
│       └── SettingsWindow.tsx            # 多 Tab 设置中心（常规/权限/剪贴板策略/快捷键/插件管理）
│
└── src-tauri/                            # Rust + 原生后端
    ├── Cargo.toml                        # Rust 依赖与分平台特性配置
    ├── build.rs                          # macOS 下编译 native/vision_ocr.m 并链接系统 Framework
    ├── tauri.conf.json                   # Tauri 配置（app identifier: com.pinclip.app）
    ├── capabilities/default.json         # 窗口权限清单（含 pin-* 通配与 pinclip://app）
    ├── native/
    │   └── vision_ocr.m                  # macOS 原生 ObjC：Apple Vision OCR、系统语言、统一标题栏、无边框圆角
    └── src/
        ├── main.rs                       # 二进制入口 -> pinclip_lib::run()
        ├── lib.rs                        # Tauri Builder、全部 #[tauri::command] 注册、setup 初始化、macOS pinclip:// 协议
        ├── windows.rs                    # 窗口创建、混合内存生命周期（空闲销毁）、主题/圆角应用
        ├── shortcuts.rs                  # 全局快捷键配置/冲突校验/热重载/暂停恢复/4 个核心触发入口
        ├── tray.rs                       # 系统托盘菜单构建与多语言/快捷键动态刷新
        └── modules/
            ├── mod.rs
            ├── app_settings.rs           # 应用设置（语言/主题/剪贴板隐私与保留策略）持久化与系统语言检测
            ├── screenshot.rs             # 截屏管理（macOS screencapture / 非 macOS xcap）、裁切、图片翻译异步派发
            ├── pin.rs                    # 编辑器图片缓存、pin-* 置顶贴图窗口生命周期与图片读写/保存桌面
            ├── clipboard/
            │   ├── mod.rs                # ClipboardManager（协调存储、去重哈希、写入剪贴板与自动粘贴）
            │   ├── store.rs              # SQLite WAL 存储、文本/图片去重、缩略图生成、时间/数量自动清理
            │   ├── listener.rs           # 350ms 轮询监听（OS sequence number 零分配快路径 + 密码管理器过滤）
            │   └── paste.rs              # 前台窗口记录/恢复、无障碍权限检查、模拟 Cmd/Ctrl+C/V、无污染划词取词
            └── translate/
                ├── mod.rs                # TranslateManager、插件注册/排序/配置持久化、批量调度、语言自动判断
                ├── ocr.rs                # 跨平台本地 OCR 封装（macOS Vision / Windows WinRT）、阅读序排序、背景/文字色采样
                ├── google.rs             # 内置免费 Google 翻译适配器（并发限流 6）
                ├── volcengine.rs         # 内置火山引擎 TranslateText（HMAC-SHA256 V4 签名、原生批量）
                └── http_adapter.rs       # Pot 风格声明式 JSON HTTP 插件引擎（占位符模板 + JSON Path 提取 + 并发限流 5）
```

---

## 3. 当前已实现功能清单

### 3.1 剪贴板历史（默认 `Alt/Option + V`）
- **后台监听**：独立线程每 350ms 检查 OS 剪贴板序列号，无变化时零分配跳过；支持文本与图片（最大 8K 像素上限）。
- **隐私保护**：自动忽略主流密码管理器写入的敏感/临时剪贴板标记（macOS `org.nspasteboard.ConcealedType` 等，Windows `ExcludeClipboardContentFromMonitorProcessing`），可在设置中开关。
- **持久化与自动清理**：SQLite（WAL 模式）按 SHA-256 去重并置顶更新时间；图片落盘原图 + 220px 缩略图；支持按最大未置顶条数（默认 500）与保留天数（默认 30 天）自动清理，置顶项豁免。
- **键盘流交互**：打开默认聚焦搜索框；`↓`/`↑` 选择记录，`Tab` 切换分类（全部/文本/图片/置顶），`Enter` 复制并自动粘贴回上一个应用，`Cmd/Ctrl+Backspace` 删除，`Esc` 隐藏；文本条目支持一键转翻译。

### 3.2 截图、标注与置顶贴图（默认 `Alt/Option + A`）
- **截屏捕获**：
  - macOS：调用系统原生 `/usr/sbin/screencapture -i -x -o -t png`，原生多屏/窗口选区。
  - Windows / 其他：`xcap` 截取鼠标所在显示器，打开全屏 `ScreenshotWindow` Canvas 框选。
- **标注编辑器（`EditorWindow`）**：
  - 工具：矩形、箭头、自由画笔、马赛克画笔、文字输入；支持 6 色与小/中/大尺寸预设。
  - 操作：撤销/重做（`Cmd/Ctrl+Z` / `Shift+Z`）、重置、复制到剪贴板（`Enter` / `Cmd/Ctrl+C`）、保存 PNG 到桌面（`Cmd/Ctrl+S`）、一键置顶贴图（`P`）、一键转截图翻译、切换本地 OCR 选字模式（`O`）。
- **置顶贴图（`PinWindow`，窗口标签 `pin-<id>`）**：
  - 支持同时创建多个无边框置顶悬浮窗；窗口关闭即释放对应图片内存。
  - 支持鼠标拖拽、滚轮缩放（25%–300%）、半透明切换（62%）、双击/`Esc` 关闭、复制图片、发起图片翻译、本地 OCR 透明选字复制。

### 3.3 插件式翻译（划词 `Alt/Option + T` / 截图翻译 `Alt/Option + S`）
- **划词/文本翻译**：触发快捷键时临时屏蔽剪贴板监听，模拟 `Cmd/Ctrl+C` 抓选区文本，恢复原文本剪贴板后打开 `TranslateWindow` 自动翻译。
- **截图翻译**：框选区域 → 立即打开翻译窗展示图片与加载态 → 后台本地 OCR 识别文字块并采样每块背景色/前景色 → 批量调用当前默认翻译插件 → 支持 **原位覆盖译文 / 原图 Live-Text 选字 / 双语对照列表** 三种视图，且可切换引擎/目标语言直接重译（无需重新 OCR）。
- **语言自动策略（`auto`）**：若待译文本 CJK 字符占比 ≥ 20%，自动译为英文；否则译为简体中文。
- **插件体系**：
  - 内置：`google-free`（默认启用，免配置）、`volcengine`（火山引擎官方 API，V4 签名，原生数组批量翻译）。
  - 自定义：支持从设置页内置模板（OpenAI/DeepSeek、Ollama、DeepLX、空白）安装或直接放入 `<app_data_dir>/plugins/<id>.json`，详见 [TRANSLATOR_PLUGIN_SPEC.md](./TRANSLATOR_PLUGIN_SPEC.md)。
  - 管理：支持启停、设为默认、调整优先级顺序、动态表单配置、一键连通性测试、打开插件目录与热重载。

### 3.4 系统与基础设置（`SettingsWindow`）
- 常驻托盘菜单（展示当前绑定快捷键，支持快捷打开各功能与退出）；关闭所有窗口不退出进程（`RunEvent::ExitRequested` 拦截）。
- 开机自启、界面语言（跟随系统 / 简体中文 / English）、主题外观（跟随系统 / 浅色 / 深色，同步原生窗口主题与前端 `dark` class）。
- 自定义 4 组全局快捷键（录制时自动暂停全局热键防止误触发，保存失败自动回滚，支持恢复默认）。
- macOS 辅助功能与录屏权限状态检测及一键跳转系统设置。

---

## 4. 核心架构与运行机制

### 4.1 窗口路由与内存策略
- 所有窗口共用同一个前端入口，[App.tsx](../src/App.tsx) 根据 `getCurrentWindow().label` 渲染对应页面：`clipboard`、`translate`、`screenshot`、`editor`、`pin-*`、`settings`（默认）。
- **混合内存生命周期**（[windows.rs](../src-tauri/src/windows.rs)）：
  - 启动时不创建常驻主窗口（仅 debug 模式自动打开 `settings`）。
  - `clipboard`：失焦或关闭时仅 `hide()` 保证连续唤起 0ms 响应；超过 **120 秒**空闲自动 `destroy()` 释放 WebView 内存。
  - `translate` / `editor` / `screenshot` / `settings` / `pin-*`：关闭后立即销毁窗口并清理 Rust 侧缓存（含 base64 图片缓冲、取消在途翻译任务）。
- macOS Release 模式下通过自定义 URI 协议 `pinclip://app/index.html` 提供静态资源，避免部分 WebView 资源限制。

### 4.2 Tauri 后端事件（Backend → Frontend）
| 事件名 | 触发时机 | 监听窗口 |
| :--- | :--- | :--- |
| `clipboard:opened` | 唤起剪贴板窗时，重置搜索模式并聚焦输入框 | `ClipboardWindow` |
| `clipboard:changed` | 剪贴板新增/置顶/删除/清理或策略变更 | `ClipboardWindow` |
| `translate:pending` | 有新的划词文本、图片加载态、图片翻译结果或错误待消费 | `TranslateWindow` |
| `translate:plugins-changed` | 插件启用/排序/配置/安装/删除后刷新下拉列表 | `TranslateWindow` |
| `screenshot:ready` | 非 macOS 截屏完成，通知遮罩窗拉取预览图 | `ScreenshotWindow` |
| `editor:ready` | 截图裁切完成，通知编辑器拉取新图片 | `EditorWindow` |
| `app:language-changed` | 语言切换 | `I18nProvider`（全部窗口） |
| `app:theme-changed` | 主题切换 | `ThemeProvider`（全部窗口） |
| `shortcuts:changed` | 快捷键更新 | 托盘 / 前端按需监听 |

### 4.3 本地持久化数据（`<app_data_dir>`）
- **macOS**：`~/Library/Application Support/com.pinclip.app/`
- **Windows**：`%APPDATA%\com.pinclip.app\`

| 文件 / 目录 | 内容 |
| :--- | :--- |
| `clipboard.db` | SQLite 数据库（表 `clipboard_items`：`id, kind, content, content_hash(UNIQUE), image_path, thumbnail_path, image_width, image_height, pinned, created_at, updated_at`） |
| `clipboard_images/` | 剪贴板原图 `<sha256>.png` 与缩略图 `<sha256>_thumb.png` |
| `app_settings.json` | 语言、主题、剪贴板隐私与保留策略 |
| `shortcuts.json` | 4 个全局快捷键配置 |
| `plugin_state.json` | 翻译插件排序、启停状态、各插件用户配置（含 API Key；Unix 权限 `0600`） |
| `plugins/*.json` | 用户安装的自定义 HTTP 翻译插件描述文件 |

### 4.4 跨平台原生实现对照
| 能力 | macOS | Windows |
| :--- | :--- | :--- |
| 截屏选区 | `/usr/sbin/screencapture -i -x -o -t png` | `xcap::Monitor` + `ScreenshotWindow` Canvas |
| 本地 OCR | ObjC `Vision.framework` (`VNRecognizeTextRequest`) | WinRT `Windows.Media.Ocr.OcrEngine` |
| 剪贴板变化检测 | `NSPasteboard.changeCount` | `user32::GetClipboardSequenceNumber` |
| 密码管理器过滤 | `NSPasteboard.types` 匹配 Concealed/Transient 标记 | `IsClipboardFormatAvailable("ExcludeClipboardContentFromMonitorProcessing")` |
| 焦点记录与恢复 | `NSWorkspace.frontmostApplication` + `NSRunningApplication` | 暂为空实现（待补 Win32 `Get/SetForegroundWindow`） |
| 模拟复制/粘贴 | `CoreGraphics` `CGEventPost` (`Cmd+C/V`) | `user32::SendInput` (`Ctrl+C/V`) |
| 无边框圆角 | ObjC `NSWindow` + `CALayer.cornerRadius` | 暂为空实现（待补 DWM 圆角 API） |
| 系统语言检测 | `NSLocale.preferredLanguages` | `kernel32::GetUserDefaultLocaleName` |

---

## 5. 开发、测试与构建命令

```bash
# 安装前端依赖
npm install

# 启动 Tauri 本地开发（前端 Vite 1420 + Rust 热编译）
npm run tauri dev

# 仅构建/类型检查前端
npm run build

# 运行 Rust 单元测试（涵盖剪贴板存储/清理、快捷键校验、OCR排序、Google/火山/HTTP插件）
cargo test --manifest-path src-tauri/Cargo.toml

# 运行 Clippy 严格静态检查（CI 门禁）
cargo clippy --manifest-path src-tauri/Cargo.toml --all-targets -- -D warnings
```

CI（[.github/workflows/build.yml](../.github/workflows/build.yml)）仅在推送 `v*` 标签或手动 `workflow_dispatch` 时触发，先在 macOS + Windows 运行前端构建、`cargo test` 与 `clippy`，通过后产出 macOS (aarch64 / x86_64 `.dmg`) 和 Windows (`.exe` / `.msi`) 安装包。

---

## 6. 已知问题与待优化项（供后续迭代参考）

1. **安全**：[http_adapter.rs](../src-tauri/src/modules/translate/http_adapter.rs) 的 `render_template` 先替换 `{{text}}` 再替换 `{{config.*}}`，存在占位符二次展开泄露配置/API Key 风险；Windows 上 `plugin_state.json` 明文无密钥库保护；`tauri.conf.json` 当前 `"csp": null`。
2. **Windows 跨平台缺陷**：
   - [screenshot.rs](../src-tauri/src/modules/screenshot.rs) 直接将 `xcap` 返回的物理坐标/尺寸传给 `LogicalPosition/LogicalSize`，高 DPI 缩放屏（125%/150%/200%）会错位；[pin.rs](../src-tauri/src/modules/pin.rs) 窗口尺寸靠图片像素硬猜 2x 缩放。
   - [paste.rs](../src-tauri/src/modules/clipboard/paste.rs) Windows 端未记录/恢复前台窗口，且 `Alt+T` 触发划词时未处理 `Alt` 键残留，可能与 `SendInput(Ctrl+C)` 冲突；划词未备份/还原图片剪贴板。
   - [windows.rs](../src-tauri/src/windows.rs) 未配置 Windows 11 DWM 原生圆角。
3. **逻辑/性能**：
   - [translate/mod.rs](../src-tauri/src/modules/translate/mod.rs) 保存必填配置后 `entry().or_insert(true)` 不会自动启用默认 `false` 的插件（如 `volcengine`）。
   - [ClipboardWindow.tsx](../src/windows/ClipboardWindow.tsx) 搜索无防抖，且 [store.rs](../src-tauri/src/modules/clipboard/store.rs) 每次查询在持锁下同步读盘 Base64 缩略图（建议改为自定义协议按需加载 + 防抖）。
   - [EditorWindow.tsx](../src/windows/EditorWindow.tsx) 拖动标注时每帧重绘全部历史操作与马赛克采样（建议离屏图层缓存）；图片链路存在多次 PNG/Base64 往返。
   - [SettingsWindow.tsx](../src/windows/SettingsWindow.tsx)（~1587 行）、[EditorWindow.tsx](../src/windows/EditorWindow.tsx)（~1061 行）、[translate/mod.rs](../src-tauri/src/modules/translate/mod.rs)（~1078 行）单文件偏大，建议按子模块拆分。
