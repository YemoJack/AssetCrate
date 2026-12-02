# 第十一阶段　macOS 原生界面与设计系统升级

AssetCrate 0.9.9 已完成前十个阶段的全部核心能力闭环（托管素材库、多模态预览、版本历史与对比、工程多目标交付管线、结构化搜索与智能视图、MCP 生产闭环）。本阶段基于 Apple Human Interface Guidelines（含 macOS 26/27 Liquid Glass 与桌面交互规范）对桌面端 UI 进行系统性升级：在不改变既有核心交互链路与 AppKit `NSCollectionView` 高性能画布架构的前提下，将界面壳层从手绘无标题栏模式迁移至 **macOS 标准原生统一工具栏（`.unified`）**，收口语义色与排版体系，补齐无障碍基线与菜单栏命令，并完善多选检查器与设置窗口原生体验。前置阶段记录见 [第九阶段计划](phase-9-versions-and-smart-views-plan.md) 和 [第十阶段计划](phase-10-mcp-production-loop-plan.md)。

## 已确认的设计原则

- **原生统一工具栏（标准 `.unified`）**：采用系统标准窗口标题栏与统一工具栏（双行主标题 + 副标题），自然获得 macOS 27 Liquid Glass 浮层、Scroll Edge Effect、窗口拖拽区、窄窗溢出管理与全屏过渡，不再手绘标题栏拖拽条与红绿灯硬编码避让。
- **保留应用级深浅色切换**：保留「跟随系统 / 浅色 / 深色」三态偏好（默认跟随系统），底层全面切换为 macOS 动态语义色与系统材质，确保切换外观时工具栏、侧栏、画布、检查器与全部弹窗同步生效。
- **网格卡片保持纯图极简**：网格模式未悬停/未选中时维持纯图画廊观感，不叠加额外静态角标，仅保留既有极简收藏/多项目指示与悬停/选中信息浮层。
- **性能与无退化红线**：保留现有 `NSSplitViewController` 三栏架构、`NSCollectionView` + `NSDiffableDataSource` 渲染与框选、Quick Look 挂载、`accessibilityReduceMotion` 适配及低内存占用的既有工程优势。

## 分批交付

| 批次 | 交付内容 | 完成条件 |
| --- | --- | --- |
| 11.1 | 原生统一工具栏、窗口壳层与菜单栏命令补全 | 去除 `.hiddenTitleBar` 手绘顶栏与硬编码避让；工具栏接入原生标题菜单、搜索与条件条；「显示」「素材」菜单栏覆盖全部工具栏及高频操作 |
| 11.2 | 语义色、排版令牌与无障碍基线收口 | 建立统一 `DesignTokens`，替换硬编码 RGB 背景与零散小数点字号；支持窗口失焦态、增强对比度与降低透明度；全部控件满足 macOS 最小尺寸/字号与 VoiceOver 标签要求 |
| 11.3 | 多选汇总检查器、侧栏与弹窗一致性打磨 | 多选时右侧显示批量汇总检查器（而非仅显示首项）；修复侧栏键盘可达性与分组规范；统一详情栏与核心 Sheet 的层级、间距与主操作样式 |
| 11.4 | 设置窗口原生重构与全场景视觉验收 | 设置窗口迁移为标准 macOS 顶栏 `TabView`（联动窗口标题并记忆上次面板，保留深浅色切换）；完成浅色/深色/高对比度/减弱透明度/窄窗与签名包全量回归 |

先验收 11.1，再依次实施和验收 11.2、11.3、11.4。

---

## 11.1 原生统一工具栏、窗口壳层与菜单栏命令补全

- **窗口壳层与三栏容器升级（`AssetCrateApp.swift`、`WorkspaceView.swift`）**
  - 主窗口移除 `.windowStyle(.hiddenTitleBar)`，启用标准 `.windowToolbarStyle(.unified)`；删除手动 `WindowDragRegion`、`windowDragPadding` 与 `.padding(.leading, showsSidebar ? 16 : 82)` 硬编码避让。
  - 将 `WorkspaceSplitContainer` 与系统工具栏分割线对齐（`NSSplitViewItem` 侧栏项采用标准 `.sidebar` 行为与系统工具栏追踪分割线），确保侧栏和检查器展开/收起、窗口全屏切换时按钮位置恒定。
  - 画布 `NSCollectionView` 内容区向上延伸至工具栏下方（`automaticallyAdjustsContentInsets` / 安全区适配），使缩略图滚动至顶栏下方时自动触发 macOS 原生 Scroll Edge Effect。
