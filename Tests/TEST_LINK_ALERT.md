# 链接跳转功能测试指南

## 功能说明

### QuickLook 预览模式
- **文档内锚点**（`#section`）：直接在 QuickLook 预览内平滑滚动跳转。
- **外部链接**（`https://` / `http://`）：在 QuickLook 中单独处理（尝试交由系统或提示用主应用打开，不混同于本地文件跳转）。
- **本地文件链接**（相对路径如 `./linked.md`）：受 macOS QuickLook 扩展沙盒限制，无法在预览进程中直接跨文件打开；点击后会展示内联提示与 Toast 通知，提供 **「在 FluxMarkdown 中打开」** 恢复入口以及上下文问题反馈入口。

### 主应用模式
- **完全支持**所有链接类型跳转：外部 URL、文档内锚点、同级/子级/上级相对路径文件链接以及编辑器行号链接。

---

## 测试步骤

### 测试 1: QuickLook 预览模式（本地链接与内联恢复提示）

1. **打开已跟踪的阅读工作流测试夹具**
   ```bash
   qlmanage -p Tests/fixtures/reading-workflow/origin.md
   ```

2. **点击本地相对链接**（如指向同目录 `linked.md` 的链接）：
   - ✅ 不会静默无反应，也不会弹出阻断式旧弹窗
   - ✅ 显示内联提示 / Toast，说明 QuickLook 限制并提供 **「在 FluxMarkdown 中打开」** 操作按钮以及问题反馈入口
   - ✅ 点击 **「在 FluxMarkdown 中打开」** 后，主应用启动并打开当前源文档（`currentURL`），用户可在主应用中继续点击该本地链接跳转

3. **单独验证外部网页链接**：
   - 使用包含真实 `https://` 链接的夹具 `Tests/fixtures/selection-copy.md` 在 QuickLook 中点击外部链接：
     ```bash
     qlmanage -p Tests/fixtures/selection-copy.md
     ```
   - ✅ 外部链接先尝试交由系统打开；若系统拦截或打开失败，则显示内联恢复提示（提供 **「在 FluxMarkdown 中打开」** 以在主应用中打开当前源文档，以及上下文问题反馈入口），不混同于静默失败

---

### 测试 2: 主应用模式

1. **用主应用打开本测试指南，验证子目录本地链接、宽表格文档链接与外部链接**：
   ```bash
   open -a "FluxMarkdown" Tests/TEST_LINK_ALERT.md
   ```
   分别点击以下链接：
   - 子目录阅读流链接：[linked.md](fixtures/reading-workflow/linked.md) — 应在主应用中直接打开并支持应用内返回/前进历史
   - Mermaid 大图专注查看文档：[wide.md](fixtures/reading-workflow/wide.md) — 应在主应用中直接打开，进入专注查看后验收适应窗口、100% 横向平移与关闭返回，并支持应用内返回/前进历史
   - 真实宽表格文档链接：[wide-table.md](fixtures/reading-workflow/wide-table.md) — 应在主应用中直接打开，验收窄窗口与正常窗口下 14 列 Markdown 表格（含表头与表体）的独立横向滚动与不溢出排版，同时支持返回/前进历史
   - 本地图片测试文档：[images-test.md](fixtures/images-test.md) — 应在主应用中直接打开并支持返回/前进历史
   - 外部链接：[FluxMarkdown 仓库](https://github.com/xykong/flux-markdown) — 应在系统默认浏览器中打开（不进入应用内文档返回/前进历史）

2. **用主应用打开阅读流同目录夹具，验证同目录相对路径链接**：
   ```bash
   open -a "FluxMarkdown" Tests/fixtures/reading-workflow/origin.md
   ```
   - 点击同目录相对链接 `linked.md`，确认直接在当前文档窗口内跳转，并可通过返回/前进按钮回到 `origin.md`

3. **期望行为**：
   - ✅ 不显示 QuickLook 沙盒限制提示
   - ✅ 本地文档链接（同目录、子目录、宽表格文档）在应用内直接打开并纳入返回/前进历史
   - ✅ 外部 `https://` 链接交由系统默认浏览器打开，不影响应用内文档历史栈

---

## 诊断排查（区分被动只读日志与主动诊断会话）

如果 QuickLook 未按预期响应，请先使用**被动只读**日志流观察，**不要在排查过程中覆盖安装或更改默认文件关联**：

```bash
log stream --predicate 'subsystem == "com.markdownquicklook.app"' --level debug
```

如需收集结构化系统诊断包，可运行**主动诊断会话脚本** `scripts/diagnose-quicklook-session.sh`。该脚本不会修改应用安装、修复注册、清理缓存或更改默认编辑器关联，但默认会写入本地会话目录、执行一次 QuickLook 自检（会更新应用本地保存的最近一次自检结果/时间/版本记录）并在 Finder 中展示一个非私密测试文件：

```bash
bash scripts/diagnose-quicklook-session.sh
```

若希望跳过自检与 Finder 界面展示（避免刷新上次自检记录或切出 Finder），可附加 `--no-ui`；注意这会同步减少采集到的证据范围（不包含自检与 Finder 预览阶段记录）：

```bash
bash scripts/diagnose-quicklook-session.sh --no-ui
```

若确认是 QuickLook 注册异常，请在主应用菜单中使用 **FluxMarkdown → Help → Repair Quick Look**，该操作会保留用户已有的 Markdown 编辑器偏好设置。
