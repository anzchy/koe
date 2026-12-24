# koe macOS v1 原型评审与优化建议（_agy）

> 评审基线：`docs/design/prototypes/`（共 13 个文件）
> 依据：`docs/design/design-style.md`（§1–§11）与 macOS HIG / WCAG 2.1 AA / 语义化 HTML 最佳实践
> 本目录（`_agy/`）在不改动任何基线文件的前提下，落地了下述优化的参考实现。

---

## P0 · 必须修复（规范违背 / 可访问性缺陷 / 结构性偏差）

### 1. 消除屏幕标记与样式中的裸色值与魔法数字
- **依据**：`design-style.md` §1.6（只用 token）、§11（`StyleTokenGateTests` 禁止裸数字与裸颜色）
- **基线问题**：
  - `library.html`、`detail.html`、`card.html`、`settings.html`、`empty.html`、`progress.html`、`states.html`、`journey-*.html` 中存在大量内联 `style="..."`（如 `margin-top:12px`、`font:500 12px var(--ff)`、`padding:40px 24px`、`background:#111;color:#fff`）。
  - `proto.css` 中存在多处未 token 化的硬编码颜色与尺寸（`#c9ccd1`、`#05070a`、`#444`、`#111`、`#333`、`#fff`、`border-radius:7.68px`、窗口与栏宽裸写）。
- **优化方案**：
  - 所有色彩、间距、圆角、字号、描边、动效时长与三栏尺寸统一收口至 `_agy/proto.css` `:root` / `html[data-mode=dark]` 变量；徽章圆角与内图形严格按 §5.2 公式 `calc(var(--badge-list) * 0.24)` 与 `calc(var(--badge-list) * 0.45)` 派生。
  - 所有 HTML 屏幕零裸色值、零魔法数字、零内联样式；进度值通过语义化 `<progress>` 或数据属性驱动。

### 2. 修复深浅色模式下的 WCAG AA 对比度违规
- **依据**：`design-style.md` §3.3、§3.4（WCAG AA 小字 ≥ 4.5:1）、WCAG 2.1 SC 1.4.3
- **基线问题**：
  1. **深色模式危险按钮不可读**：`.btn.danger` 在深色下为 `#FFFFFF` 字配 `#F87171` 底（对比度 2.77:1，未达标）。
  2. **侧栏选中项浅色对比度不足**：`.side-item.on` 在 `#ECEFF4` 侧栏底叠加 16% 蓝上使用 `#1F6FEB` 文字（对比度约 3.3:1），且违背 §3.4「状态文字只放在 `bg.surface` 或 `bg.canvas` 上，不放在侧栏底色上」。
  3. **画布浅色小字链接使用 `accent`**：`detail.html` 中「恢复原文」在 `bg.canvas` + 8% 强调底色上用 `#1F6FEB` 小字（4.32:1，§3.4 明确禁止用于小字）。
- **优化方案**：
  1. 新增 `--status-err-on`（浅色 `#FFFFFF` 4.83:1 / 深色 `#0E1116` 7.11:1）用于危险主按钮。
  2. 侧栏选中项采用原生 macOS `List(selection:)` 实心强调底（`var(--accent)` + `var(--accent-on)`，浅色 4.63:1 / 深色 7.49:1）或柔和选中底配主文字 `var(--text-primary)`，杜绝低对比度蓝色小字落在侧栏底色上。
  3. 画布与淡色高亮段上的小字操作链接改用 `var(--status-run-t)`（浅色 `#1B62D6`，对画布对比度 5.2:1）。

### 3. 修正 macOS 三栏 `NavigationSplitView` 工具栏与侧栏结构
- **依据**：`design-style.md` §1.1、§8.1；macOS HIG（NavigationSplitView & Unified Toolbar）
- **基线问题**：
  1. **双层工具栏（104 pt 头部浪费）**：基线把 `52px` 标题栏横跨在 `.split` 之上，列内又再画一条 `52px` `.list-tb`，与 SwiftUI `NavigationSplitView` 贯通式三栏结构及 §8.1 示意图不符。
  2. **侧栏底部设备卡未吸底**：`.col-side` 缺少 `display: flex; flex-direction: column`，导致 `.side-card { margin-top: auto }` 失效。
  3. **`card.html` 破坏三栏稳定性**：切到录音卡时中栏直接消失变为两栏，导致工具栏与视觉锚点剧烈跳动。
  4. **窗口最小尺寸未保护**：窄视口下 `.mac { max-width: 100% }` 会把详情栏压扁到不足 480 pt。
