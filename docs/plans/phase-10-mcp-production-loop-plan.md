# 第十阶段　MCP 生产闭环

AssetCrate 0.9.8 已支持桌面端与 MCP 的组合检索、结构化搜索语法、智能视图、多目标工程交付管线以及基于人工审批的元数据/归类批量写入。本阶段补齐 AI 编程工作流的最后两环：向 Agent 暴露完整的版本历史与工程同步状态上下文，并让 Agent 能通过既有的「提案 → 原生 App 审批 → 执行 → 撤销」安全闭环发起新素材入库与托管原件改版，打通「AI 生成/拉取素材 → 提案入库或改版 → 人工审批 → 交付管线转换同步进工程」的完整链路。前置 Agent 审批与交付机制见 [第四阶段计划](phase-1-to-4-plan.md) 和 [第八阶段计划](phase-8-delivery-pipeline-plan.md)。

## 分批交付

| 批次 | 交付内容 | 完成条件 |
| --- | --- | --- |
| 10.1 | MCP 版本历史查询、素材版本字段与工程同步状态汇总 | Agent 可直接查询素材全部版本快照及各交付目标的过期/冲突摘要，无需手工拼接目录路径 |
| 10.2 | Agent 提案导入新素材与提案更新托管原件（审批与撤销闭环） | 所有文件入库与改版均须经原生 App 审批；执行前复核源文件与库内前提，支持受保护的撤销回滚 |

先验收 10.1，再实施和验收 10.2。

## 10.1 MCP 版本上下文与工程交付感知

- **素材响应补充版本字段**。`get_asset`、`search_assets` 与本地 HTTP `/api/assets` 响应补充只读字段 `currentVersion`（当前版本号或 `null`）与 `versionCount`（已登记版本总数），向后兼容既有消费者。
- **新增只读工具 `list_asset_versions`**。
  - 输入：`assetId`。
  - 直接通过只读 SQLite 连接读取 `asset_versions` 与当前版本号，并对每个快照对象执行与 `get_asset` 一致的托管目录路径逃逸校验，返回版本号、来源（`imported`/`baseline`/`file`/`clipboard`/`reread`/`external`/`restored`）、创建时间、SHA-256、文件大小、像素尺寸/时长、`restoredFrom`、只读快照路径（存在且校验合法时）以及该素材的去重版本空间摘要（`totalBytes`、`currentBytes`、`reclaimableBytes`）。
- **新增只读工具 `project_sync_status`**。
  - 输入：`projectId` 与可选 `targetId`（省略时汇总该项目全部已保存交付目标，并可传 `categoryId` 限定范围）。
  - 复用签名包内原生助手的只读预览逻辑，返回每个交付目标的名称、目录、清单格式、转换/过滤摘要，以及 `added`、`updated`、`unchanged`、`conflict`、`removed` 计数与冲突/变更条目概览。目标目录不存在或无法访问时按单项返回状态错误而不中断其他目标汇总。

**验收**

- [x] 验证 `get_asset`、`search_assets` 与 HTTP API 返回准确的 `currentVersion` 和 `versionCount`，兼容不含 `asset_versions` 表的旧索引。
- [x] 验证 `list_asset_versions` 对含多版本及恢复记录的素材返回完整时间线、合法只读快照路径与去重空间摘要，并拦截指向托管目录外的非法路径。
- [x] 验证 `project_sync_status` 在多交付目标（含转换预设与过滤规则）下准确汇总各目标的过期、冲突与未变化计数，且全程保持工程目录只读。

> 10.1 验收记录：已在 `mcp/src/library.ts`、`mcp/src/server.ts` 与 `mcp/test/library.test.mjs` 完成实现与自动化测试。使用调试版 `build/debug/assetcrate-library` 及签名 Release 版 `build/AssetCrate.app/Contents/Helpers/assetcrate-library` 分别运行 `npm --prefix mcp test`，9/9 项测试全部通过（覆盖旧索引兼容、`currentVersion`/`versionCount`、多版本恢复去重空间统计、符号链接逃逸/路径穿越/大小不匹配拦截，以及多交付目标只读汇总与单目标目录缺失错误隔离）。

## 10.2 Agent 提案入库与原件改版闭环

- **安全红线与统一审批流**。
  - Agent 仍**绝不静默向托管库写入、覆盖或删除任何文件**。新增文件类提案统一沿用现有 `assetcrate_agent_batches` 批次状态机（`proposed` → `approved` → `applied` → `undoApproved` → `undone` / `rejected`）与跨进程写锁 `.assetcrate-writer.sqlite`，统一在原生 App「文件 → Agent 提案与撤销…」窗口审批。
