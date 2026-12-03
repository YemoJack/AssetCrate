# AssetCrate

AssetCrate 是一款面向开发者的 macOS 素材管理应用。图片、视频、音频、PDF、字体和 3D 模型保存在本机托管库中，可按项目整理、检索和交付到工程目录。

当前版本为 **0.10.3**，已在 macOS 27.2 arm64 上验证日常素材管理和工程交付流程。

## 桌面工作台

- **布局**。采用 macOS 原生统一工具栏三栏布局。左栏顶部工具栏提供侧栏切换、「添加」和「设置」，下方显示 Logo 与当前项目名（全库视图显示 AssetCrate），点击可打开素材库操作。中栏工具栏左侧为当前范围、计数与一体化搜索胶囊（含语法速查），右侧对齐画布边缘提供筛选与视图/缩放胶囊（支持网格、瀑布流与列表三种视图及缩略图列宽缩放），最右上角为详情栏开关；有搜索词或筛选条件时在工具栏下方滑出轻量条件条。两侧栏可独立收放（`⌃⌘S` / `⌥⌘I`，`⌃⌥⌘S` 一键专注浏览），素材卡片随布局平滑移动和缩放；多选素材时右侧自动切换为多选汇总检查器（支持批量评分、收藏、标签、归类与导出），收起详情栏时自动恢复底边快捷批量栏。顶部菜单栏「显示」「素材」同步覆盖工具栏全部常用命令。
- **导入**。工具栏的「添加」、空素材区的「导入素材」和「文件」菜单都提供复制导入、从剪贴板导入和移入托管库。用 `⌘⇧V` 可把图片或已复制的文件和文件夹导入当前位置。支持 PNG、JPEG、WebP、GIF、HEIC/HEIF、TIFF、BMP、ICO、PSD、SVG，WAV、MP3、M4A、AAC、AIFF、FLAC、CAF、Ogg 音频（Vorbis 和 Opus，扩展名为 `.ogg`、`.oga` 或 `.opus`），MP4、MOV、M4V，PDF，TTF、OTF、TTC，以及 GLB、USDZ、OBJ。导入按 SHA-256 去重。移入库时会先校验托管副本并保存索引，再尝试将源文件移到废纸篓。处理期间可在侧栏或「文件 → 取消素材处理」取消，已提交的素材会保留。
- **整理与筛选**。可按文件名、标签、备注和 PNG 生图参数搜索，也支持结构化搜索语法（如 `tag:UI`、`-tag:draft`、`format:png`、`kind:image`、`rating:>=4`、`is:favorite`、`has:versions`、`versions:>=2`、`width:>=1024`、`size:>5mb`、`unassigned:true`、`prompt:`、`model:` 和 `-排除词`），搜索框旁提供语法速查弹窗。搜索框中的筛选菜单支持媒体大类、具体格式、收藏、标签和最低评分，已选条件会列在搜索词下方，可逐项移除，也可一键将当前搜索词与筛选条件保存为左侧栏的「智能视图」（实时显示动态匹配数量，并镜像至 `.assetcrate-projects.json` 以支持重建索引恢复）。详情栏点标签旁的「＋」可查看最近使用的标签、搜索已有标签或输入新标签，也可用逗号分隔并回车添加多个标签。点标签旁的「×」逐个移除，备注在离开输入框时自动保存有改动的内容。已有 PNG 可用「文件 → 索引已有 PNG 的生图参数」补录。用 `⌘K` 聚焦搜索，`⌘A` 选中当前结果，按 `1`–`5` 评分。
- **项目与分类**。可新建项目并建立可移动的多级分类。归档项目从侧栏移入「设置 → 归档项目」，可恢复或删除。删除归档项目时，独有素材移入废纸篓，其他项目仍在使用的素材及其归属会保留。删除活跃项目会将素材留在库中。同一素材可加入多个项目，各项目独立选择分类并共用托管原文件。详情栏可搜索并勾选项目或分类，点击归属卡片可跳到对应位置。也可通过拖拽归类或用底部操作栏批量整理。
- **预览**。在「设置 → 格式设置」为每个媒体大类配置空格快看和双击打开的默认方式。单独添加的格式例外优先，空格和双击可以各自沿用大类默认。大类选用内置规则时，PDF、PSD、多页 TIFF 和 USDZ 默认用 Quick Look 快看，PDF 默认双击交给 macOS「预览」。点击详情缩略图沿用双击设置，`⌘↩` 直接用系统默认应用打开所选原件。应用内图片预览支持适窗、100% 缩放、放大后拖动平移和方向键切换。棋盘格默认用于带透明像素的图片，图片预览也可手动选背景。音频和视频支持播放、暂停和定位，视频还可静音。字体支持自定义样张与字号。应用内 3D 模型可旋转和缩放，GLB 需内嵌资源，OBJ 支持单文件几何体预览。
- **使用素材**。右键点击素材卡片或列表行，可重命名、复制文件、复制绝对路径、在 Finder 中显示、导出、用默认应用打开或删除素材。详情栏文件名旁的铅笔也可重命名。托管素材会同步更新文件名和库索引，旧外链的名称保存在索引中。详情栏的按钮栏提供打开、复制、导出、访达定位等操作。「更多」可向下展开，可在「设置 → 详情栏」按住按钮名称拖动排序。复制文件后，可在 Finder 的目标文件夹中按 `⌘V` 粘贴。支持的图片可通过右键菜单「复制为 PNG」复制图像数据。拖到侧栏可以归类。
- **更新原件**。托管素材右键菜单和「版本」窗口均提供「更新原件」，可选文件或使用剪贴板中的单个文件或图片。更新保留原件格式、素材 ID、路径、标注及项目归属。点击详情栏的「版本」打开版本历史窗口，可预览只读快照、对图片进行并排或滑块对比、查看快照去重占用、按保留数量或天数清理历史、恢复旧版和移除历史记录。外部应用保存后，内容通过校验会自动登记为新版，也可在「更新原件」中选择「重新读取原件」。
- **删除与迁移**。删除素材时会显示受影响的项目，托管原件会移到系统废纸篓，版本历史随素材移除。旧外链素材可在详情栏重新关联，或通过「设置 → 素材库 → 迁入旧外链」复制入库并保留 ID 和标注。
- **设置与外观**。从左栏顶部齿轮按钮、素材库菜单或按 `⌘,` 打开原生 macOS 顶栏标签页设置窗口（自动联动窗口标题并记忆上次打开的面板），顶部可切换「通用」「素材库」「详情栏」「格式设置」和「归档项目」。「通用」页提供外观显示模式（跟随系统、浅色和深色，切换立即作用于所有窗口并持久保留）及当前版本与构建号；「素材库」页可搬迁托管库（复制校验、切换索引后清理旧副本），也可查看全库版本历史去重占用并按策略批量清理历史版本。界面全面采用语义色与系统无障碍适配（响应增强对比度、降低透明度与减弱动态效果）。