- **优化方案**：
  1. 三栏贯通全高（默认 `1120×720`，最小 `1020×560`），每栏顶部共享同一条 `52px` 统一工具栏基线（左栏放交通灯与侧栏按钮，中栏放「下载」+ 搜索框，右栏放标题/字号/复制/导出/更多操作）。
  2. `.col-side` 改为纵向弹性布局，设备连接状态卡稳定固定在侧栏底部。
  3. `card.html` 保持三栏：`侧栏（设备选中） → 中栏（卡内录音与待下载队列） → 右栏（设备概览 + 真实下载进度）`。
  4. 增加外层 `.stage` 水平滚动保护，并在原型浮条提供 `1120×720` / `1020×560` 一键切换以验证最小窗口适配。

### 4. 严格统一 §9 用词，剔除未对齐文案与 v2 残留
- **依据**：`design-style.md` §9（用词统一：录音 / 录音卡 / 下载 / 转录 / 本机 / 密钥；不含 `auth_key` / `音频` / `文件` / `同步` / `转写` / `本地`；例外仅「Apple 转写」）、v1 范围约束（无云端链路 B）
- **基线问题**：
  - `index.html`、`settings.html`、`journey-recovery.html` 多处直接暴露 `auth_key`；`library.html`、`card.html`、`journey-*.html` 混用「文件」「音频」「转成文字」。
  - `settings.html` 转录分组内放了一个置灰的「云端历史账号 — 第二版」按钮，易与 v1 范围混淆。
- **优化方案**：
  - 用户可见文案统一改为「密钥」「录音」「录音卡」「本机」「转录」（仅保留引擎专名「Apple 转写」）。
  - 移除设置页转录分组中的 v2 云端历史账号行，确保 v1 界面纯粹。

### 5. 补齐键盘可达性、焦点样式与语义化 ARIA
- **依据**：`design-style.md` §6（纯图标按钮须有无障碍名称与悬停提示）、§10（Mac 上所有功能可只用键盘完成；录音行读作整体；支持高对比度与减弱动态效果）；WAI-ARIA APG
- **基线问题**：
  - 侧栏项、录音行、工具图标、播放倍速、进度条、设置标签页与开关全部使用 `<div>`，无法通过 `Tab` 聚焦，且 `proto.css` 没有任何 `:focus-visible` 样式。
  - `detail.html` 播放条按钮缺少 `title` 与 `aria-label`；录音行未合并整体 `aria-label`；缺少 `prefers-contrast: more` 支持。
- **优化方案**：
  - 所有交互控件改为原生 `<button>` / `<input type="search">` / `<input type="range">` / `role="switch"` / `role="tablist"`，补齐 `:focus-visible` 高可见度焦点环。
  - 每条录音行提供整体 `aria-label`（如「产品周会，12月23日 17:30，48分12秒，已转录」）；纯图标按钮同时具备 `aria-label` 与 `title`。
  - 补充 `@media (prefers-reduced-motion: reduce)` 与 `@media (prefers-contrast: more)` 全量规则。

---

## P1 · 强烈建议（补全规范能力与视觉精致度）

### 6. 用单色 SF Symbols 风格 SVG 替代彩色 Emoji / 杂乱 Unicode
- **依据**：`design-style.md` §1.2（中性灰底、单一蓝色强调）、§6（SF Symbols 图标表）
- **基线问题**：基线大量使用 `📡`、`🔍`、`🛡`、`🔵`、`🔒`、`🔑`、`≋`、`◌`，在浅深色下色彩杂乱、字形基线不齐，削弱原生 macOS 质感。
- **优化方案**：按 §6 图标表提供统一 `1.5px` 描边、`currentColor` 继承的内联 SVG 图标集（`waveform`、`sensor.tag.radiowaves.forward`、`arrow.down.circle`、`checkmark.circle.fill`、`circle.dashed`、`exclamationmark.triangle.fill`、`lock.shield`、`cloud`、`gobackward.15`、`goforward.15` 等）。

