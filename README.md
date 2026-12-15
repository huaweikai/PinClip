# PinClip

轻量级跨平台（macOS / Windows）一体效率工具：**截图标注与贴图（Pin） + 插件式翻译 + 键盘流剪贴板历史**。

基于 **Tauri v2 (Rust)** + **React / TypeScript / Tailwind CSS** 构建，常驻系统托盘 / 菜单栏，所有窗口按需唤起以保持极低内存占用。

## 默认全局快捷键

| 功能 | 默认快捷键 |
| :--- | :--- |
| 剪贴板历史（默认进入搜索模式，`↓` 选中最新记录） | `Alt / Option + V` |
| 截图 / 标注 / 马赛克 / 贴图（Pin） | `Alt / Option + A` |
| 插件式翻译（Google 免费 / 火山引擎 TranslateText） | `Alt / Option + T` |

## 本地开发

```bash
npm install
npm run tauri dev
```
