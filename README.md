# DevAsset Vault

DevAsset Vault 是一个本地优先的图片素材管理桌面应用。当前运行形态是 Electron，渲染层使用 React + TypeScript + Vite，资产索引使用 SQLite，原始图片保留在用户文件系统中，应用只保存路径和派生缩略图。

## 开发

```bash
npm install
npm run dev
```

`npm run dev` 会启动 Vite 开发服务器和 Electron 窗口。生产构建可以使用：

```bash
npm run build
npm run electron:run
```

浏览器预览只适合检查静态渲染，不提供资产加载和导入能力。完整功能需要通过 Electron 启动。

## 数据位置

- SQLite 索引位于 Electron 的 `userData/dev-asset-vault.sqlite`。
- 缩略图位于 Electron 的 `userData/thumbnails/`。
- 原始图片不会复制到应用数据目录。

## 质量检查

```bash
npm run typecheck
npm run build
npm test
```

当前测试覆盖图片扩展名、标签规范化、评分边界和资产更新输入校验。完整的桌面交互验收需要在 macOS Electron 窗口中执行。
