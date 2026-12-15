# PinClip

轻量级跨平台（macOS / Windows）一体效率工具：**截图标注与贴图（Pin） + 插件式翻译（含划词 & 图片覆盖译文） + 键盘流剪贴板历史**。

基于 **Tauri v2 (Rust)** + **React / TypeScript / Tailwind CSS** 构建，常驻系统托盘 / 菜单栏，所有窗口按需唤起以保持极低内存占用。

## 默认全局快捷键

| 功能 | 默认快捷键 |
| :--- | :--- |
| 剪贴板历史（默认进入搜索模式，`↓` 选中最新记录，`Enter` 自动粘贴） | `Alt / Option + V` |
| 划词 / 文本翻译（自动抓取选中文本，不污染剪贴板） | `Alt / Option + T` |
| 截图翻译（框选区域 → 本地 OCR → 图片原位覆盖译文） | `Alt / Option + S` |
| 截图 / 标注 / 马赛克 / 贴图（Pin） | `Alt / Option + A` |

## 本地开发

```bash
npm install
npm run tauri dev
```