GLB、USDZ 和 OBJ 会生成模型缩略图，打开素材库或按 `⌘R` 重读时会在后台补齐已入库的模型缩略图。受密码保护的 PDF 在详情栏显示锁定提示，解锁由系统阅读器处理。超出本地静态渲染范围的 SVG 或缺少兼容解码器的视频会显示占位状态，仍可管理和交付原件。PSD 在素材库内使用合成图，TTC 预览首个字体面。第五阶段已在 macOS 27.2 arm64 完成验收。较早版本的兼容验证暂缓。阶段验收见 [第五阶段计划](docs/plans/phase-5-asset-types-plan.md)。

## 开发启动

macOS 桌面版使用 SwiftUI 和 AppKit。构建需要 macOS 14 或更新版本，以及带 Swift 5.10 或更新版本的完整 Xcode。

```bash
./macos/build-app.sh --run
./macos/build-app.sh --archive
```

Swift 构建缓存和打包产物位于项目根目录的 `build/`。构建生成 `build/AssetCrate.app`。`--archive` 同时生成本机架构的本地签名 ZIP。用 `ASSETCRATE_SIGN_IDENTITY` 选择本机的签名身份。

应用按 AssetCrate、dev-asset-vault、Electron 的顺序查找 Application Support 中的索引，兼容旧版素材库。用 `⌘O` 打开其他索引，`⌘N` 新建素材库，`⌘R` 重读，`⌘,` 打开设置。

## 工程同步与灾难恢复

在项目或分类的右键菜单选择「同步素材到工程…」。同步整个项目，或所选分类及其子分类中的素材。同一项目或分类可保存多个具名交付目标（例如分别面向 Unity、Godot、Xcode 或 Web 工程），每个目标可独立配置目录、资源清单格式（JSON、TypeScript、Swift）、过滤规则（排除或必含标签、媒体大类、扩展名黑白名单、仅收藏与最低评分）、目录布局（含项目目录、仅分类目录或扁平输出）、文件名规范（原样保留、`kebab-case`、`snake_case` 或 `lower-ascii`）以及图片交付转换（转 PNG、JPEG、HEIC、AVIF，设置压缩质量、最大边限制与仅缩小、生成 `@2x`/`@1x` 或 `@3x`/`@2x`/`@1x` 多倍图，并剥离 EXIF、GPS 与 PNG AI 生图参数；提供 Web、Apple/Xcode 与游戏引擎快捷预设）。非图片素材、多帧动图与保持原格式的 SVG/WebP/PSD 透传原件。选择项目时，右侧概览会列出该项目已保存的交付目标，点击可直接打开同步预览。

