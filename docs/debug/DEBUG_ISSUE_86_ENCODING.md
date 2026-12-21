# Issue #86：`[fileRead] Document could not be opened` (`NSCocoaErrorDomain:261`) 调查与修复

## 初始证据（2026-12-21）

- Issue：https://github.com/xykong/flux-markdown/issues/86
- 报告者：@raidianblaster；创建时间：`2026-12-21T01:47:39Z`；状态：OPEN，无评论。
- 正式版：`1.66.973` (build `973`)；本地基线 HEAD：`4953fea`。
- 环境：`arm64`，`macOS 27.3.0` (`26C62`)，`Source: app`，`uiLanguage: system`。
- Incident：`E181AC38-E248-4974-9693-CB5BD5F051D6`；发生时间：`2026-12-21T01:47:25Z`；报告采集时间：`2026-12-21T01:47:31Z`。
- 操作：`fileRead`，阶段：`failed`，错误链：`NSCocoaErrorDomain:261`（`NSFileReadInapplicableStringEncodingError`），分类：`Failure category: invalidInput`。
- Quick Look 诊断状态显示扩展已注册但未启用（`installedCopyRegistered: true`，`installedCopyEnabled: false`，`signature: valid`）；`quicklook` 标签系自动分类器因报告附带 Quick Look 检查块而误打，已移除。
- 报告未附带用户备注、扩展名或编码信息，尚不能确认报告者具体文件的原始编码或是否为二进制/损坏文件。

## 根因定位

全仓唯一能产生 `Source: app` + `Operation: fileRead` + 单层 `NSCocoaErrorDomain:261` + `Failure category: invalidInput` 的路径是 `Sources/Markdown/MarkdownDocument.swift` 中的 `MarkdownDocument.load(from:contentType:)`：
- 文件已通过 `NSDocumentController` 的 UTI 校验进入 `MarkdownDocument.load`；
- 非 TSV 文档与 TSV 文档此前均仅使用严格 UTF-8（`String(data: data, encoding: .utf8)` / `PreviewFileReader.decode`），导致任何合法的非 UTF-8 文本文件（如 Windows/PowerShell/Excel 常见的 UTF-16 LE/BE、Windows-1252、GB18030/GBK、Big5、Shift-JIS、EUC-JP、EUC-KR、Windows-1251）均直接报 `261` 失败；
- 主应用热重载（`MarkdownWebView.reloadFromDisk`）、Quick Look 预览/Follow（`PreviewFileReader.read` / `readTail`）、CLI `--export-pdf`（`CLIExporter.readInputOnce`）与反馈复现打包（`FeedbackReproduction.document`）存在同样限制；
- 同时，对仍无法解码的文件（如二进制或损坏 UTF-8），错误提示沿用了泛化的 UTF-8 文案、`DocumentReadFailure.errorCode` 降级为 `259`，且 `DocumentOpenSupport.recoveryAction` 未为 261 提供「在外部编辑器中打开」主恢复动作。

## 方案与实现

1. **新增共享安全多编码解码器 `DocumentTextDecoder`**（位于 `Sources/Shared/BoundedFileReader.swift`，天然覆盖主应用、Quick Look 扩展、SearchLauncher 与所有独立编译探针）：
   - **Unicode BOM 优先**：先判 4 字节 UTF-32 BE/LE BOM（`00 00 FE FF` / `FF FE 00 00`），再判 3 字节 UTF-8 BOM（`EF BB BF`，去除 BOM 避免破坏首行 YAML frontmatter/标题，且强制严格按 UTF-8 解码绝不回退为乱码），再判 2 字节 UTF-16 BE/LE BOM（`FE FF` / `FF FE`），并正确处理截断边界（奇数尾字节、拆断的 UTF-16 代理对、残缺 4 字节 UTF-32 标量）。
   - **保守的无 BOM UTF-16 检测**：仅在头部 4 KiB 含 `0x00`、奇偶字节位严格呈 ASCII+NUL 交错、无 `U+0000` 及二进制控制字符且全文严格 UTF-16 合法时识别，避免无 BOM UTF-16 被 UTF-8 误读为夹杂 `\0` 的文本，也避免 AppleDouble/PNG 等二进制文件误判。
   - **严格 UTF-8 快速路径**：普通 UTF-8 文件零额外扫描开销，保持既有行为与性能。
   - **单趟零拷贝扫描 + 有界样本检测常见传统编码**：单趟 `withUnsafeBytes` 拒绝二进制控制字符、记录首个非 ASCII 字节位置、检测纯 `0xFF` 哨兵字节及 UTF-8 多字节结构；在首个非 ASCII 字节附近截取不超过 64 KiB 的行/字符边界样本，用 `NSString.stringEncoding` 严格无损检测 `GB18030`、`Big5`、`Shift-JIS`、`EUC-JP`、`EUC-KR`、`Windows-1252`、`Windows-1251`，再对全文执行严格解码（截断模式下允许剥离末尾 1–3 字节不完整多字节字符）。
   - **零乱码护栏**：
     - 若文件以合法 UTF-8 多字节序列为主（或非截断末尾为残缺 UTF-8 序列），拒绝回退到单字节编码（防止损坏 UTF-8 变成 `CafÃ©` / `ä¸­æ–‡` 乱码）；
     - 拒绝仅含 `0xFF` 的异常高字节与二进制控制字节；
     - 命中 `Windows-1251` 时校验连续西里尔词长，防止非西里尔字节误判。
