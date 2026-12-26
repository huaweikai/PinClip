# 可选能力包（Capability Packs）：`ocr-ppocr` 与 `privacy-ner`

PinClip 采用 **「Lite 核心壳 + 可选能力包按需扩展」** 架构。应用运行时**不会访问 GitHub 或任何网络服务**，所有扩展能力包均通过本地离线校验与加载：

- **`ocr-ppocr`（PP-OCRv5 Mobile ONNX，Apache-2.0）**：高精度本地中英/数字/代码 OCR，自动接管贴图实况选字、截图翻译与隐私打码的文字识别；未安装或损坏时无缝回退 Apple Vision / Windows WinRT OCR。
- **`privacy-ner`（AstrLink Guard int8 ONNX，Apache-2.0）**：为「隐私打码」（工具栏 / `M`）补充识别姓名、地址与密钥；未安装或损坏时自动回退内置正则与校验规则（手机号、座机、身份证、银行卡、邮箱、护照）。
- 两个能力包在进程内通过 `ort_runtime.rs` 共享同一个 ONNX Runtime 环境与 Windows DLL 防锁缓存，各自独立 90 秒空闲自动卸载释放内存；后续新增其他能力包只需在 `crates/pinclip-core/src/packs.rs` 注册一个 `PackSpec`。

## 1. 分发策略

| 版本 | 能力包来源 |
| :--- | :--- |
| 完整版（macOS `.dmg` / Windows 自包含 `.zip` / `.exe` 安装包） | 构建时内置常用能力包，开箱即用 |
| Lite 版（Windows framework-dependent `.exe` / 未内置包的开发构建） | 用户在设置页「扩展能力包」中手动选择 `pinclip-<pack-id>-<version>-<platform>.zip` 导入 |
| 缺失或损坏 | 自动回退基础能力（如纯规则隐私打码），不阻断主流程 |

模型与第三方运行库**不提交到 Git 主仓库**；由发布构建时下载固定版本并打包进完整安装包，同时产出独立能力包 zip 上传到同一个 GitHub Release，供 Lite 用户按需下载。

## 2. 通用能力包结构与清单

```text
manifest.json                         通用能力包清单
# 以下以 privacy-ner 为例：
model/
  model_int8.onnx                     模型图
  model_int8.onnx_data                int8 权重外置数据
  tokenizer.json                      分词器
  config.json / tokenizer_config.json / labels.json / label_mapping.json
  LICENSE-AstrLink-Guard.txt          Apache-2.0 许可
lib/
  onnxruntime.dll                     Windows x64（onnxruntime 1.23.0）
  libonnxruntime.dylib                macOS universal2（arm64 + x86_64）
```

`manifest.json` 通用字段：

| 字段 | 说明 |
| :--- | :--- |
| `id` | 能力包唯一 ID（如 `privacy-ner`），导入时由清单自动识别目标模块 |
| `version` | 能力包版本（`privacy-ner` 对应 AstrLink Guard `v0.1.3`，即 `0.1.3`） |
| `abi` | 能力包格式版本，当前为 `1` |
| `platform` | `windows-x64`、`macos-universal` 或 `any`（跨平台纯数据包） |
| `kind` | 通用包类型：`inprocess`（进程内动态库+模型）、`tool`（独立工具）、`data`（纯数据/模型） |
| `config` | 模块私有配置对象（`privacy-ner` 包含 `onnxruntime: "1.23.0"` 与 `threshold: 0.8`） |
| `files` | 每个文件的相对路径、字节大小与 SHA256 |

## 3. 构建独立能力包