- **新增 MCP 工具 `propose_import_assets`**。
  - 输入：本地文件绝对路径列表（`files`，1–50 个常规文件，拒绝符号链接逃逸和托管库内部文件）、可选目标项目/分类 `placement`、可选初始元数据（`tags`、`notes`、`rating`、`favorite`）。
  - 提案阶段在写锁外读取并校验每个源文件的格式（复用内置 `AssetMedia` 注册表）、大小、SHA-256 和 `file_identity`；标注与库内已有素材 SHA-256 重复的项（去重复用并归类，不重复复制文件），保留源文件不动。
  - 执行阶段（`apply_changes`）：在写锁内复核每个源文件仍匹配提案时的 `file_identity` 与 `sha256`（若文件被改动或删除则中止整批），复用托管复制导入管线生成缩略图、初始 `v1` 快照、索引记录与旁置元数据，并记录每个新导入素材的 `assetId` 与初始快照哈希供撤销核对。
- **新增 MCP 工具 `propose_update_original`**。
  - 输入：目标 `assetId`、本地新文件绝对路径 `sourcePath`、可选 `note`。
  - 提案阶段校验目标为托管素材且状态正常（无未确认外部改动）、新文件格式与原件 MIME 兼容（含 `.jpg`/`.jpeg`、`.tif`/`.tiff` 别名）、新文件内容未与其他托管记录重复，并记录目标当前版本号/SHA-256 与新文件的 `file_identity`/SHA-256。
  - 执行阶段（`apply_changes`）：复核目标素材仍处于提案时的版本与哈希、源文件未变，复用第 7 阶段原件更新流程登记为下一版本（如 `v2`），保留素材 ID、路径、标注、项目归属及全部历史快照。
- **原生审批窗口与安全撤销**。
  - 「Agent 提案与撤销…」窗口扩展展示文件提案详情：导入批次展示待入库文件清单、格式/大小、去重提示、目标项目分类及初始标注；改版批次展示目标素材、当前版本与新文件规格对比。
  - 撤销阶段（`undo_changes`，须在原生 App 批准撤销）：
    - 改版提案：校验素材当前版本仍是该批次产生的版本后，通过版本恢复切回变更前版本（保留安全审计记录，不破坏其他历史）。
    - 导入提案：校验新导入素材未被后续修改版本或新增其他项目归属后，将新建托管原件移入系统废纸篓并清理记录；若发生后续人工编辑则冲突回滚并提示原因。

**验收**

- [x] 通过 MCP 发起 `propose_import_assets`（含新文件、SHA-256 重复文件与无效格式拦截），在原生 App 审批后执行 `apply_changes`，核对托管原件、缩略图、`v1` 快照、旁置元数据与项目归属；批准撤销后执行 `undo_changes` 验证安全回滚。
- [x] 通过 MCP 发起 `propose_update_original`，在原生 App 审批前篡改源文件验证 `apply_changes` 冲突中止；重新提案并审批执行后核对新版快照、旧版保留与工程同步联动，再验证撤销恢复至旧版。
- [x] 验证跨进程写锁竞争、未审批拒绝执行、重复执行幂等性以及既有元数据/归类提案回归零退化。

> 10.2 验收记录：已在 `AssetCrateCore`（`AgentChanges.swift`、`ManagedImport.swift`、`OriginalUpdate.swift`、`AssetVersions.swift`、`LibraryDelivery.swift`）、`AssetCrateCLI`（`propose-import`、`propose-update-original`）、原生审批窗口（`AgentReview.swift`）及 `mcp`（`commands.ts`、`server.ts`）完成实现；`LibraryTests.swift` 新增导入提案与原件改版提案全生命周期单元测试，`mcp/test/library.test.mjs` 新增端到端 stdio MCP 闭环测试。

## 阶段验收

- [x] Swift 全量回归测试与 MCP/HTTP 回归测试全部通过，Release 签名包构建及严格签名校验通过。
- [x] 在 macOS 27.2 arm64 完成端到端 AI 工作流演练：Agent 提案导入与改版素材 → 原生 App 审批 → `apply_changes` 提交 → `project_sync_status` 检出过期目标 → `sync_project_assets` 经第 8 阶段管线增量交付到工程目录。

> 阶段验收结果（macOS 27.2 arm64）：Swift 全量回归 56 项执行（54 通过 / 2 项环境跳过 / 0 失败）；`./macos/build-app.sh` 构建 Release 签名包并通过 `codesign --verify --deep --strict --verbose=2`；调试版与签名 Release 版 `assetcrate-library` 下 `npm --prefix mcp test` 均为 10/10 全通过（含端到端导入、改版、`project_sync_status` 过期检出、第 8 阶段 JPEG `@2x` 转换增量交付及安全撤销回滚）。
