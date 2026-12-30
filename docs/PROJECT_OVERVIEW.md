# PinClip 项目全景文档（AI / 开发者速读指南）

> 本文档帮助后续 AI 会话或开发者无需全量扫描代码仓库，即可快速掌握 PinClip 主线架构、目录职责、已实现功能、数据协议与开发命令。

---

## 1. 项目概览

**PinClip** 是一个面向 **macOS（arm64 + x86_64，macOS 13.0+）** 与 **Windows（x64）** 的轻量桌面效率工具，集成了三大核心能力：

1. **键盘流剪贴板历史**（文本 + 图片持久化、隐私过滤、搜索、自动粘贴）
2. **截图标注与置顶贴图（Pin）**（多工具标注、置顶悬浮窗缩放 / 透明、图片内 OCR 选字）
3. **插件式翻译**（划词 / 文本翻译、截图 OCR 原位覆盖翻译、内置引擎 + 声明式 JSON HTTP 自定义插件、翻译历史）

### 技术栈

- **共享核心（Rust）**：`crates/pinclip-core` — `rusqlite`（bundled SQLite，WAL）、`reqwest`（rustls）、`tokio`、`image`、`arboard`、`sha2` / `hmac`、`base64`，本地可选能力包（`ocr-ppocr` PP-OCRv5 Mobile 与 `privacy-ner` AstrLink Guard int8）共享 `ort`（`load-dynamic` 动态加载能力包内 ONNX Runtime）与 `tokenizers`；macOS 侧 `objc2` / `objc2-app-kit`，Windows 侧 `windows` crate（WinRT OCR / Imaging）与 `xcap`（非 macOS 截屏）。
- **FFI 桥接**：`crates/pinclip-ffi` — 稳定 C ABI（`cdylib` + `staticlib` + `rlib`，头文件 `include/pinclip.h`），通过 JSON action 分发调用核心能力并回调事件。
- **macOS 客户端**：Swift 5.10，SwiftUI + AppKit（`apps/macos/Package.swift`），静态链接 `Vendor/libpinclip_ffi.a`（`-Xlinker -dead_strip`）。
- **Windows 客户端**：.NET 10 WPF（`net10.0-windows`，x64），Win11 Mica / Acrylic 毛玻璃窗体。
- **共享资源**：`shared/` 为双端唯一事实来源（i18n、设计 Token、图标映射、插件模板），由 `shared/gen-resources.py` 生成 Swift / C# / XAML（生成文件禁止手改）。
- **版本号**：根目录 `VERSION` 唯一来源，生成器同步 `Cargo.toml` 与 `AppInfo`，构建脚本与 CI 自动读取。

---

## 2. 目录结构