- **标准 `.unified` 工具栏布局**
  - **Leading（侧栏与位置）**：系统侧栏展开/收起按钮（`sidebar.leading`）固定在红绿灯右侧；当前视图主标题通过 `.navigationTitle(scopeTitle)` 展示（全库视图显示当前素材库目录名或「全部素材」，避免用应用名 `"AssetCrate"` 作为窗口标题），副标题通过 `.navigationSubtitle(...)` 展示数量（如 `128 项素材` 或 `12 / 128 项`）。
  - **标题下拉菜单（`.toolbarTitleMenu`）**：承接原左上角 Logo 点击弹窗中的素材库操作——「打开其他索引…」「新建素材库…」「在 Finder 中打开托管库」「重新读取素材库」，获得系统原生下拉提示箭头。
  - **Trailing（操作与搜索）**：
    - 逻辑分组 1：添加菜单（`+`，导入/从库添加/新建项目）、显示方式与缩略图缩放 Popover（网格/列表 + 滑块）、筛选与排序菜单（有激活筛选时高亮提示）；
    - 逻辑分组 2：搜索区（原生 `.searchable` 绑定 `workspace.query` 并兼容 `⌘K` / `⌘F` 聚焦，旁置轻量 `?` 搜索语法速查按钮）；
    - 逻辑分组 3：检查器展开/收起按钮（`sidebar.trailing`），始终固定在窗口最右端。
  - **条件条（Active Filter Bar）**：当搜索词或筛选条件激活时，在工具栏正下方顺滑展开轻量条件条，集中展示已选筛选 Chip（逐项移除）以及「保存为智能视图…」与「清除全部」，保持工具栏高度恒定。
  - **侧栏头尾保留直观入口**：左侧栏顶部保留 `AssetCrate` Logo 与当前项目/素材库操作入口，底部保留「设置」快捷按钮（同时保留 `⌘,` 与 App 菜单「设置…」标准入口），避免用户必须到屏幕左上角菜单栏寻找设置。
- **完整菜单栏命令（`AssetCrateApp.swift`）**
  - 遵循 macOS「每个工具栏操作在菜单栏均有对应命令」原则，通过 `@FocusedValue` / 共享视图状态补全：
    - **显示（View）菜单**：显示/隐藏侧栏（`⌃⌘S`，标题随状态动态切换）、显示/隐藏详情栏（`⌥⌘I`）、网格视图（`⌘1`）、列表视图（`⌘2`）、放大/缩小缩略图（`⌘+` / `⌘-`）、排序方式子菜单、清除全部筛选、搜索语法速查。
    - **素材（Asset）菜单**：聚焦搜索（`⌘K`）、全选（`⌘A`）、评分（`1`–`5`）、收藏/取消收藏、归类到项目…、重命名…、版本历史…、同步当前范围到工程…、复制文件 / 复制路径 / 在 Finder 中显示 / 导出… / 移到废纸篓。

**验收**

- [x] 主窗口在常规宽度（`1440×868`）、最小宽度（`900×560`）与全屏模式下无红绿灯重叠、无按钮错位，收起/展开侧栏和检查器时工具栏开关位置稳定。
- [x] 顶栏实现左栏 `[◧][+][⚙]`、中栏范围与搜索胶囊、对齐画布右缘的筛选/视图胶囊以及最右上角详情栏开关；筛选条件激活时工具栏高度不抖动，条件条可移除单项、清除全部及一键保存智能视图。
- [x] macOS 27.2 上工具栏与侧栏正确呈现原生材质与窗口失焦降灰，并修复了 `NavigationSplitView` 下 `ScrollView` 双重顶部安全区导致的鼠标命中偏移问题。
- [x] 顶部菜单栏「文件」「显示」「素材」可完整触发全部工具栏操作，且在无库/空选/加载态下正确禁用不可用项。

---

## 11.2 语义色、排版令牌与无障碍基线收口

- **统一设计令牌（新增 `macos/Sources/AssetCrate/DesignTokens.swift`）**
  - **颜色令牌（全面语义化，淘汰硬编码 RGB）**：
    - 侧栏背景：采用系统原生侧栏材质（`NSVisualEffectView.Material.sidebar` / 系统 `NavigationSplitView` 侧栏表面），自动响应 Desktop Tinting、窗口失焦态与 Reduce Transparency；
    - 画布背景：`Color(nsColor: .windowBackgroundColor)`（或列表内容区 `.controlBackgroundColor` 语义区分）；
    - 卡片/输入表面：基于 `NSColor.controlBackgroundColor` / `.quaternaryLabelColor` 语义分层，并在 `colorSchemeContrast == .increased` 时自动加强边框描边与选中态区分；
    - 缩略图舞台与悬停浮层（`AssetCollection.swift`）：保留深浅色下对透明与浅色素材友好的中性舞台色，但在高对比度与减弱透明度模式下提升边框与文字可读性，确保小字对比度 `>= 4.5:1`。
  - **排版令牌（对齐 macOS 内置文本样式，淘汰零散小数点字号）**：
    - 收口全项目 40 余处 `.font(.system(size: ...))`：正文与侧栏/列表主标题统一为 macOS 标准 `13 pt`（`.body` / `.headline`）；次级说明与字段标题 `12 pt`（`.callout`）；辅助标签与分组头 `11 pt`（`.subheadline`）；紧凑元信息与数字角标不低于 `10 pt`（`.caption` + `.monospacedDigit()`）。
    - 统一侧栏分组标题（「智能视图」与「项目」使用同一字重、字号、颜色与上下间距）。
