# 第五阶段　通用资源类型扩展与内部类型注册表

> **状态**：待实施（交由 Codex 执行）
> **前置**：阶段一至阶段四已完成并验收，历史计划已归档至 [phase-1-to-4-plan.md](./phase-1-to-4-plan.md)。

## 背景与架构目标

当前 AssetCrate 已支持基础图片（`jpg / jpeg / png / webp / gif`）、音频（`wav / mp3 / m4a / aac / aiff / flac / caf`）和 3D 模型（`glb / usdz / obj`），核心解析逻辑集中在 `macos/Sources/AssetCrateCore/AssetMedia.swift` 的枚举与 `switch` 分支中。

本阶段采用 **「高频通用类型原生内置 + 内部协议注册表」** 策略：
1. **零重型外部依赖**：仅使用 macOS 14+ 原生框架（`ImageIO`、`AVFoundation`、`AVKit`、`PDFKit`、`CoreText`、`QuickLookThumbnailing`），保持主包体积轻量与低内存基准。
2. **先做内部插件化（Registry 模式）**：将资源类型识别、校验、缩略图派生和元数据提取抽离为 `AssetTypeHandler` 协议与 `AssetTypeRegistry` 注册表，消除各处对 `AssetMediaKind` 的硬编码分支，为后续「外部插件加载器（`plugin.json` + CLI 子进程）」预留统一接入点。
3. **100% 数据兼容**：沿用现有 `dev-asset-vault.sqlite`、`metadata.json` 旁置元数据及 `mcp/` 查询协议，不破坏既有素材记录，不强制迁移数据库表结构。

## 第一批新增的常用通用类型

| 大类 (`AssetMediaKind`) | 新增扩展名 | MIME 类型 | 缩略图与元数据方案 | 原生预览方案 |
| :--- | :--- | :--- | :--- | :--- |
| **扩展图片 (`image`)** | `heic` / `heif`、`tif` / `tiff`、`bmp`、`ico`、`psd` | `image/heic`、`image/tiff`、`image/bmp`、`image/x-icon`、`image/vnd.adobe.photoshop` | `ImageIO` (`CGImageSource`) 生成缩略图并读取宽高 | 复用现有 `AssetPreview`（支持缩放与棋盘格） |
| **矢量图 (`image`)** | `svg` | `image/svg+xml` | `QuickLookThumbnailing`（或无网络离屏光栅化）生成带透明通道 PNG 缩略图，解析 `viewBox` / `width` / `height` | 复用 `AssetPreview` 或高分位图渲染，保留透明棋盘格 |
| **视频 (`video`)** | `mp4`、`mov`、`m4v` | `video/mp4`、`video/quicktime`、`video/x-m4v` | `AVFoundation`（`AVURLAsset` + `AVAssetImageGenerator`）截取代表帧为缩略图，提取分辨率与 `durationMS` | 新增 `VideoPreview`（`AVKit` 播放/暂停、进度条、静音，关闭自动释放） |
| **文档 (`document`)** | `pdf` | `application/pdf` | `PDFKit`（`PDFDocument`）将首页渲染为白底 PNG 缩略图并记录首页尺寸 | 新增 `PDFPreview`（`PDFView` 原生缩放、滚轮翻页、文本选择） |
| **字体 (`font`)** | `ttf`、`otf`、`ttc`、`woff2` | `font/ttf`、`font/otf`、`font/collection`、`font/woff2` | `CoreText` 离屏绘制字体样张缩略图（如 `Aa 永` + 字体名，不污染系统全局字体表）；不支持直接解码时优雅降级占位图 | 新增 `FontPreview`（支持自定义示例文本、字号滑块与字体族/字重信息） |

---

## 实施里程碑

### M1　内部 `AssetTypeHandler` 注册表重构（`AssetCrateCore`）

- [ ] 扩展 `AssetMediaKind` 枚举，新增 `.video`、`.document`、`.font`（保留 `.image`、`.audio`、`.model` 原值与行为兼容）。
- [ ] 在 `macos/Sources/AssetCrateCore/AssetMedia.swift` 引入 `AssetTypeHandler` 协议与 `AssetTypeRegistry`：
  - 统一描述 `extensions`、`mimeTypes`、`mediaKind`、`producesThumbnail`、`validate(url:mimeType:)` 与 `derive(from:mimeType:thumbnail:)`。
  - 将现有图片、音频、3D 模型迁移为内置 Handler 注册到默认注册表。
- [ ] 清理全库对 `AssetMediaKind` 的硬编码判断：
  - `ManagedImport.swift`（约第 121、299 行）与 `PortableMetadata.swift`（约第 275 行）改为依据 `AssetTypeRegistry.producesThumbnail(for: mime)` 决定是否写出缩略图路径，移除 `== .model` 特判。
  - 保留 `AssetMedia.importTypes` 与 `AssetMedia.formatLabels` 公共接口，内部改为由注册表动态汇总。
- [ ] 在注册表接口层预留动态注册入口（如 `register(_ handler:)`），确保后续外部插件模块无需改动导入/索引主流程。

### M2　新增通用类型的导入、缩略图与重建（`AssetCrateCore`）