2. **全链路接入与原始字节保护**：
   - `MarkdownDocument` 接入 `DocumentTextDecoder`，并将 `originalTSV` 扩展为 `originalData`，对所有非 UTF-8、带 BOM 或 TSV 文件保留原始字节，防止写回时静默改写用户原编码；
   - `PreviewFileReader.decode`、`PreviewFileReader.readTail`（含 UTF-16/UTF-32 大文件码元与行边界对齐）、`MarkdownWebView.reloadFromDisk`、`CLIExporter.readInputOnce` 与 `FeedbackReproduction.document` 全部统一接入。
3. **261 错误提示与恢复增强**：
   - `ErrorIncident` 新增 `isEncodingFailure` 与 `unsupportedEncodingGuidance`（6 种语言均在 `Markdown` 与 `MarkdownPreview` 双包本地化）；
   - `DocumentReadFailure.errorCode` 保留 `NSCocoaErrorDomain:261`（不再降级为 `259`）；
   - `DocumentOpenSupport.recoveryAction` 在已知目标文件路径的 261 失败场景优先提供可执行主动作 **Open in External Editor**。

## 验证记录（2026-12-21）

- **TDD 红绿闭环**：先新增 `Tests/MarkdownTests/DocumentTextDecoderTests.swift` 并运行，确认在实现前编译/测试失败（Red）；实现后定向及全量测试全部通过（Green）。
- **本地化语法校验**：全部 12 份 `Localizable.strings`（`Markdown` + `MarkdownPreview` × 6 语言）`plutil -lint` 全部 `OK`。
- **全量原生测试**：`xcodebuild test -project FluxMarkdown.xcodeproj -scheme Markdown -configuration Debug -destination 'platform=macOS,arch=arm64' MACOSX_DEPLOYMENT_TARGET=12.0 -skip-testing:MarkdownTests/RenderBenchmarkTests`：**578 executed, 0 failed, 4 skipped**（较基线新增 10 项编码与 261 恢复回归用例），修改文件零新增编译告警。
- **Release 构建与回归脚本**：
  - `make app CONFIGURATION=Release LOCAL_DEPLOYMENT_TARGET=12.0` 通过；
  - `python3 scripts/tests/macports-export.test.py`（2/2）通过；
  - `./scripts/test-feedback-follow-up.sh` 通过；
  - `./scripts/test-renderer-webkit.sh` 独立编译 `BoundedFileReader.swift` 与全部无头检查通过。
- **真实 Release CLI `--export-pdf` 端到端探针**（实测编译产物 + `PDFKit` 校验输出 PDF 文本）：
  - `utf16le.md`（UTF-16 LE BOM）、`gb18030.md`、`win1252.md`、`utf8bom.md`（含 YAML frontmatter）、`utf16_tsv.tsv`（Excel UTF-16 LE TSV）全部导出成功并包含预期多语言文本；
  - 损坏的 UTF-8 文件干净退出（`exit=1`）且不生成 PDF。
- **验收边界**：本地使用 Xcode 27.3 覆盖 `LOCAL_DEPLOYMENT_TARGET=12.0`（未改动 `project.yml` 的 macOS 11.0 最低版本）；尚未发布新版本，且尚未收到报告者 `@raidianblaster` 对其具体文件编码的确认，故 Issue #86 保持开放、不添加 `done` 标签。