- **无障碍基线修复（`WorkspaceView.swift`、`AssetOrganization.swift`、`AssetDetails.swift`）**
  - 侧栏分类树展开箭头图标字号由 `9 pt` 提升至 `10 pt`，按钮点击热区由 `14 × 30 pt` 扩大至 `22 × 28 pt`（满足 macOS 最小 `20 × 20 pt` 基线）。
  - 筛选 Chip 的 `xmark`（原 `8 pt`）与标签/项目归属 Chip 的移除 `xmark`（原 `9 pt`）提升至 `>= 10 pt`，移除按钮热区不低于 `24 × 28 pt`。
  - 侧栏分组头「新建项目」「新建智能视图」的 `+` 按钮热区统一为 `24 × 24 pt`（并排间距充足），并补齐「新建智能视图」、布局切换按钮、批量操作栏「取消选择」等所有纯图标控件的 `.accessibilityLabel`。
  - 监听 `@Environment(\.colorSchemeContrast)` 与 `@Environment(\.accessibilityReduceTransparency)`：开启「降低透明度」时，多选悬浮条与自定义材质层降级为不透明语义表面；开启「增强对比度」时，所有 `0.08–0.12` 细描边提升为清晰系统分隔线/高对比度描边。

**验收**

- [x] 全代码库中不再存在低于 `10 pt` 的字号或低于 `20 × 20 pt` 的交互热区；所有纯图标按钮均具备准确的 `.accessibilityLabel` 与 `.help`。
- [x] 全面接入 `colorSchemeContrast`、`accessibilityReduceTransparency` 与 AppKit 无障碍显示查询，在浅色与深色两种外观及高对比度/降透明度模式下均保持清晰可读、选中态明确。
- [x] 切换窗口焦点（活跃 ↔ 非活跃）时，侧栏、标题栏与选中高亮符合 macOS 窗口状态视觉规范。

---

## 11.3 多选汇总检查器、侧栏与弹窗一致性打磨

- **多选汇总检查器（`WorkspaceView.swift`、`AssetDetails.swift`）**
  - 修正右侧详情栏对多选的展示逻辑：
    - `selection.count == 0`：展示当前范围概览（`scopeOverview`：素材总数、总占用、智能视图条件或项目交付目标快捷入口）；
    - `selection.count == 1`：展示单素材详情（`AssetInspector`），在规格行克制整合版本号信息（如 `PNG · v3 · 1024 × 1024 · 2.1 MB`，统一 `.monospacedDigit()`）；
    - `selection.count > 1`：**新增 `MultiAssetInspector`（多选汇总检查器）**——顶部展示堆叠缩略图预览（最多 3 张）或媒体大类分布摘要、已选数量与总文件体积；内置批量星级评分、批量收藏切换、批量添加/移除共同标签、批量归类到项目、批量导出与移到废纸篓，消除原有多选时误展示首项详情的隐患。
  - 画布底部多选悬浮条与右侧多选检查器协同：当检查器展开时不再遮挡画布底边重要缩略图，仅在检查器收起时（或作为轻量条）提供快捷批量操作。
- **侧栏交互与键盘可达性（`WorkspaceView.swift`）**
  - 修复 `NavigationAssetTarget` 中仅在 `if hovered` 才渲染 `ellipsis` 操作菜单导致键盘与 VoiceOver 不可达的问题（改为常驻或通过焦点/右键菜单 + 「素材/项目」上下文操作暴露，且不再在悬停时让右侧计数剧烈闪烁跳动）。
  - 对超过 2 层的深层分类树优化缩进上限与完整路径 Tooltip，避免在 `190–224 pt` 窄侧栏下文字被压成单字。