- [ ] **扩展光栅图与 SVG**：接入 `heic/heif/tif/tiff/bmp/ico/psd` 与 `svg`；验证透明通道保留、无网络请求（SVG 禁止外链资源加载）及损坏文件拦截。
- [ ] **视频 Handler**：使用 `AVFoundation` 异步/同步安全截取代表帧（如首秒或首帧，处理黑帧回退）、读取自然尺寸（应用 `preferredTransform` 旋转方向）与精确毫秒时长 `durationMS`。
- [ ] **PDF Handler**：使用 `PDFKit` 校验有效 PDF 文档、渲染首页为最大边 400px 缩略图并记录首页宽高；拦截加密或损坏文件时的异常并给出清晰错误提示。
- [ ] **字体 Handler**：使用 `CoreText` (`CTFontManagerCreateFontDescriptorsFromURL`) 校验字体并离屏渲染清晰样张缩略图；对于 `woff2` 等系统未直接支持的封装格式，验证头部魔数（`wOF2`）并安全入库（提供清晰降级缩略图或系统解码路径）。
- [ ] 核对导入入口与交付链：确认文件选择面板、窗口拖拽导入、剪贴板文件/目录导入、SHA-256 去重、`PortableMetadata` 旁置元数据重建以及 `ProjectSync` 工程同步（含 JSON / TypeScript / Swift 清单生成）对新类型全部生效。
- [ ] 在 `macos/Tests/` 补充单元测试：覆盖上述四类新增格式的导入、缩略图生成、宽高/时长提取、损坏文件拒绝、去重以及删库重建恢复。

### M3　原生工作台卡片、检查器与预览（`AssetCrate`）

- [ ] **网格与列表卡片**（`AssetCollection.swift`）：
  - 视频卡片在缩略图元数据中展示分辨率与时长（`durationMS`）；SVG 透明图铺满棋盘格；PDF/字体卡片清晰展示首页或字体样张。
  - 确认 Option（`NSFilePromiseProvider`）与 Option+Shift（兼容文件 URL）拖出所有新类型时，输出文件与托管原文件逐字节一致。
- [ ] **右侧检查器**（`AssetDetails.swift`）：
  - 规格栏按 `mediaKind` 展示对应信息（视频：格式 · 分辨率 · 时长 · 大小；PDF：格式 · 页数 · 大小；字体：格式 · 字体族/样式 · 大小）。
  - 仅对支持的位图/可解码图片启用「复制透明 PNG」，其余类型保留「复制绝对路径 / 在 Finder 中显示 / 导出 / 移到废纸篓」。
- [ ] **原生预览窗口**（`MediaPreview.swift` & `WorkspaceView.swift`）：
  - 更新 `AssetMediaKind.symbol`（如视频 `film`、文档 `doc.richtext`、字体 `textformat`）。
  - `MediaPreview` 按 `mediaKind` 分发到 `AudioPreview`、`VideoPreview`、`PDFPreview`、`FontPreview`、`ModelPreview`；确认关闭预览 sheet 后 `AVPlayer` / `AVAudioPlayer` 立即停止并释放资源。
- [ ] **筛选与检索**（`WorkspaceView.swift`）：
  - 顶部筛选菜单支持按大类（图片 / 视频 / 音频 / 3D 模型 / 文档 / 字体）或具体格式筛选，避免格式增多后列表冗长。

### M4　MCP 兼容与端到端验收（`mcp/` & 打包验证）

- [ ] 检查并更新 `mcp/src/library.ts`、`mcp/src/queries.ts`、`mcp/src/server.ts`：
  - `search_assets` / `get_asset` 支持按大类（`mediaKind`）及新 MIME 组合筛选，正确返回新类型的规格、原图路径与预览图路径。
  - 在 `mcp/test/library.test.mjs` 增加视频、SVG、PDF、字体样本的查询测试。
- [ ] 在临时测试库中完成混合素材端到端验收：
  - 导入并预览 `heic / svg / mp4 / pdf / ttf` 混合样本；
  - 验证工程同步生成的 TypeScript / Swift 清单可通过对应编译器检查；
  - 删除 SQLite 索引与缩略图目录后从托管目录与旁置元数据完整重建。

---

## 验收标准

- [ ] `swift test`（含新增格式导入、缩略图、元数据与重建测试）全部通过。
- [ ] `npm test`（`mcp/` 含新类型查询与筛选测试）全部通过。
- [ ] `./macos/build-app.sh` 构建的签名 `.app` 可正常导入、网格展示、右侧查看规格、空格/双击预览并拖出 `heic / svg / mp4 / pdf / ttf` 等新增格式。
- [ ] 关闭视频/音频预览后无后台残留播放与明显内存泄漏。
- [ ] `AssetMedia.swift` 已完成 `AssetTypeHandler` + `AssetTypeRegistry` 抽象，新增格式均通过注册表接入，主工程无新增第三方重型依赖。

---

## 后续阶段预告（第六阶段方向）

- **外部格式插件系统**：基于本阶段的 `AssetTypeRegistry`，增加 `ExternalPluginHandler` 扫描 `~/Library/Application Support/AssetCrate/Plugins/*/plugin.json`，通过子进程协议支持 `Aseprite / Spine / FBX / Blend / Lottie / Rive` 等领域格式。
- **外观主题与工作台自定义**：提供轻量主题配置与布局偏好。
