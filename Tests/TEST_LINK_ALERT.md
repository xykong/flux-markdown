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
   - ✅ 显示内联提示 / Toast，说明 QuickLook 限制并提供 **「在 FluxMarkdown 中打开」** 操作按钮
   - ✅ 点击 **「在 FluxMarkdown 中打开」** 后，主应用启动并打开目标/当前文档

3. **单独验证外部网页链接**：
   - 使用包含 `https://` 链接的 Markdown 文件（如 `Tests/fixtures/feature-validation.md`）在 QuickLook 中点击外部链接
   - ✅ 外部链接按外部链接路径独立处理，若系统拦截则给出可复制链接的恢复提示

---

### 测试 2: 主应用模式

1. **用主应用打开测试夹具**
   ```bash
   open -a "FluxMarkdown" Tests/fixtures/reading-workflow/origin.md
   ```

2. **分别验证以下链接**：
   - 同目录本地链接：[linked.md](fixtures/reading-workflow/linked.md) — 应在主应用中直接打开并支持返回/前进历史
   - 同目录宽表格文档：[wide.md](fixtures/reading-workflow/wide.md) — 应在主应用中直接打开
   - 外部链接：[FluxMarkdown 仓库](https://github.com/xykong/flux-markdown) — 应在默认浏览器中打开

3. **期望行为**：
   - ✅ 不显示 QuickLook 沙盒限制提示
   - ✅ 直接打开对应目标，且支持返回/前进导航

---

## 诊断排查（只读，不修改安装或默认打开方式）

如果 QuickLook 未按预期响应，请先收集只读日志，**不要在排查过程中覆盖安装或更改默认文件关联**：

```bash
log stream --predicate 'subsystem == "com.markdownquicklook.app"' --level debug
```

如需系统级诊断包，请使用只读诊断脚本：

```bash
bash scripts/diagnose-quicklook-session.sh
```

若确认是 QuickLook 注册异常，请在主应用菜单中使用 **FluxMarkdown → Help → Repair Quick Look**，该操作会保留用户已有的 Markdown 编辑器偏好设置。