- **网格卡片与细节一致化（`AssetCollection.swift`、`AssetDetails.swift`、`AgentReview.swift`、`AssetVersionList.swift`、`ProjectSyncSheet.swift`）**
  - 网格卡片严格保持**未悬停纯图极简**；优化悬停/选中信息浮层排版（主标题 `12 pt .semibold`、元信息 `10.5 pt .monospacedDigit()`）与选中描边在高对比度下的清晰度；列表模式主标题升级至 `13 pt .medium`、元信息 `11 pt` 并增强行内对齐。
  - 统一核心 Sheet（`ProjectSyncSheet`、`AssetVersionHistorySheet`、`AgentReviewSheet`、`SmartViewEditorSheet`、`ProjectEditor`）的顶部标题层级、主操作按钮（`.buttonStyle(.borderedProminent)` 每视图至多 1 个，置于右下/右上主位）与边距规范。

**验收**

- [x] 多选 2 个及以上素材时，右侧检查器切换为 `MultiAssetInspector` 多选汇总视图，批量评分、收藏、标签、归类、导出、删除均准确作用于全部选中项，不再误改单个素材备注。
- [x] 全键盘导航与 VoiceOver 可访问侧栏项目与分类操作、工具栏操作及详情栏主要控件，无仅靠鼠标悬停才能触达的功能；核心编辑弹窗统一主确认按钮为 `.borderedProminent`。
- [x] 网格模式未悬停时保持纯图极简观感，悬停浮层与列表行在浅色/深色/高对比度下层次清晰。

---

## 11.4 设置窗口原生重构与全场景视觉验收

- **设置窗口迁移至标准 macOS 顶栏标签页（`WorkspaceSettings.swift`、`AssetCrateApp.swift`）**
  - 用原生 `TabView` 替代手绘 `166 pt` 左侧自定义导航栏，获得 macOS 标准不可自定义顶栏标签页、自动禁用最小化/最大化按钮及原生 Liquid Glass 顶栏质感。
  - 窗口标题随当前标签页动态更新（如「通用」「素材库」「详情栏」「格式设置」「归档项目」），并通过 `@AppStorage("lastSettingsTab")` 记忆上次打开的面板。
  - **标签页精简与「外观」落位**：
    - 保留用户确认的**应用级深浅色切换（跟随系统 / 浅色 / 深色）**，将其作为「**通用**」面板的首要设置项（同时收纳关于/版本信息或保留精简 5 个顶栏面板：`通用`、`素材库`、`详情栏`、`格式设置`、`归档项目`，标准顶栏宽度舒适不拥挤；「关于 AssetCrate」同步接入系统标准 App 菜单项）。
    - 设置页内部统一改用 SwiftUI 原生 `Form` + `.formStyle(.grouped)`，自动获得 macOS 原生分组卡片间距、标签对齐与深浅色/高对比度适配。
- **全场景验收与性能回归**
  - 执行 `swift test --package-path macos --scratch-path build`、`swift build --package-path macos --scratch-path build --product assetcrate-library` 与 `npm --prefix mcp test` 全量自动化回归。
  - 执行 `./macos/build-app.sh` 构建 Release 签名包并运行 `codesign --verify --deep --strict --verbose=2`。
  - 在 macOS 27.2 arm64 上进行视觉与交互走查：浅色 / 深色 / 跟随系统切换、增强对比度、降低透明度、减弱动态效果、最小窗口（`900×560`）与全屏模式、大库滚动流畅度与 `./macos/benchmark.sh` 内存基线核对。

**验收**

- [x] 按 `⌘,` 或点击左栏顶部齿轮打开设置窗口呈现标准 macOS 顶栏 `TabView` 标签页（通用 / 素材库 / 详情栏 / 格式设置 / 归档项目），切换标签页时窗口标题同步更新，关闭再打开恢复上次所在标签页。
- [x] 在「通用」面板切换「跟随系统 / 浅色 / 深色」立即平滑作用于主窗口、原生工具栏、侧栏、设置窗口与全部 Sheet，重启后偏好保留。
- [x] Swift / MCP 全量回归与 Release 严格签名校验全部通过。

---

## 阶段验收

- [x] 11.1–11.4 全部开发与自动化验证项完成，全代码库无硬编码 RGB 表面色与 `< 10 pt` 字号残留。
- [x] `README.md` 已同步更新桌面工作台与设置窗口说明。
- [ ] Release 签名包在 macOS 27.2 arm64 上完成最终人工视觉走查（含设置窗口各标签页与深浅色/高对比度切换）。

> 阶段验收记录（macOS 27.2 arm64）：Swift 全量回归 56 项执行（54 通过 / 2 项环境依赖跳过 / 0 失败）；`./macos/build-app.sh` 构建 Release 签名包 `build/AssetCrate.app` 并通过 `codesign --verify --deep --strict --verbose=2`；基于签名 Release 版 `assetcrate-library` 运行 `npm --prefix mcp test` 10/10 全部通过。