预览会列出新增、更新、未变化、冲突和已移出范围的素材，以及已知的工程版本号、库内版本号、交付方式和输出尺寸。工程同步使用已确认的托管快照，增量同步沿用已交付素材的相对路径；仅在新建交付、切换布局/命名或输出格式导致扩展名变化，或重置同步记录后按新规则规划路径。源快照与转换规则均未变化且工程文件一致时跳过重复编码。工程文件内容与上次交付一致时可安全更新，与当前预期产物一致时直接复用。工程里的本地修改和同名异内容文件默认跳过，可在预览中逐项或批量勾选后确认覆盖。结果页可直接重新预览。

已移出范围或被当前过滤规则排除的文件留在工程中，新清单只收录当前范围内已核验的文件。工程文件已缺失时，同步会清理该素材的交付记录并释放路径。也可在预览中选择「清理已移出记录…」，保留工程文件和现有清单。「重置该目录同步记录」会用当前项目、分类与命名路径规则重新规划下次同步。删除交付目标配置绝不会删除工程目录中的已有文件。交付目标和交付记录保存在素材库 SQLite 索引内。从托管目录重建索引后，增量同步按初次规则重新建立记录。

| 位置 | 内容 |
| --- | --- |
| `userData/dev-asset-vault.sqlite` | SQLite 索引、关联、标注和 Agent 批次日志 |
| `userData/config.json` | 老库的托管库位置，默认路径为 `userData/vault` |
| `<vaultPath>/assets/<assetId>/<filename>` | 托管原文件 |
| `<vaultPath>/assets/<assetId>/metadata.json` | 版本化标注、来源和项目归属 |
| `<vaultPath>/assets/<assetId>/versions/` | 版本清单和按 SHA-256 保存的只读快照 |
| `<vaultPath>/.assetcrate-projects.json` | 项目与分类树 |
| `userData/thumbnails/` | 图片缩略图和音频波形 |

已有素材库可用「文件 → 刷新托管素材旁置元数据」检查并补齐旁置文件。索引丢失时，选择「文件 → 从托管素材重建索引…」，再选托管库和新的索引位置。应用会重新校验文件、恢复版本历史、标注和项目归属并生成缩略图，报告缺失或损坏的快照。工作文件存在未确认的修改时，应用保留磁盘内容并标记待确认。旧 SQLite WAL 等残留文件会以独立的备份名称保留。完整备份可保留索引、托管目录和缩略图，旁置恢复覆盖托管文件和已镜像的元数据。

## MCP 接入

独立 MCP 服务需要 Node.js 24 或更新版本，客户端按需启动它来查询现有素材库。原生 App 打开时，可以使用 MCP 或 HTTP 查询相同的 SQLite WAL 索引。

```bash
npm --prefix mcp ci
npm --prefix mcp run build
```

在 Codex 的 `config.toml` 中，使用 `command -v node` 查到的路径以及构建产物的绝对路径。可选的 `ASSETCRATE_INDEX` 指向自定义索引，省略时将自动查找上述三个 profile。

```toml
[mcp_servers.assetcrate]
command = "/absolute/path/to/node"
args = ["/absolute/path/to/DevAssetVault/mcp/dist/index.js"]

[mcp_servers.assetcrate.env]
ASSETCRATE_INDEX = "/absolute/path/to/dev-asset-vault.sqlite"
```

先用 `list_projects`、`list_categories`、`list_sync_targets` 和 `list_smart_views` 取得项目、分类、已保存交付目标或智能视图，再用 `search_assets` 组合筛选（`query` 同样支持与桌面端一致的结构化搜索语法）。可叠加媒体大类 `mediaKind`（`image`、`audio`、`model`、`video`、`document`、`font`）、扩展名 `format` 和 `mimeType`。项目分类默认包含子分类，多个标签需要全部匹配。素材结果包含媒体大类、当前版本号与版本总数（`currentVersion`/`versionCount`）以及可用的原文件和预览路径，`find_duplicates` 按索引中已有的 SHA-256 分组。用 `list_asset_versions` 查询托管素材的完整版本时间线、已校验的只读快照路径与去重空间摘要；用 `project_sync_status` 只读汇总项目下全部或指定交付目标的新增、更新、冲突与移出状态。用 `sync_project_assets` 将项目或分类范围内的素材交付到指定的本地工程目录。

