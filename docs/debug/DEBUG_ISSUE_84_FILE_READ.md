# Issue #84：`[fileRead] Document could not be opened` (`NSCocoaErrorDomain:256 → NSCocoaErrorDomain:256`) 调查与修复

## 初始证据（2026-12-18）

- Issue：https://github.com/xykong/flux-markdown/issues/84
- 报告者：@hy200104 (Butter)；创建时间：`2026-12-17T19:40:03Z`；状态：OPEN，无评论。
- 正式版：1.65.962 (build 962)；当前本地 HEAD：`92305db`。
- 环境：`arm64`，`macOS 14.8.5` (`23J423`)，`Source: app`，`uiLanguage: system`。
- Incident：`074422D8-6ACE-403B-9A85-BC50E0D4368F`；发生时间：`2026-12-17T19:39:00Z`；报告采集时间：`2026-12-17T19:39:11Z`。
- 操作：`fileRead`，阶段：`failed`，错误链：`NSCocoaErrorDomain:256 → NSCocoaErrorDomain:256`。
- `Related operation events` 为空，`Recent related settings changes` 为空。
- Quick Look 诊断状态正常（`registeredCopies: 1`，`installedCopyRegistered: true`，`installedCopyEnabled: true`，`signature: valid`）。
- 报告未附带用户备注、文件类型或打开路径，尚不能唯一断定报告者具体触发了哪一条 `256 → 256` 路径。

## 已验证的代码与运行时事实

通过独立的 SwiftUI `DocumentGroup` / `PlatformDocumentController` 探针（复用 `Sources/Markdown/Info.plist` 的 `CFBundleDocumentTypes` 与 `MarkdownDocument.readableContentTypes`）逐一验证 `NSDocumentController.shared.openDocument(withContentsOf:)` 的真实错误链：

1. **错误链归因**：
   - `MarkdownDocument.init(configuration:)` 内抛出的 `DocumentReadFailure` 域为 `com.xykong.Markdown.DocumentRead`（在 `ErrorIncident` 中映射为 `other:259` 或 `other:263`），绝不会产生 `NSCocoaErrorDomain:256 → NSCocoaErrorDomain:256`。
   - 缺失文件产生 `NSCocoaErrorDomain:260 → NSCocoaErrorDomain:260 → NSPOSIXErrorDomain:2`。
   - 权限/TCC 拒绝产生 `NSCocoaErrorDomain:257 → NSCocoaErrorDomain:257 → NSPOSIXErrorDomain:13`（或 `:1`）。
   - 当 `PlatformDocumentController.documentClass(forType:)` 返回 `nil`（文件 UTI 未匹配 `MarkdownDocument.readableContentTypes`）时，`makeDocument(withContentsOf:ofType:)` 抛出 `NSCocoaErrorDomain:256`，`openDocument(withContentsOf:)` 再将其包装一层 `NSCocoaErrorDomain:256`，**精确产生 `NSCocoaErrorDomain:256 → NSCocoaErrorDomain:256`**。
   - 因 `Related operation events` 为空（而 `MarkdownWebView` 渲染时会向同 `scope` 记录 `renderer / started`），故障来自主应用未带文档 `scope` 的 `NSDocumentController.openDocument(withContentsOf:)` 入口之一（`AppDelegate.handleURLEvent` Quick Look 交接、`WelcomeView` 拖拽/打开、`RecentDocumentCommands` 最近打开或 `ReadingJourneyStore` 前进/后退）。

