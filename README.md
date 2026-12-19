# PinClip

轻量级跨平台（macOS / Windows）一体效率工具：**截图标注与贴图（Pin） + 插件式翻译（含划词 / 截图翻译与翻译历史） + 键盘流剪贴板历史**。

当前主线为原生桌面实现：共享纯 Rust 核心（`pinclip-core` / `pinclip-ffi`）+ 原生客户端（macOS SwiftUI / AppKit、Windows .NET 10 WPF），常驻菜单栏 / 系统托盘，窗口按需唤起、关闭即释放内存。跨平台文案、设计 Token、图标与插件模板统一维护在 `shared/`。`src-tauri/` 与 `src/` 为旧版 Tauri v2 实现，仅作参考。

## 功能速览

- **剪贴板历史**：SQLite WAL 持久化（文本 + 图片）、密码管理器隐私过滤、分类筛选、快速预览、秒贴与置顶。
- **截图 / 标注 / 贴图**：冻结屏幕框选、多工具标注（矩形 / 箭头 / 画笔 / 马赛克 / 文字）、置顶贴图（Pin）与本地 OCR 选字。
- **插件式翻译**：划词 / 文本翻译与截图 OCR 翻译，内置 Google Free / 火山引擎，支持声明式 JSON HTTP 自定义插件（OpenAI、DeepSeek、Ollama、DeepLX 等模板）。
- **翻译历史**：文本翻译自动记录（最近 200 条，同原文 + 目标语言去重并置顶），设置页实时刷新，可一键复制译文 / 原文、回填原文重新翻译、单条删除或清空。
- **统一设置**：常规与外观、剪贴板策略、全局快捷键、翻译插件、翻译历史、关于软件。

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