调用 `sync_project_assets` 时可传 `targetId` 复用已保存目标的目录与规则，或传 `destination` 并按需叠加内联 `filters`、`layout`、`naming` 和 `transform`（图片格式、质量、最大边、多倍图与剥离元数据）。传 `mode: "preview"` 查看差异，传 `mode: "incremental"` 执行增量同步并默认跳过冲突；省略 `mode` 时沿用原有复制和编号避让行为。签名包内的原生助手也接受相同请求，把 JSON 写入 `assetcrate-library sync <索引路径>` 的标准输入即可。

写入和同步使用签名 App 包内的 `Contents/Helpers/assetcrate-library`，也可用 `ASSETCRATE_LIBRARY_CLI` 指定它的绝对路径。Agent 写入流程如下。

1. 调用 `propose_changes`（元数据与归类）、`propose_import_assets`（导入 1–50 个本地文件并按 SHA-256 去重）或 `propose_update_original`（以兼容格式的新文件改版托管原件并登记下一版本）生成提案批次，返回素材、项目和逐项变更/规格对比。
2. 在原生 App 打开「文件 → Agent 提案与撤销…」，核对变更、文件清单或规格对比并批准。
3. 调用 `apply_changes` 提交整批变更。若要撤销，在同一窗口批准撤销后调用 `undo_changes`（改版提案通过版本恢复切回旧版并保留历史；导入提案核对未被后续编辑后将新建托管原件移入废纸篓）。

提交和撤销在跨进程写锁内核对变更前提与源文件指纹。字段、版本、源文件或项目范围发生冲突时，整批写入回滚。

## 本地 HTTP API

独立 API 默认监听 `127.0.0.1:4317`。可用 `ASSETCRATE_API_PORT` 或原有的 `DEV_ASSET_VAULT_API_PORT` 改端口。

```bash
export ASSETCRATE_API_TOKEN="$(openssl rand -hex 32)"
npm --prefix mcp run api
```

每个请求都需要 `Authorization: Bearer <token>`。查询沿用原先的 `/api/health`、`/api/assets`、`/api/assets/:id`，列表仍返回 `assets`、`total`、`limit` 和 `offset`。查询支持 `q`、`status`、`favorite`、`minRating`、`projectId`、`categoryId`、`includeSubcategories`、`mediaKind`、`format`、`mimeType` 和可重复的 `tag`。使用 `filePath` 或 `previewPath` 获取可用的本地路径。

从旧 HTTP 写入工作流迁移时，`PATCH /api/assets/:id` 的标注请求会返回 `202` 和批次 ID。原生 App 审批后，按响应的 `Location` 向 `POST /api/changes/:id/apply` 提交。撤销在原生 App 审批后向 `POST /api/changes/:id/undo` 提交。旧 `DELETE` 调用收到 `405`，删除工作流由原生 App 的废纸篓确认处理。

## 质量检查

```bash
swift test --package-path macos --scratch-path build
swift build --package-path macos --scratch-path build --product assetcrate-library
ASSETCRATE_LIBRARY_CLI="$PWD/build/debug/assetcrate-library" npm --prefix mcp test
```

在具有辅助功能权限的图形会话中运行 `./macos/benchmark.sh 1` 或 `./macos/benchmark.sh 2`，可采样签名包的启动和物理内存。使用 `ASSETCRATE_BENCH_COMPACT=1` 对齐测试窗口。显示器支持 HiDPI 时，可用 `ASSETCRATE_BENCH_TEMPORARY_MODE=1` 临时切换倍率。历史验收记录见 [阶段性计划（阶段 1–4）](docs/plans/phase-1-to-4-plan.md) 和 [第五阶段计划](docs/plans/phase-5-asset-types-plan.md)。素材更新、工程同步、版本管理、交付管线、智能视图与 MCP 生产闭环的验收记录见 [第六阶段：素材更新与工程增量同步](docs/plans/phase-6-asset-updates-and-sync-plan.md)、[第七阶段：托管素材版本管理](docs/plans/phase-7-asset-versioning-plan.md)、[第八阶段：工程交付管线升级](docs/plans/phase-8-delivery-pipeline-plan.md)、[第九阶段：版本对比、空间治理与智能视图](docs/plans/phase-9-versions-and-smart-views-plan.md) 和 [第十阶段：MCP 生产闭环](docs/plans/phase-10-mcp-production-loop-plan.md)，桌面端原生 UI 升级见 [第十一阶段：macOS 原生界面与设计系统升级](docs/plans/phase-11-ui-design-plan.md)。