```text
PinClip/
├── VERSION                               # 唯一版本号来源
├── AGENTS.md                             # 工程约束与协作规范
├── crates/
│   ├── pinclip-core/src/
│   │   ├── lib.rs                        # PinClipCore 门面（settings / shortcuts / clipboard / translate / backup）
│   │   ├── backup.rs                     # WebDAV 手动备份/恢复（zip 打包 + AES-256-GCM + 最小 WebDAV 客户端）
│   │   ├── dev_tools.rs                  # 开发者离线解析/转换（JWT/时间戳/JSON/URL/Base64/脱敏）与变量命名生成
│   │   ├── settings.rs                   # 应用设置（语言 / 主题 / 动效 / 贴图光边 / 剪贴板策略）
│   │   ├── shortcuts.rs                  # 全局快捷键配置校验与持久化
│   │   ├── imaging.rs                    # 截屏权限、裁切与图片辅助
│   │   ├── clipboard/                    # mod.rs（协调）、store.rs（SQLite 存储）、listener.rs（监听）、paste.rs（取词 / 自动粘贴）
│   │   └── translate/                    # TranslateManager、流式任务、术语表、翻译历史、OCR 和 HTTP 插件适配
│   └── pinclip-ffi/
│       ├── src/lib.rs                    # pinclip_create / pinclip_invoke / pinclip_destroy 等 C ABI
│       ├── src/actions/                  # JSON action 路由与分领域处理
│       └── include/pinclip.h             # C 头文件
├── apps/macos/
│   ├── Package.swift                     # SwiftPM 配置（macOS 13.0+，链接 Vendor/libpinclip_ffi.a）
│   ├── dev-macos.sh / build-macos.sh     # 增量调试 / 通用二进制 + .dmg 发布构建
│   └── Sources/PinClipMac/
│       ├── App/                          # AppCoordinator（装配、事件路由、启停）、AppMenuController、调度器与 DebugBootstrap
│       ├── Features/                     # Clipboard（含 PasteStack）、Capture（含 Overlay/Recording/Scroll）、Pins、Editor、Translate、Settings
│       ├── Annotation/                   # 截图与编辑器共用的标注画布、几何、历史与渲染
│       ├── ImageText/                    # 共用的 OCR 选字层与 ImageGeometry
│       ├── Core/                         # PinClipClient（FFI 封装与事件桥）、插件模板
│       ├── DesignSystem/                 # Theme / Motion / Components（PinHUD / PinSegmented / PinSkeleton ...）
│       ├── Platform/                     # FloatingPanel、HotKeyManager、ThemeLocaleService、TransientHUDPresenter 等 AppKit 桥
│       └── Generated/PinClipResources.swift
├── apps/windows/
│   ├── dev-windows.ps1 / build-windows.ps1 / installer.iss
│   └── PinClip.Windows/
│       ├── App.xaml.cs                   # 单实例、托盘、全局热键、核心事件和应用启停
│       ├── Features/                     # Clipboard（含粘贴队列）、Capture、Pins、Editor、Translate、Settings 的窗口协调器
│       ├── Windows/                      # Clipboard / Translate / Editor / Pin / ScreenshotOverlay / Settings 窗口
│       ├── Controls/                     # PinHUD / PinSegmented / PinSkeleton / PinScanBeam 等自绘控件
│       ├── Platform/                     # PinMotion / ThemeService / Win32Interop / WindowAnimator / I18n ...
│       ├── Core/                         # PinClipClient（FFI 封装与事件桥）、Models
│       ├── Styles/                       # Theme / Motion / Controls 样式
│       └── Generated/                    # PinClipResources.cs、ThemeBrushes.xaml、Tokens.xaml
├── shared/
│   ├── i18n/{zh-CN,en}.json              # 双端全部界面文案（键必须一一对应）
│   ├── design/{tokens.json,plugin_templates.json}
│   ├── icons/{icons.json,app/}
│   ├── animations/                       # 预留 Lottie 目录
│   ├── gen-resources.py                  # 资源生成器（--check 用于 CI 门禁）
│   └── README.md
├── docs/
│   ├── PROJECT_OVERVIEW.md               # 本文档
│   ├── design-overhaul.md                # Vivid Glass 视觉与动效规范 + 决策记录
│   ├── TRANSLATOR_PLUGIN_SPEC.md         # 自定义翻译插件 JSON Schema (v1)
│   └── releases/v0.3.0.md                # 当前版本更新日志
└── src-tauri/ & src/                     # 旧版 Tauri v2 实现（仅作参考，不再作为开发目标）
```

---

## 3. 当前已实现功能