### 7. 补齐规范中遗漏的核心详情与设置能力
- **依据**：`design-style.md` §4（Mac 转录字号设置：小 13 / 中 15 / 大 18）、§5.2（详情徽章 40 pt）、§7.3（详情页同时标注录音来源与转录来源）、§7.5（每页最多一个主按钮）、§8.1（设置窗口 4 标签与快捷键）
- **基线问题**：
  - 详情页未展示 40 pt 详情徽章，也未标注录音来源（如「来自录音卡 Get-3A7F2C」）。
  - 缺失转录字号切换（小 13 / 中 15 / 大 18）；`settings.html` 将两张静态假窗口竖排堆叠，缺失「通用」「关于」两个标签页且不可切换。
  - `empty.html` 同屏出现两个蓝色主按钮（「↓ 下载」与「连接录音卡」），违反 §7.5。
- **优化方案**：
  - `detail.html` / `library.html` 标题区引入 40 pt 详情徽章、双来源标签（录音来源 + 转录引擎），以及实时可切换的 `小 / 中 / 大` 转录字号分段控件（同步至 `--fs-body-sm/md/lg`）。
  - `settings.html` 重构为单个可交互 macOS 设置窗口，完整覆盖「通用」「转录」「录音卡」「关于」4 个标签页，并把字号设置、默认存储与快捷键说明纳入「通用」。
  - `empty.html` 未连卡时将中栏「下载」降级为次级禁用态，仅保留「连接录音卡」为唯一蓝色主按钮。

### 8. 修正等宽数字用法与示例数据一致性
- **依据**：`design-style.md` §1.4（状态说实话）、§4（时长/计时/大小一律等宽数字）
- **基线问题**：
  - `library.html` / `detail.html` 误把中文「昨天」包进 `.num` 渲染为等宽字体；`proto.css` 通过 `font-family: var(--mono)` 强切字体，导致中英文基线割裂。
  - `library.html` 高亮 `02:15` 段落但播放条停在 `12:40`（全文末段仅 `09:20`）；`card.html` 侧栏写 `下载中 2 / 3`，右侧队列却是 1 条下载中 + 2 条待下载（应为 `1 / 3`）。
- **优化方案**：
  - 列表与正文中的数字统一使用 `font-variant-numeric: tabular-nums`（`.tnum`），仅在时间戳与密钥输入框保留等宽字体，且严禁包裹汉字。
  - 对齐所有示例数据的时间戳、进度百分比与队列计数，并在 `library.html` / `detail.html` 支持点击时间戳真实同步播放条与高亮段。

---

## P2 · 体验打磨（原型可演示性与微交互）

### 9. 增强关键交互的真实可操作性
- **依据**：`design-style.md` §5.4（动效时长）、§7.2（倍速切换）、§7.6（短提示条约 2 秒）、§8.1（快捷键）
- **优化方案**：
  - `_agy/proto.js` 实现真实交互：录音行切换、点击时间戳跳播与段落高亮、空格播放/暂停（输入框内不触发）、倍速循环（`0.75×`→`1.0×`→`1.25×`→`1.5×`→`2.0×`）、`⌘F` 聚焦搜索、`⌘E` 触发 2 秒自动消失的短提示条、「更多 `⋯`」原生浮层菜单（含红色「删除本机副本」）、设置页标签切换与开关交互、以及「恢复原文」状态切换。
  - 说话人标签在 `detail.html` 中由行内加粗空格改为独立的胶囊标签/行首标识，区分度更清晰，同时明示 v1 仅展示不改名。

---

## 交付清单（`docs/design/prototypes/_agy/`）

| 文件 | 优化重点 |
|---|---|
| `NOTES.md` | 本评审与优先级清单 |
| `proto.css` | 100% token 化样式系统、深浅色 WCAG AA 修正、贯通式三栏布局、焦点/高对比度/减弱动效支持 |
| `proto.js` | 深浅色切换、窗口默认/最小尺寸切换、字号切换、播放条/时间戳/菜单/设置/提示条交互 |
| `index.html` | 优化版原型入口（含基线对比与 v1 范围说明） |
| `library.html` | 核心屏 1：三栏主界面、贯通工具栏、底置设备卡、可交互列表/播放条/更多菜单 |
| `detail.html` | 核心屏 2：40 pt 详情徽章、双来源标注、说话人视图、已编辑可恢复、无逐句时间回退、字号切换 |
| `card.html` | 核心屏 3：保留三栏结构的录音卡队列 + 真实下载进度面板 + 计数对齐 |
| `settings.html` | 核心屏 4：单窗口 4 标签可交互 macOS 设置（含字号设置与合规「密钥」文案，无 v2 干扰项） |
| `empty.html` | 首次使用空态：单主按钮原则、三栏贯通、三步引导 |
| `states.html` | §9 全量 v1 异常态横幅 + 深浅色合规的删除二次确认对话框 |