```bash
# 1) 本地高精度 OCR 能力包（PP-OCRv5 Mobile）
python3 scripts/prepare_ocr_pack.py \
  --platform windows-x64 \
  --out target/privacy-pack/ocr-ppocr-windows-x64 \
  --zip apps/windows/dist/pinclip-ocr-ppocr-<version>-windows-x64.zip

python3 scripts/prepare_ocr_pack.py \
  --platform macos-universal \
  --out target/privacy-pack/ocr-ppocr-macos-universal \
  --zip apps/macos/dist/pinclip-ocr-ppocr-<version>-macos-universal.zip

# 2) 隐私识别增强能力包（AstrLink Guard int8）
python3 scripts/prepare_privacy_pack.py \
  --platform windows-x64 \
  --out target/privacy-pack/privacy-ner-windows-x64 \
  --zip apps/windows/dist/pinclip-privacy-ner-<version>-windows-x64.zip

python3 scripts/prepare_privacy_pack.py \
  --platform macos-universal \
  --out target/privacy-pack/privacy-ner-macos-universal \
  --zip apps/macos/dist/pinclip-privacy-ner-<version>-macos-universal.zip
```

脚本行为：

- 固定拉取 HuggingFace `QuantumNous/astrlink-guard@v0.1.3` 的 `int8` 文件，并按仓库内 `CHECKSUMS.json` 校验大小与 SHA256；拉取 `LICENSE` 一并打包。
- 固定拉取官方 ONNX Runtime `1.23.0`：优先 GitHub Release（Windows zip / macOS universal2 tgz），失败回退 NuGet 包（macOS 用 `lipo` 合并 `osx-x64` 与 `osx-arm64` 为 universal dylib，需在 macOS 上构建）。
- 下载缓存位于 `target/privacy-pack/cache`（已忽略提交），重复构建无需重新下载。
- `apps/windows/build-windows.ps1`（非 `-FrameworkDependent` 完整构建）与 `apps/macos/build-macos.sh` 会自动调用该脚本，将能力包放入应用资源目录，并在 `dist/` 生成独立能力包 zip。
- macOS 构建会在签名 `libonnxruntime.dylib` 之后调用 `--refresh-manifest` 更新内置包的 `manifest.json`（再对 `PinClip.app` 整体签名，不二次重写 dylib），并通过 `--verify-manifest` 确保签名后清单与磁盘文件完全一致。

## 4. 安装位置、校验与内存管理

- **内置包根目录**：Windows `<安装目录>\packs\<id>\`；macOS `PinClip.app/Contents/Resources/Packs/<id>/`。
- **用户导入包根目录**：`<数据目录>/packs/<id>/`（通过 FFI `pack_install` 从 zip 流式安装）。
- **解析顺序**：用户包优先，其次内置包。
- **安全与原子性**：流式读取 zip（避免大包内存峰值与 zip bomb），校验清单 `id` / `abi` / `platform` / `kind` / 私有 `config` / 必需文件、拒绝危险相对路径（绝对路径、`..`、反斜杠、盘符）、忽略 `__MACOSX/`、逐文件流式校验大小与 SHA256；全部写入暂存目录并通过完整目录校验后，才卸载旧运行态并原子替换（失败自动回滚，绝不破坏已有可用包）。
- **Windows 运行库防锁**：加载 `privacy-ner` 时会将 `onnxruntime.dll` 按内容哈希复制到 `<数据目录>/packs/runtime/onnxruntime-<hash>.dll`，避免 DLL 占用导致用户包无法移除或覆盖；旧缓存文件在下次加载时尽力清理。
- **低内存空闲释放**：`privacy-ner` 的 ONNX Session 与分词器在空闲 90 秒后自动卸载释放内存；安装/移除能力包前也会立即卸载。注意 `ORT_ENV` 在单个进程生命周期内仅初始化一次，若未来能力包升级 ONNX Runtime 大版本，需重启应用生效。
- **macOS 静态链接保持纯净**：ONNX Runtime 通过 `ort` `load-dynamic` 按需加载，主程序 `otool -L` 仍仅依赖 Apple 系统库。

## 5. 验证命令

```bash
# 核心单测（含通用 packs 流式安装 / 防破坏 / 移除 / 路径校验 + privacy 规则与 BIO 解码）
cargo test --workspace
cargo clippy --workspace --all-targets -- -D warnings

# 使用真实能力包执行 AstrLink NER 集成测试（环境变量指向包含 privacy-ner 子目录的 packs 根目录）
PINCLIP_PRIVACY_TEST_PACKS_DIR=target/privacy-pack-root cargo test -p pinclip-core ner_pack -- --nocapture
```