### 3.1 剪贴板历史（默认 `Alt/Option + V`）
- **后台监听**：独立线程监听系统剪贴板变化，支持文本与图片（含缩略图落盘、内容哈希去重）。
- **隐私保护**：自动忽略密码管理器写入的敏感 / 临时剪贴板标记，可在设置中开关。
- **持久化与自动清理**：SQLite（WAL）按内容哈希去重并刷新时间；支持最大未置顶条数（默认 500）与保留天数（默认 30 天）自动清理，置顶项豁免。
- **键盘流交互**：搜索、分类筛选（全部 / 文本 / 图片 / 置顶）、快速预览、秒贴、置顶、删除与清空未置顶；文本与图片条目均可一键转翻译（图片直接进入图片翻译）。
- **搜索与筛选**：空格分词多关键词 AND、`type:image|text|link|code|color|pinned` 与 `app:<名称/标识>` 过滤词、命中词高亮；支持拼音首字母与全拼检索（`sfz` / `shenfen` 命中「身份证」，索引列 `pinyin_index` 仅取前 2000 字）。
- **来源 App**：录制时记录剪贴板来源（Windows 进程 / macOS 前台 App），行内展示应用图标与名称并支持 `app:` 检索；旧库自动迁移补列。
- **拖出与编辑后粘贴**：条目可拖出（图片为文件、文本为纯文本）；文本条目按 `⌘E`（macOS）/ `Ctrl+E`（Windows）在面板内编辑后直接粘贴到原应用（不写回历史，核心 `clipboard_copy_text`）。
- **开发者快速解析与一键转换**：在文本快速预览浮层中离线自动识别 JWT（含 `exp` 有效/过期状态）、Unix 时间戳 / 日期、转义 JSON、URL Query、Base64 与敏感信息，提供横向一键转换条（格式化/压缩/反转义 JSON、解码 JWT、时间戳互转、URL/Base64 编解码、脱敏打码、单行清洗、命名风格转换），支持直接复制或粘贴转换结果而不污染历史。
- **低内存**：macOS 端面板使用纯 AppKit 物理复用 `NSTableView`（120fps、无 SwiftUI 常驻），窗口关闭 / 空闲后释放视图模型与缩略图缓存。

### 3.2 截图、标注与置顶贴图（默认 `Alt/Option + A`）
- **截屏捕获**：macOS 使用系统 `/usr/sbin/screencapture`；Windows 使用 `xcap` / BitBlt 链路并打开全屏选区遮罩。
- **标注编辑器**：矩形、箭头、画笔、马赛克、文字、序号气泡（`6`）、聚焦遮罩（`7`）；撤销 / 重做、美化边距导出（`B`）、放大镜 `Shift` 切换 HEX/RGB/HSL 取色、复制、保存 PNG、一键置顶贴图、二维码识别直拷（`Q`）、转截图翻译、OCR 选字（`O`，选区原位落入贴图窗并自动识别选字，连续行按段落合并后可跨行拖选）；标注画完自动选中，可拖内部移动、拖手柄缩放（`Delete` 删除、方向键微调）；工具栏「隐私打码」（`M`）本地识别手机号/座机/身份证/银行卡/邮箱/护照并用不可逆像素化马赛克自动遮挡；姓名、地址与密钥可由可选「扩展能力包」（`privacy-ner`，AstrLink Guard int8 ONNX，空闲 90 秒自动卸载释放内存）补充识别，未安装或损坏时自动回退纯规则检测。设置页「扩展能力包」列表展示已注册能力包状态并支持通用 zip 导入 / 按包移除 / 打开发布页（完整版内置，Lite 版按需导入，应用运行时不访问 GitHub）。
- **置顶贴图（Pin）**：支持图片贴图与剪贴板「文本贴图」（原文或开发者转换后的 JSON/JWT 一键贴桌面）；无边框置顶悬浮窗支持拖拽、滚轮缩放/字号缩放、半透明、**鼠标穿透（`X`，菜单栏/托盘一键解除）**、边缘磁吸、悬停工具条、OCR 选字、复制与翻译；关闭即释放资源与临时文件。

