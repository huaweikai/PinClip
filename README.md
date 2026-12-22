# PinClip

轻量级跨平台（macOS / Windows）一体效率工具：**截图标注与贴图（Pin） + 插件式翻译（含划词 / 截图翻译与翻译历史） + 键盘流剪贴板历史**。

当前主线为原生桌面实现：共享纯 Rust 核心（`pinclip-core` / `pinclip-ffi`）+ 原生客户端（macOS SwiftUI / AppKit、Windows .NET 10 WPF），常驻菜单栏 / 系统托盘，窗口按需唤起、关闭即释放内存。跨平台文案、设计 Token、图标与插件模板统一维护在 `shared/`。`src-tauri/` 与 `src/` 为旧版 Tauri v2 实现，仅作参考。

## 功能速览

- **剪贴板历史**：SQLite WAL 持久化（文本 + 图片）、密码管理器隐私过滤、拼音首字母 / 全拼与 `type:` / `app:` 检索、来源 App 识别、拖出、`⌘E` 编辑后粘贴、快速预览内**开发者离线智能解析与一键转换**（JWT / 时间戳 / JSON / URL / Base64 / 敏感信息脱敏）。
- **截图 / 标注 / 贴图**：冻结屏幕框选、像素放大镜 `Shift` 切 HEX / RGB / HSL 取色、多工具标注（矩形 / 箭头 / 画笔 / 马赛克 / 文字 / 序号气泡 / 聚焦遮罩 / 美化边距）、纯 OCR 提取文字（`O`）与二维码识别（`Q`）、图片贴图与**文本贴图（Text Pin）**及**鼠标穿透（`X`）**。
- **插件式翻译**：划词 / 文本翻译（简洁英文译文自动提供 `camelCase` / `snake_case` 等变量命名胶囊）与截图 OCR 翻译，内置 Google Free / 火山引擎，支持声明式 JSON HTTP 自定义插件（OpenAI、DeepSeek、Ollama、DeepLX 等模板）。
- **翻译历史**：文本翻译自动记录（最近 200 条，同原文 + 目标语言去重并置顶），设置页支持实时搜索、双语全文对照预览、一键复制译文 / 原文、回填重译与单条 / 清空删除。
- **加密备份与同步**：支持 WebDAV 与 macOS iCloud 云盘，可选 AES-256-GCM 加密、口令入系统安全存储（Keychain / DPAPI）、自动定时备份与多历史版本回滚。
- **统一设置**：常规与外观、剪贴板策略、全局快捷键、翻译插件、翻译历史、备份、关于软件。

## 默认全局快捷键

| 功能 | 默认快捷键 |
| :--- | :--- |
| 剪贴板历史（默认进入搜索模式，`↓` 选中最新记录，`Enter` 自动粘贴） | `Alt / Option + V` |
| 划词 / 文本翻译（自动抓取选中文本，不污染剪贴板） | `Alt / Option + T` |
| 截图翻译（框选区域 → 本地 OCR → 图片原位覆盖译文） | `Alt / Option + S` |
| 截图 / 标注 / 马赛克 / 贴图（Pin） | `Alt / Option + A` |

## 本地开发

```bash
# 重新生成双端共享资源（Swift / C# / XAML；内容不变时零写入）
python3 shared/gen-resources.py
python3 shared/gen-resources.py --check

# macOS 增量调试 / 通用（arm64 + x86_64）安装包
./apps/macos/dev-macos.sh
./apps/macos/build-macos.sh --universal --dmg

# Windows 增量调试 / 打包
powershell -ExecutionPolicy Bypass -File apps/windows/dev-windows.ps1
powershell -ExecutionPolicy Bypass -File apps/windows/build-windows.ps1
```

更多架构与实现细节见 [docs/PROJECT_OVERVIEW.md](docs/PROJECT_OVERVIEW.md)，视觉与动效规范见 [docs/design-overhaul.md](docs/design-overhaul.md)。
