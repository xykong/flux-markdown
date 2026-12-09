# Project Context

## Purpose

FluxMarkdown 是一款原生的 macOS Markdown 阅读器与 Finder Quick Look 扩展，支持在 Finder 中按空格即时预览，也支持在独立宿主应用中阅读、搜索、导出 HTML/PDF 和处理大文档。支持 GFM、MathJax 4 数学公式、Typst、Mermaid、Vega/Vega-Lite、Graphviz、只读 TSV 表格、代码高亮、目录侧栏、阅读进度与历史导航、Follow Changes、选区复制与多主题/多语言界面。

## Tech Stack

- **Swift / AppKit / SwiftUI**: Host App (`Markdown`) + Quick Look Extension (`MarkdownPreview`) + Authenticated XPC Broker (`SearchLauncher`) + Shared Core (`Sources/Shared/`)
- **WKWebView + Custom Schemes**: `flux-renderer://`（离线渲染资源）与 `local-md://`（受控本地图片）
- **TypeScript (`strict: true`) / Vite 7**: 模块化 Web 渲染引擎 (`web-renderer/src/`)，按需代码分割至 `dist/`
- **markdown-it**: Markdown 解析器与扩展（GFM、frontmatter、alerts、footnotes、task-lists、emoji、TSV）
- **MathJax 4 (SVG)**: 主数学渲染引擎（TeX/LaTeX、MathML 及 Quick Look 下 Typst 转译）；KaTeX 仅在 Mermaid 图表含 `$$` 时按需加载 `.woff2` CSS
- **Typst WASM**: 宿主应用离线原生 Typst 编译渲染；Quick Look `.appex` 构建后剥离 host-only WASM/OTF 资源（减少 ~30 MiB）
- **Mermaid 11 / Vega / Vega-Lite / Graphviz / highlight.js**: 全部按需懒加载或显式语言注册
- **XcodeGen**: 从 `project.yml` 生成 `.xcodeproj`（`.xcodeproj` 不提交）

## Project Conventions

### Code Style
- Swift: 遵循 Swift API Design Guidelines，使用 `os_log`（敏感路径标记 `%{private}@`，禁用 `print`/`NSLog`）
- TypeScript: `"strict": true` + 独立 `npm run typecheck` 门禁，使用 `logToSwift()` 而非裸 `console.log`，禁止 `@ts-ignore` 与静默空 `catch`
- 跨宿主共享能力统一放在 `Sources/Shared/WebRendererHost.swift` 与 `Sources/Shared/`

### Architecture Patterns
- **JS Bridge**: Swift 通过 `callAsyncJavaScript` / `evaluateJavaScript` 调用 `window.renderMarkdown(text, options)`；JS 通过受 `RendererBridgePolicy` 校验的 `window.webkit.messageHandlers` 通信
- **握手协议**: JS 加载完成后发送 `"rendererReady"` 消息，Swift 收到后才调用 `renderMarkdown`（避免 `didFinish` 覆盖已完成握手）
- **共享进程池**: `WebRendererHost.sharedProcessPool` 单例，跨 WebView 复用 WebContent 进程
- **有界读取与原子写入**: `BoundedFileReader` / `PreviewFileReader`（含 Follow 增量 tail checkpoint）与 `PrivateFileWriter.writeAtomic`（`0o600` + `O_NOFOLLOW`）
- **错误引导与反馈**: 统一复用 `ErrorIncident` / `ErrorFeedback` 与 `errorFeedback` bridge

### Testing Strategy
- Swift 单元测试: `Tests/MarkdownTests/`（XCTest，运行于 CI 与 `make test`）
- JS 单元测试: `web-renderer/test/`（Jest）+ `scripts/issue64/asset-closure.py`
- 真实 WebKit 集成测试: `FLUX_TEST_WINDOW_POLICY=ci-foreground ./scripts/test-renderer-webkit.sh`
- 脚本与打包安全测试: `scripts/tests/*`、`Tests/scripts/test-vendor-installer.py`、`go/check.cjs`、`scripts/test-*.sh`（全部接入 `.github/workflows/ci.yml`）
- 性能基线: `benchmark/`（Playwright 本地 HTTP / XCTest WKWebView / qlmanage / `quicklook-load/compare.py`）

### Git Workflow
- 自有开发（包括 Agent 实现的修复/功能）: 本地验证后直接提交并合并到 `master` 推送，不另建 PR（除非用户明确要求）。PR 流程仅用于外部贡献或明确要求的 PR。
- Commit 规范: Conventional Commits（`feat:`, `fix:`, `perf:`, `docs:`, `chore:` 等），完成并验证独立工作项后自动提交。
- `.xcodeproj` 不提交（XcodeGen 生成）；`dist/` 与 `output/` 不提交。
- 发布、恢复和已发布文案纠错统一遵循 `docs/release/RELEASE_PROCESS.md` 与 `docs/release/RELEASE_RUNBOOK.md`。

## Domain Context

- **沙箱限制**: Quick Look Extension 与 SearchLauncher XPC 运行在 App Sandbox 下；XPC 使用 `kSecGuestAttributeAudit` + Team ID（兼容本地 ad-hoc 构建）认证调用方。
- **进程复用**: Quick Look framework 复用 extension 进程，`preparePreviewOfFile` 会重新应用语言设置并重置渲染/窗口状态。
- **图片处理**: 仅允许文档显式引用的本地图片（拒绝符号链接，限制字节预算）；外部 HTTPS 图片及 Vega 样例数据集请求详见 `docs/PRIVACY.md`。
- **隐私与遥测**: 假名化统计默认开启但可在设置关闭，上传客户端禁用 HTTP 重定向，状态文件采用 `0o600` 原子写入与 stat 指纹缓存。

## Important Constraints

- macOS 部署目标: **11.0+**（发布构建使用 Xcode 16.4；本地 Xcode 27 仅在命令行临时传 `LOCAL_DEPLOYMENT_TARGET=12.0`）
- Quick Look Extension 必须 `SKIP_INSTALL: YES`，通过 Host App 嵌入分发
- 版本号由 `.version` 文件与发布脚本管理，不手动编辑 `MARKETING_VERSION`

## External Dependencies

- **Sparkle**: 自动更新框架（`exactVersion: 2.9.3`，`appcast.xml` 默认保留最近 15 个版本）
- **XcodeGen**: 从 `project.yml` 生成项目文件（`make generate`）
- **Vite 7**: 代码分割与资源哈希构建，通过 `flux-renderer://` 加载

## Build compatibility and audit remediation

See `docs/dev/BUILD_COMPATIBILITY.md`, `docs/debug/DEBUG_AUDIT_FIXES_2026-10-10.md`, and `docs/debug/DEBUG_ARCHITECTURE_AUDIT_2026-12-09.md`.