### 3.3 插件式翻译（划词 `Alt/Option + T` / 截图翻译 `Alt/Option + S`）
- **划词 / 文本翻译**：无污染抓取选中文本后打开翻译窗口自动翻译；文本翻译支持切换引擎与目标语言重译。
- **截图翻译**：框选区域 → 本地 OCR 识别文字块与配色采样 → 批量调用当前默认翻译插件 → 支持 **原位覆盖译文 / 原图 Live-Text 选字 / 双语对照** 三种视图，切换引擎 / 目标语言可直接重译。
- **语言自动策略（`auto`）**：按文本文字系统判断源语言，中 → 英、其余 → 简中智能互翻，显式目标语言与检测结果一致时自动翻转。
- **插件体系**：内置 `google-free`（默认启用）与 `volcengine`（火山引擎 V4 签名）；支持从设置页模板（OpenAI / DeepSeek、Ollama、DeepLX、空白）或 `plugins/<id>.json` 安装自定义 HTTP 插件，详见 [TRANSLATOR_PLUGIN_SPEC.md](./TRANSLATOR_PLUGIN_SPEC.md)。
- **翻译动作反馈**：复制按钮对勾变形 + `PinHUD` 提示；文本翻译点「复制译文」后约 0.7 秒自动关闭翻译弹窗（重新翻译 / 重新打开会取消）；译文为简洁英文短语时自动展示「变量命名」条（`camelCase` / `snake_case` / `PascalCase` / `kebab-case` / `UPPER_SNAKE`），一键复制命名并自动关窗。

### 3.4 翻译历史（设置页）
- **记录范围**：仅文本翻译；`TranslateManager::translate()` 成功返回前最佳努力写入（写失败不影响翻译）。
- **存储与淘汰**：`clipboard.db` 中 `translate_history` 表；同一 `source_text + target_lang` 重新翻译时刷新译文/时间并置顶；最多保留最近 **200** 条，超出自动淘汰最旧记录。
- **FFI 接口**：`translate_history_list`（可选 `query` / `limit`；`query` 按空格分词 AND，同时匹配原文与译文，`%`/`_` 按字面转义）、`translate_history_delete`（`id`）、`translate_history_clear`；写入 / 删除 / 清空后广播 `translate:history-changed` 事件，双端设置页实时刷新。
- **设置页交互**（macOS 与 Windows 一致）：侧边栏「翻译历史」分区展示原文、译文、语言方向、引擎与时间；顶部支持关键词搜索（原文/译文，150ms 防抖，区分「暂无记录」与「没有匹配」空态）与 **清空全部**（带确认）；行内提供 **预览对照（并排展示原文/译文全文，可选中滚动、复制原文/译文，Esc/遮罩或关闭按钮退出，条目被删自动关闭）、复制译文、复制原文、在翻译窗口打开（回填原文重新翻译）、删除单条**。

### 3.5 设置页
- 双端统一分区：**常规与外观**（语言、主题、动效强度、贴图聚焦光边、开机自启、macOS 权限）、**剪贴板策略**、**全局快捷键**、**翻译插件**、**翻译历史**、**备份（WebDAV；macOS 另可选 iCloud 云盘）**、**关于软件**（版本、运行环境、仓库链接）。

