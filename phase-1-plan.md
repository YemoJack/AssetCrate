# DevAsset Vault 第一阶段计划

## 目标

完成图片资产的可使用闭环，让用户可以添加图片、浏览缩略图、查看详情、搜索、评分、收藏、标记审核状态，并为后续 Electron、SQLite 和 Hono 接入保留清晰边界。

## 交付顺序

1. 建立 React + TypeScript + Vite 工程和基础视觉系统。
2. 实现图片导入，Electron 模式使用主进程文件选择，浏览器模式保留临时适配层。
3. 实现图片缩略图网格、类型筛选、搜索和排序。
4. 实现详情面板，包含预览、规格、评分、收藏、审核状态和备注。
5. 实现选择状态和批量审核操作的交互基础。
6. 建立 `AssetRepository`、`SystemAdapter` 和媒体服务接口，并接入 Electron 主进程与 SQLite。
7. 用 TypeScript 检查和生产构建验证交付物。

## 验收标准

- 可以导入本地 PNG、JPG、JPEG、WebP、GIF 图片。
- 导入后立即显示缩略图、文件名、尺寸和文件大小。
- 搜索、类型筛选、收藏、评分和审核状态能够组合使用。
- 右侧详情面板可以预览当前图片并编辑用户标注。
- 没有选中资产时，界面展示明确的下一步操作。
- Electron 模式由 SQLite 保存元数据和原始文件路径，缩略图作为派生文件保存，不复制原始图片；浏览器模式仅保留当前会话。

## 后续接入点

- `src/domain/assets.ts` 定义跨端资产 DTO 和 Repository 接口。
- `src/adapters/browserAssetRepository.ts` 提供不持久化原文件的浏览器降级实现。
- `electron/main.cjs` 和 `electron/preload.cjs` 负责文件选择、缩略图、SQLite 和安全 IPC。
