# AssetCrate

AssetCrate 是一款本地图片素材管理桌面应用。它把图片保存在托管库中，将评分、收藏、审核状态、标签和备注保存在本机 SQLite 索引中。

## 当前功能

- **导入**。支持 PNG、JPG、JPEG、WebP、GIF。默认复制入库，也可在导入菜单选择移入库或选择文件夹。把文件或文件夹拖入窗口时会复制入库。相同内容按 SHA-256 去重，改名或更换目录也能识别。
- **整理**。在网格或列表中按文件名、标签和备注搜索，按格式、收藏、审核状态、标签或最低评分筛选。网格支持调节缩略图大小，列表显示尺寸、大小、格式和标签。搜索框和工具栏固定，详情栏可以收起。
- **项目与分类**。通过左侧「项目」新建、归档或恢复项目，在项目内建立可移动的多级分类。打开项目或分类后可直接「从素材库添加」，按未归类、全部、共享素材或标签选择已有图片。也可以把图片拖到侧栏分类，在当前分类导入新图，或一次为多个项目分别选择分类。项目和分类的管理操作可通过侧栏的更多菜单或右键打开。
- **共享素材**。可标记常用素材并在独立的「共享素材」视图中查看。同一张图加入多个项目时共用一份托管原图。详情栏可追加、跳转或解除项目归属，网格与列表显示共享状态和多项目引用数。
- **项目导出**。可导出项目、分类或选中素材，保留「项目名 / 分类 / 子分类 / 文件名」结构。导出整个项目或分类时，可选择是否包含其中引用的共享素材。
- **预览**。详情栏的图片和底部操作区保持可见。双击图片或按空格打开原图预览，左右方向键切换，支持棋盘格、黑白背景、适应窗口、100% 和滚轮缩放。按 Esc 或空格关闭。使用 `⌘ K` 或 `Ctrl K` 聚焦搜索框。
- **使用素材**。导出到项目目录、复制图片或绝对路径、在 Finder 中定位。按住 Option/Alt 拖动卡片，或从卡片的拖出手柄拖动，会创建临时副本供 Finder 或兼容编辑器接收。导出时遇到同名文件会添加编号。
- **批量操作**。用 Shift 连选、⌘/Ctrl 单击多选或从画布空白处拖框。切换视图保留已选项，底部浮动栏提供归类、审核、收藏和导出。按 `⌘ A` 或 `Ctrl A` 选择当前结果，按数字 `1`–`5` 评分。
- **删除**。按 Delete 或从「更多操作」发起删除。确认框会列出受影响的项目，确认后托管文件会移到系统废纸篓。删除旧外链条目时，应用会移除索引和缩略图，保留外部文件。
- **迁移**。旧外链素材仍可浏览。点击侧栏「迁入托管库」可复制可用原图并保留现有标注和素材 ID。缺失的文件可通过详情栏「在 Finder 显示」重新关联，再重试迁移。
- **设置托管库位置**。在顶部「设置」中可直接在 Finder 打开库目录，也可选择新文件夹。应用会先复制和校验已有托管原图，切换索引后再清理已迁移的旧副本及空的应用素材目录。旧位置的其他文件和文件夹会保留。

选择「移入库」时，应用会校验托管副本并保存索引，再尝试移除源文件。系统禁止移除时，托管副本和源文件都会保留，界面会给出提示。

## 开发启动

### macOS 原生版

macOS 桌面版使用 SwiftUI 和 AppKit。构建需要 macOS 14 或更新版本，以及带 Swift 5.10 或更新版本的完整 Xcode。

```bash
./macos/build-app.sh --run
./macos/build-app.sh --archive
swift test --package-path macos
```

构建生成 `macos/.build/AssetCrate.app`。`--archive` 同时生成本机架构的 ZIP，默认使用临时签名供本地运行。可设置 `ASSETCRATE_SIGN_IDENTITY` 选择本机的签名身份。

应用按 AssetCrate、dev-asset-vault、Electron 的顺序查找 Application Support 中的素材索引。用 `⌘O` 打开其他现有索引，`⌘N` 新建素材库，`⌘R` 重读，`⌘,` 打开素材库设置。项目管理、详情编辑、导出、旧外链迁入和托管库搬迁可以在原生版内执行。普通拖拽用于侧栏归类，按住 Option 拖拽可向 Finder 等支持文件承诺的应用交付原图副本。向 Godot 等只接收文件地址的编辑器拖出时，按住 Option + Shift 生成短期副本。

首次用原生版写入素材库前，请完全退出使用同一索引的旧版 Electron。两套实现共享写入锁，原生写入采用 SQLite WAL。Electron 重新启动时会先完成 SQLite 检查点，再读取索引。本地 HTTP API 继续由 Electron 提供。

在具有辅助功能权限的图形会话中，运行 `./macos/benchmark.sh 1` 或 `./macos/benchmark.sh 2` 可用签名后的生产应用生成四组 `phys_footprint` 样本。使用 `ASSETCRATE_BENCH_COMPACT=1` 对齐两个倍率的测试窗口。若当前显示器支持 HiDPI 模式，可用 `ASSETCRATE_BENCH_TEMPORARY_MODE=1` 在采样进程内临时切换。

### Electron 版

```bash
npm install
npm run dev
```

使用 `npm run electron:run` 构建并启动生产版 Electron。浏览器预览可查看界面，完整的文件操作在 Electron 中运行。

`npm run dev` 会在 Electron 主进程或预加载脚本有改动时自动重启桌面窗口。

## 数据位置

| 位置 | 内容 |
| --- | --- |
| `userData/dev-asset-vault.sqlite` | 素材索引和标注 |
| `userData/config.json` | 首次启动时可读取托管库绝对路径 `vaultPath`，默认为 `userData/vault`。之后由应用同步索引中记录的位置 |
| `<vaultPath>/assets/<assetId>/<filename>` | 托管原图 |
| `userData/thumbnails/` | PNG 缩略图 |
| `userData/drag-cache/` | Electron 版拖出时生成的临时副本 |

原生版沿用原有 SQLite 文件和托管目录。关闭应用后备份素材库时，保留数据库、配置、托管原图与缩略图。更改库位置时，请在设置中选择新文件夹，确保其 `assets` 子目录为空或尚未创建。

## 本地素材 API

Hono 与 Electron IPC 共用资产服务。API 默认监听 `127.0.0.1:4317`，通过 `DEV_ASSET_VAULT_API_PORT` 可修改端口。现有路由继续可用。

```text
GET    /api/health
GET    /api/assets?q=森林&status=approved&favorite=true&minRating=4
GET    /api/assets/:id
PATCH  /api/assets/:id
DELETE /api/assets/:id
```

`source` 返回索引中的当前路径，`fileStatus` 表示原图是否可用，`originalSourcePath` 记录导入来源。通过 API 删除托管素材也会将原图移入废纸篓。后续阶段见 [阶段性计划](phase-1-plan.md)。

## 代码入口

- [资产服务](electron/asset-service.cjs) 管理 SQLite、托管导入、迁移、查询和导出。
- [文件工具](electron/fs-utils.cjs) 负责 SHA-256、安全复制、跨卷移动和错误映射。
- [Electron 主进程](electron/main.cjs) 管理窗口、IPC、Finder、剪贴板和拖出文件。
- [工作台](src/ui/App.tsx) 连接素材列表、详情栏和快速预览。

## 质量检查

```bash
npm run typecheck
npm run build
npm test
```