### 3.6 备份与恢复（设置页「备份」，WebDAV / iCloud 云盘，支持自动备份与版本留存）
- **配置**：`backup_config.json`（`provider` = `webdav`（默认，缺省/未知值回落）或 `icloud`；服务器 URL / 用户名 / 密码 / 远端目录；`save_passphrase`、`auto_enabled`、`auto_interval_minutes`（默认 1440，范围 15–10080）、`version_count`（默认 5，0 = 仅保留最新，上限 50），Unix 0600）。未开启 `save_passphrase` 时加密口令不落盘，留空则不加密；开启后口令存入系统安全存储（macOS Keychain `com.pinclip.app.backup` / Windows DPAPI `backup_passphrase.bin`，留空保存会沿用已存口令，关闭开关即删除）。`icloud` 模式下 `remote_dir` 复用为 iCloud Drive 子目录名，且不校验 URL。
- **备份包**：WebDAV 上传到 `${url}/${remote_dir}/pinclip-backup.pcb`；macOS 的 iCloud 云盘模式以临时文件 + rename 原子写入 `~/Library/Mobile Documents/com~apple~CloudDocs/<remote_dir>/pinclip-backup.pcb`（非沙盒 Developer ID 构建直接读写，无需 entitlement / CloudKit）；容器头 `PCBAK001` + 标志位，zip 载荷包含 `manifest.json`、`app_settings.json`、`shortcuts.json`、`plugin_state.json`、`plugins/*.json`、`clipboard.db`（`VACUUM INTO` 一致快照）与可选 `clipboard_images/*`。远端目录通过逐级 `MKCOL` 自动创建，Basic Auth 支持 https 与局域网 http。
- **口令加密**：PBKDF2-HMAC-SHA256（12 万次）+ AES-256-GCM（16 字节随机盐 + 12 字节随机 nonce）。
- **自动备份**：macOS/Windows 端启动 60s 后首次、之后每 30 分钟后台调用 `backup_auto_tick`；core 纯函数 `auto_decision` 按「开关 → 配置有效 → 距上次成功 ≥ 间隔 → 失败后 30 分钟冷却 → 数据指纹变化 → 非并发忙」判定是否执行。数据指纹 `data_fingerprint` 为 SHA-256：`clipboard_items` 行（id/pinned/updated_at/内容长度/图片路径）+ `translate_history` 行 + 设置/快捷键/插件 JSON +（开启图片时）`clipboard_images/` 清单。
- **版本留存**：每次成功备份先写 UTC 时间戳版本 `pinclip-backup-YYYYMMDD-HHMMSS.pcb`（`version_count > 0` 时），再覆盖 `pinclip-backup.pcb`，随后列举远端（WebDAV `PROPFIND` / iCloud `read_dir`）删除超出保留数的最旧版本；版本名严格白名单校验。状态写入 `backup_state.json`（最近成功时间、指纹、最近尝试/失败信息）。
- **恢复流程**：`backup_restore` 按 `version` 下载指定历史版本（缺省为最新 `pinclip-backup.pcb`；`backup_list_versions` 提供最新 + 历史版本列表与大小）→ 解密 → 解压到临时工作目录 → 全量校验（设置/快捷键/插件 JSON、剪贴板库表结构）→ 当前数据留存到 `restore_safety/` → 覆盖设置/快捷键/插件文件并重载管理器 → `ATTACH` 导入剪贴板库（重写图片绝对路径、重置自增序列、可选替换 `clipboard_images/`）→ 广播 `clipboard:changed` / `translate:plugins-changed` / `translate:history-changed` / `shortcuts:changed` / `app:*` 事件刷新双端界面。

---

## 4. 核心架构与协议

### 4.1 FFI 调用与事件

- 调用：`pinclip_invoke(handle, action, payload_json)`，统一返回信封 `{"ok":true,"data":...}` 或 `{"ok":false,"error":"..."}`。
- 事件：核心通过注册的回调异步推送事件名，双端客户端统一桥接到主线程 / UI Dispatcher。

| 事件名 | 触发时机 |
| :--- | :--- |
| `clipboard:changed` | 剪贴板新增 / 置顶 / 删除 / 清理 / 策略变更 |
| `translate:plugins-changed` | 插件启停 / 排序 / 配置 / 安装 / 删除 / 重载 |
| `translate:history-changed` | 翻译历史写入 / 删除 / 清空 |
| `shortcuts:changed` | 快捷键保存 / 重置 |
| `app:language-changed` / `app:theme-changed` / `app:motion-changed` / `app:pin-glow-changed` | 对应设置保存后 |

