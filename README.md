# DevAsset Vault

DevAsset Vault 是一个本地优先的图片素材管理桌面应用。当前运行形态是 Electron，渲染层使用 React、TypeScript 和 Vite，资产索引使用 SQLite，原始图片保留在用户文件系统中，应用只保存路径和派生缩略图。

## 当前完成情况

### 素材管理

- 支持导入 PNG、JPG、JPEG、WebP 和 GIF 图片。
- 自动生成缩略图，展示文件名、尺寸、文件大小和文件类型。
- 提供网格视图和列表视图。
- 支持按文件名、备注和标签搜索。
- 支持图片类型、收藏状态、审核状态和最低评分筛选。
- 支持按最近导入、名称、评分和文件大小排序。
- 支持编辑评分、收藏、审核状态、标签和备注。
- 支持多选、批量审核、批量收藏和批量移除。
- 支持在 Finder 中定位原始文件。
- 支持 `⌘ K` / `Ctrl K` 聚焦搜索框。

### 本地持久化

- SQLite 保存资产元数据和原始文件路径。
- 缩略图保存为应用数据目录中的派生文件。
- 原始图片不会复制到应用数据目录。
- 重复路径导入会被跳过。
- 导入结果会反馈成功、跳过和失败数量。
- SQLite 写入失败时会进行恢复处理。

### 本地素材 API

Electron 启动后会在 `127.0.0.1:4317` 启动 Hono API。可以通过 `DEV_ASSET_VAULT_API_PORT` 修改端口。服务只监听本机回环地址。

当前接口如下：

```text
GET    /api/health
GET    /api/assets?q=森林&status=approved&favorite=true&minRating=4
GET    /api/assets/:id
PATCH  /api/assets/:id
DELETE /api/assets/:id
```

Hono API 已有路由测试。MCP 素材工具还没有接入，后续会通过统一服务层复用这些能力。

## 技术结构

```text
React UI
  └─ Electron Preload / IPC
       └─ SQLite + 文件系统

本地 Agent 客户端
  └─ MCP 工具（计划中）
       └─ Hono API
            └─ 同一套资产服务层
```

主要入口如下：

- `src/domain/assets.ts` 定义资产 DTO 和仓储接口。
- `src/ui/App.tsx` 提供素材库界面和交互。
- `electron/main.cjs` 负责 Electron 生命周期、SQLite、缩略图和 IPC。
- `electron/preload.cjs` 暴露受限的渲染层接口。
- `electron/api.cjs` 提供本地 Hono API。
- `electron/asset-utils.cjs` 负责图片类型、标签和更新输入规范化。
- `test/` 保存输入处理和 API 路由测试。

## 开发启动

```bash
npm install
npm run dev
```

`npm run dev` 会启动 Vite 开发服务器和 Electron 窗口。生产构建可以使用：

```bash
npm run build
npm run electron:run
```

浏览器预览只适合检查静态渲染，不提供素材加载和导入能力。完整功能需要通过 Electron 启动。

## 数据位置

- SQLite 索引位于 Electron 的 `userData/dev-asset-vault.sqlite`。
- 缩略图位于 Electron 的 `userData/thumbnails/`。
- 原始图片保留在原始文件路径中。

## 质量检查

```bash
npm run typecheck
npm run build
npm test
```

当前自动化检查覆盖图片扩展名、标签规范化、评分边界、资产更新输入和 Hono API 路由。完整的桌面交互验收需要在 macOS Electron 窗口中执行。

## 后续计划

下一阶段优先完成以下内容：

1. 抽取独立的资产服务层，让 Electron IPC 和 Hono API 共用业务逻辑。
2. 将 API 统一到 `/api/v1`，并改用 SQLite 查询和分页。
3. 增加缩略图 API。
4. 增加 MCP 只读素材工具。
5. 增加素材更新和批量操作工具。