2. **已复现的两个真实产品缺陷（正常 Markdown 文件也会触发 `256 → 256`）**：
   - **缺陷 A（声明的 Markdown UTI 缺失于 `MarkdownDocument.readableContentTypes` 与 `UTImportedTypeDeclarations`）**：
     - `Sources/Markdown/Info.plist` 的 `CFBundleDocumentTypes` 与 `Sources/MarkdownPreview/Info.plist` 的 `QLSupportedContentTypes` 均声明了 `public.markdown`、`net.ia.markdown` 及全部 13 个 `com.fluxmarkdown.*` UTI，但 `MarkdownDocument.readableContentTypes` 仅包含 `[UTType(filenameExtension: "md"), .plainText, UTType(filenameExtension: "tsv")]`。
     - SwiftUI `PlatformDocumentController` 仅按 `MarkdownDocument.readableContentTypes` 匹配文档类，忽略 `CFBundleDocumentTypes`。
     - 本机 `lsregister` 实测确认：Microsoft Word 注册了 `public.markdown`（标签 `.md`/`.markdown`）且未声明 `conforms to: public.plain-text`（`supertypes = []`）；`PlatformDocumentController.documentClass(forType: "public.markdown")` 与 `"net.ia.markdown"` 均返回 `nil`，`makeDocument` 抛出 `NSCocoaErrorDomain:256`。在 macOS 14（尚未在 CoreTypes 内置 `net.daringfireball.markdown`）或安装了第三方 Markdown / `.mdx` / `.mmd` / `.rmd` / `.qmd` / `.mdc` 应用的机器上，Quick Look 可正常预览，但在主应用打开即触发 `256 → 256`。
     - `WelcomeView.allowedContentTypes` 也重复硬编码了窄列表而非复用 `MarkdownDocument.readableContentTypes`。
   - **缺陷 B（有效符号链接与 Finder 替身在主应用打开必现 `256 → 256`）**：
     - 本机实测确认：对有效符号链接（如 `CLAUDE.md -> AGENTS.md`）或 Finder 替身（`com.apple.alias-file`）调用 `NSDocumentController.shared.openDocument(withContentsOf:)` 时，`typeForContents(of:)` 返回 `public.symlink` / `com.apple.alias-file`，`documentClass(forType:)` 返回 `nil`，直接报 `NSCocoaErrorDomain:256 → NSCocoaErrorDomain:256`。
     - Quick Look（`PreviewFileReader` 使用 `stat`/`FileHandle`）天然跟随符号链接，因此从 Quick Look 点击「在 FluxMarkdown 中打开」或按 `⌘F`、`WelcomeView` 拖入符号链接、点击文档内符号链接、`RecentDocumentCommands` 打开符号链接均会失败。
     - `DocumentPositionStore`、`DocumentWindowPlacementStore` 与 `ReadingJourneyStore` 已按 `resolvingSymlinksInPath()` 规范化键，但打开调用本身未解析符号链接/替身。

3. **附加缺陷与诊断缺口**：
   - **缺陷 C（`DocumentReadFailure` 二次捕获与降级）**：`WelcomeView`、`AppDelegate.handleURLEvent`、`RecentDocumentCommands`、`ReadingJourneyStore`、`MarkdownWebView.handleLinkClick` 在 `openDocument` 回调中无条件调用 `ErrorFeedback.capture(.fileRead, error: error)`，会把底层 `DocumentReadFailure`（尤其是 `.fileTooLarge`）降级为 `.fileRead` 并覆盖错误链。
   - **诊断缺口**：现有 `.fileRead` 失败路径未填充 `IncidentReason`（已有白名单枚举 `.invalidInput` / `.resourceUnavailable` / `.operationFailed`），导致无法从报告区分「格式/目录不支持」「文件缺失/断链/iCloud 占位」与「其他读取失败」。

## 修复计划与验收边界

1. 在 `Sources/Markdown/Info.plist` 的 `UTImportedTypeDeclarations` 中补充 `public.markdown` 与 `net.ia.markdown`（均 `conforms to: public.plain-text`）。
2. 新增共享模块 `Sources/Shared/DocumentOpenSupport.swift`：
   - `DocumentContentTypes.readableContentTypes`：统一覆盖所有声明的 Markdown/TSV UTI、全部 15 个支持扩展名在 LaunchServices 中注册或动态生成的 UTI 以及 `.plainText`（保持 `net.daringfireball.markdown` 在首位且去重），由 `MarkdownDocument` 和 `WelcomeView` 共享。
   - `DocumentOpenSupport.resolve(_:)`：使用 `URL(resolvingAliasFileAt:options: [.withoutUI, .withoutMounting])` 解析绝对/相对/多级符号链接与 Finder 替身；断链解析为目标路径以便 AppKit 返回准确的 `fileReadNoSuchFile`（260）；安全处理循环链接与不存在路径。
   - `DocumentOpenSupport.extractDocumentReadFailure(from:)` / `failureReason(for:url:)` / `captureOpenFailure(_:for:scope:)` / `presentOpenFailure(_:for:recovery:)`：复用底层 `DocumentReadFailure`（保留 `.fileTooLarge` 与原始 incident），并按白名单设置 `.invalidInput` / `.resourceUnavailable` / `.operationFailed`（不泄露任何路径、文件名或原始 UTI）。