主要 action 分组：
- 设置与系统：`get_data_dir`、`get_app_settings`、`set_language`、`set_theme`、`set_motion_level`、`set_pin_focus_glow`、`save_clipboard_settings`、`get_system_permissions`、`trim_memory`
- 快捷键：`get_shortcuts`、`save_shortcuts`、`reset_shortcuts`
- 剪贴板：`clipboard_list`、`clipboard_get_content`、`clipboard_capture_frontmost`、`clipboard_restore_previous`、`clipboard_copy_item`、`clipboard_copy_text`、`clipboard_toggle_pin`、`clipboard_delete`、`clipboard_clear_unpinned`、`capture_selected_text`
- 翻译：`list_translator_plugins`、`translate_set_plugin_enabled/default`、`translate_move_plugin`、`translate_save_plugin_config`、`translate_install_custom_plugin`、`translate_delete_custom_plugin`、`translate_reload_plugins`、`translate_get_plugins_dir`、`translate_text`、`translate_test_provider`、`translate_retranslate_blocks`、`translate_image_file`
- 翻译历史：`translate_history_list`、`translate_history_delete`、`translate_history_clear`
- 备份：`backup_get_config`、`backup_save_config`（可带 `passphrase` 存入系统安全存储）、`backup_icloud_status`（macOS iCloud 云盘可用性与备份目录）、`backup_run`、`backup_restore`（按 `provider` 路由 WebDAV / iCloud，可带 `version`）、`backup_auto_tick`、`backup_list_versions`、`backup_get_state`
- 图片：`capture_monitor`、`crop_image_file`、`ocr_image_file`、`detect_qr_in_image_file`、`detect_privacy_regions`、`copy_image_file_to_clipboard`、`save_image_file_to_desktop`
- 扩展能力包：`packs_list`、`pack_install`（流式 zip 校验与原子安装，按清单 `id` 自动路由）、`pack_remove`；与 `detect_privacy_regions` 一致接受可选 `bundled_packs_dir`，解析顺序用户包优先于内置包
- 开发者工具：`dev_inspect_text`、`dev_identifier_cases`

### 4.2 本地持久化数据

