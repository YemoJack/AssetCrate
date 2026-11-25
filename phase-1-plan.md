# DevAsset Vault 第一阶段计划

## 目标

完成图片资产的可使用闭环，让用户可以添加图片、浏览缩略图、查看详情、搜索、评分、收藏、标记审核状态，并为后续 Electron、SQLite 和 Hono 接入保留清晰边界。

## 交付顺序

1. 建立 React + TypeScript + Vite 工程和基础视觉系统。
2. 实现图片导入，当前阶段使用浏览器文件选择作为临时适配层。
3. 实现图片缩略图网格、类型筛选、搜索和排序。
4. 实现详情面板，包含预览、规格、评分、收藏、审核状态和备注。
5. 实现选择状态和批量审核操作的交互基础。
6. 预留 `AssetRepository`、`SystemAdapter` 和媒体服务接口，后续替换为 Electron 主进程和 SQLite 实现。
7. 用 TypeScript 检查和生产构建验证交付物。

## 验收标准

- 可以导入本地 PNG、JPG、JPEG、WebP、GIF 图片。
- 导入后立即显示缩略图、文件名、尺寸和文件大小。
- 搜索、类型筛选、收藏、评分和审核状态能够组合使用。
- 右侧详情面板可以预览当前图片并编辑用户标注。
- 没有选中资产时，界面展示明确的下一步操作。
- 导入图片只保存在当前会话内，后续由 Electron + SQLite 提供持久化。

## 后续接入点

- `src/domain/assets.ts` 定义跨端资产 DTO 和 Repository 接口。
- `src/adapters/browserAssetRepository.ts` 提供当前阶段的浏览器实现。
- Electron 主进程将替换文件选择、扫描、缩略图和持久化实现。