3. 接入 `MarkdownDocument`、`WelcomeView`、`AppDelegate.handleURLEvent`、`RecentDocumentCommands`、`ReadingJourneyStore`、`MarkdownWebView.handleLinkClick`、`UpdateRestorationManager`。
4. TDD：先编写并运行失败用例，再实施修复，通过完整单测、Release/Debug 构建及真实 `DocumentGroup` 探针验证。
5. 本次修复解决了已复现的 UTI 不匹配与符号链接/替身问题并改进诊断分类，但尚未发布且尚未获报告者确认具体触发文件；在 GitHub Issue #84 回复时需如实说明已发现并修复的根因与仍需确认的信息，不提前标记 `done` 或声称已彻底解决报告者个例。

## 验证记录（2026-12-18）

- **TDD 红绿闭环**：先新增 `Tests/MarkdownTests/DocumentOpenSupportTests.swift` 并运行，确认在缺少实现前编译/测试失败（Red）；完成实现后全部通过（Green）。
- **定向原生测试**：`DocumentOpenSupportTests`、`FileExtensionTests`、`ErrorIncidentTests`、`ReadingWorkflowTests`、`RecentDocumentHistoryTests`、`LinkNavigationTests` 共 101 项测试全部通过，0 失败。
- **全量原生测试**：`xcodebuild test -project FluxMarkdown.xcodeproj -scheme Markdown -configuration Debug -destination 'platform=macOS,arch=arm64' MACOSX_DEPLOYMENT_TARGET=12.0 -skip-testing:MarkdownTests/RenderBenchmarkTests` 结果 **557 passed, 0 failed, 4 skipped**。
- **Release 构建与校验**：`make app CONFIGURATION=Release LOCAL_DEPLOYMENT_TARGET=12.0` 编译成功，无新增编译告警；`plutil -lint Sources/Markdown/Info.plist` 通过；`python3 scripts/tests/macports-export.test.py`（2/2）通过。
- **真实 SwiftUI `DocumentGroup` 端到端探针**（直接编译生产文件 `Sources/Markdown/MarkdownDocument.swift`、`Sources/Shared/*.swift` 与 `Sources/Markdown/Info.plist`）：全部 24 项断言通过：
  - `defaultType == "net.daringfireball.markdown"`。
  - `documentClass(forType:)` 对 `net.daringfireball.markdown`、`public.markdown`（本机被 Microsoft Word 注册且无 `public.plain-text` 继承）、`net.ia.markdown`、`com.fluxmarkdown.*`、`public.tab-separated-values-text`、`public.plain-text` 均非空，且 `makeDocument(ofType:)` 对三者均成功。
  - 绝对符号链接、相对符号链接、Finder 替身经 `DocumentOpenSupport.resolveForOpening` 后均可由 `NSDocumentController.openDocument` 正常打开。
  - 断开的符号链接返回 `NSCocoaErrorDomain:260 → 260 → NSPOSIXErrorDomain:2` 且分类为 `resourceUnavailable`（不再误报 `256 → 256`）。
  - 非法 UTF-8 文件保留原 `DocumentReadFailure`（`.fileRead` + `NSCocoaErrorDomain:261` + `invalidInput`）；超过 32 MiB 的文件保留 `.fileTooLarge` + `NSCocoaErrorDomain:263` + `invalidInput`（不再被降级为 `.fileRead` 或二次捕获）。
  - 目录与不支持类型（`.pdf`）分类为 `invalidInput`，报告不含文件名或路径。
- **边界说明**：本地工具链为 Xcode 27.3，验证时按 `scripts/check-build-toolchain.sh` 约定显式传入 `LOCAL_DEPLOYMENT_TARGET=12.0`，未改动 `project.yml` 的 macOS 11.0 产品最低版本；macOS 14.8.5 实机与报告者原文件尚未验证，故 Issue #84 保持开放、暂不加 `done` 标签。