- **macOS**：`~/Library/Application Support/com.pinclip.app/`
- **Windows**：`%APPDATA%\com.pinclip.app\`

| 文件 / 目录 | 内容 |
| :--- | :--- |
| `clipboard.db` | SQLite（WAL）：`clipboard_items`（剪贴板条目）与 `translate_history`（翻译历史） |
| `clipboard_images/` | 剪贴板原图与 220px 缩略图 |
| `app_settings.json` | 语言、主题、动效强度、贴图光边、剪贴板隐私与保留策略 |
| `shortcuts.json` | 全局快捷键配置 |
| `plugin_state.json` | 翻译插件排序、启停状态与各插件配置（含 API Key；Unix 权限 0600） |
| `plugins/*.json` | 用户安装的自定义 HTTP 翻译插件 |
| `backup_config.json` | 备份 provider（`webdav` / `icloud`）、WebDAV 地址与凭据、远端目录（iCloud 下为子文件夹）、是否含图片、自动备份开关/间隔/版本保留数与 `save_passphrase`（Unix 权限 0600；口令仅在开启保存时进入系统安全存储） |
| `backup_state.json` | 最近一次备份成功时间、数据指纹、最近尝试与失败信息（Unix 权限 0600，不含密钥） |
| `backup_passphrase.bin` | 仅 Windows：DPAPI 加密后的备份口令密文（macOS 存 Keychain，不落盘） |
| `restore_safety/` | 最近一次备份恢复前的本地安全副本（设置、插件、剪贴板库快照） |
| `packs/<pack_id>/` | 用户手动导入的扩展能力包（如 `packs/privacy-ner/`；通用清单、流式逐文件 SHA256 校验、原子替换） |
| `packs/runtime/` | Windows 运行库缓存（按内容哈希复制的 `onnxruntime-<hash>.dll`，避免加载中的 DLL 占用能力包目录，旧文件下次启动清理） |

`translate_history` 表结构：

```sql
CREATE TABLE translate_history (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    source_text TEXT NOT NULL,
    translated_text TEXT NOT NULL,
    source_lang TEXT,
    target_lang TEXT NOT NULL,
    provider_id TEXT NOT NULL,
    created_at INTEGER NOT NULL
);
CREATE INDEX idx_translate_history_created ON translate_history(created_at DESC, id DESC);
```

### 4.3 跨平台要点

- **macOS**：SwiftUI 承载窗口与设置页，剪贴板面板与截图编辑画布使用 AppKit 保证 120fps；`Translate` / `Settings` / `Pin` / `Editor` 窗口关闭即释放 ViewModel、图片与自有临时 PNG；静态链接 Rust 核心，`otool -L` 仅应出现系统库。
- **Windows**：.NET 10 WPF + Win11 Mica / Acrylic；`Controls/` 内的 `PinHUD` / `PinSegmented` / `PinSkeleton` / `PinScanBeam` 等为纯 C# 自绘控件（`PinHUD` 胶囊圆角按实际渲染高度的一半动态计算，避免 WPF 超大 `CornerRadius` 变形）。
- **本地 OCR**：截图取字、贴图选字、编辑器、精细重扫、图译与隐私打码使用共享核心。优先使用可用的 PP-OCRv5 Mobile 能力包，未找到有效能力包时使用 macOS 的 Apple Vision 或 Windows 的 WinRT。
- **共享约束**：禁止在 Swift / C# 中硬编码双语文案、设计 Token、图标或版本号；新增或修改先改 `shared/`，运行 `python3 shared/gen-resources.py`；动效与视觉遵循 `docs/design-overhaul.md`，新决策追加到其决策记录。

---

## 5. 开发、测试与构建命令

```bash
# 重新生成双端共享资源（0ms 无变更时不写盘）
python3 shared/gen-resources.py
python3 shared/gen-resources.py --check

# Rust 单测 / 严格 Clippy（macOS 需指定部署目标）
MACOSX_DEPLOYMENT_TARGET=13.0 cargo test --workspace
MACOSX_DEPLOYMENT_TARGET=13.0 cargo clippy --workspace --all-targets -- -D warnings

# macOS 增量调试 / 通用二进制 + .dmg 发布构建
./apps/macos/dev-macos.sh
./apps/macos/build-macos.sh --universal --dmg

# Windows 增量调试 / 打包
powershell -ExecutionPolicy Bypass -File apps/windows/dev-windows.ps1
powershell -ExecutionPolicy Bypass -File apps/windows/build-windows.ps1
```

CI（[.github/workflows/build.yml](../.github/workflows/build.yml)）运行共享资源 `--check`、Rust 测试 / Clippy，并分别产出 macOS（arm64 + x86_64）与 Windows 安装包；版本号从 `VERSION` 读取。完整版构建会自动调用 `scripts/prepare_privacy_pack.py`：下载固定版本 AstrLink Guard 与 ONNX Runtime 1.23.0 并校验后内置进安装包，同时在 `dist/` 生成独立能力包 `pinclip-privacy-ner-<version>-<platform>.zip` 随 Release 上传，模型文件不进入 Git；详见 [docs/PRIVACY_PACK.md](./PRIVACY_PACK.md)。

---

## 6. 文档索引

- [docs/design-overhaul.md](./design-overhaul.md) — Vivid Glass 视觉与动效规范、Token 体系与决策记录
- [docs/TRANSLATOR_PLUGIN_SPEC.md](./TRANSLATOR_PLUGIN_SPEC.md) — 自定义翻译插件 JSON Schema (v1)
- [docs/PRIVACY_PACK.md](./PRIVACY_PACK.md) — 隐私识别增强能力包格式、构建、校验与回退策略
- [docs/releases/v0.3.0.md](./releases/v0.3.0.md) — v0.3.0 更新日志
- [shared/README.md](../shared/README.md) — 共享资源结构与生成器说明
- [AGENTS.md](../AGENTS.md) — 工程约束与协作规范
