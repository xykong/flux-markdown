# v1.66.973 发布与验收记录

## 发布身份与范围

- **用户授权及发布类型**：维护者审阅并确认修复后授权发布上线；按常规 **minor** 递增为 `1.66.973`（由 `scripts/release.sh` 根据 commit count 生成）。
- **发布标签、标签提交 SHA、`.version`**：标签 `v1.66.973`，标签提交 `09d2e549a7d46f37f0718a0fabd5cdcdba73dcc6`，`.version` = `1.66.973`。
- **已合入的功能/修复提交（全部自有工作直接合并 `master`，无外部 PR）**：
  - `6b7dafd`：升级 `dompurify` 至 `3.5.1` 并修补传递依赖安全审计问题；
  - `1e2fc0a`、`0115ec3`、`92305db`：内部 CI Node 24 工作流升级、Homebrew 官方提交公证守卫与历史宣传图 prompt 补录（不计入用户变更条目）；
  - `69b6213`：针对 [Issue #84](https://github.com/xykong/flux-markdown/issues/84)（`NSCocoaErrorDomain:256 → NSCocoaErrorDomain:256`）补齐 `MarkdownDocument.readableContentTypes` / `WelcomeView` / `UTImportedTypeDeclarations` 中声明的 Markdown UTI（含 `public.markdown`、`net.ia.markdown` 等），并在主应用打开入口解析符号链接与 Finder 替身、保留底层 `DocumentReadFailure` 与白名单 `IncidentReason`；
  - `20b9765`：按 Codex（`gpt-6.3-astra` / `max`）复盘审计结果加固——POSIX `lstat`+`realpath` 优先解析并按 `(st_dev, st_ino)` 判环防止目录符号链接+`..` 误开旁邻文件、过滤包/目录/非文档 UTI、在读取 `FileWrapper.regularFileContents` 前守卫 `isRegularFile`、收窄 `writableContentTypes`、将路径解析与失败分类移至后台队列、修复 `ReadingJourneyStore` 替身键与过期失败回滚、修复 `MarkdownWebView.handleLinkClick` 过期回调与日志脱敏、增强剥离 `NSError` 的 `.fileTooLarge` 识别与 **Open in External Editor** 恢复、修复 CLI `--export-pdf` 符号链接读取与 `BoundedFileReader` 错误分类；
  - `9f11cb9`：准备 `CHANGELOG.md` 发布说明。
- **对应 Issue 与署名核实**：
  - [Issue #84](https://github.com/xykong/flux-markdown/issues/84)：发起人 [@hy200104](https://github.com/hy200104)（Butter），实现为自有提交 `69b6213` 与 `20b9765`。因报告尚未包含用户原文件具体触发路径，条目内如实写明「confirmation on the reporter's specific file is still pending」，不提前标 `done`。
  - [Issue #73](https://github.com/xykong/flux-markdown/issues/73)（`@syutheoria`）：仍缺少匿名公式复现材料，未归入本版修复、未标 `done`。
- **三处文案一致性**：`CHANGELOG.md`、GitHub Release Notes 与 Sparkle `appcast.xml` `description` 均在对应修复条目内包含 `[@hy200104](https://github.com/hy200104)` 与 `[#84](https://github.com/xykong/flux-markdown/issues/84)` 链接，无独立致谢章节。

## 测试与正式包

| 检查 | 状态 | 证据、对应提交、限制 |
| --- | --- | --- |
| 最终标签构建及来源校验 | 通过 | [Release build #50249753584](https://github.com/xykong/flux-markdown/actions/runs/50249753584)（固定 Xcode 16.4）、[master push CI #50249747385](https://github.com/xykong/flux-markdown/actions/runs/50249747385) 与 [tag CI #50249753948](https://github.com/xykong/flux-markdown/actions/runs/50249753948) 均精确对应 `09d2e549a7d46f37f0718a0fabd5cdcdba73dcc6`。注：tag CI `#50249753948` 首次运行在 `Test production renderer in WebKit` 的 `editor-style line references` 出现偶发超时/空 payload 失败（同提交 `#50249747385` 与 `#50249753584` 均一次通过），针对失败 job 重跑后全部通过，首次失败已非阻塞。 |
| renderer / appcast / publication 测试 | 通过 | 本地与标签 CI 均运行 83 套件 / 802 项 Jest 全部通过；本地运行 `appcast-generation.test.py`（5/5）、`release-publication.test.py`（5/5）、`macports-export.test.py`（2/2）、`update-diagnostics.test.py`（10/10）、`workflow-security.test.cjs`（5/5）及 `scripts/check-links.sh` 均通过。 |
| 真实 WebKit 测试 | 通过 | Release build `50249753584`、master CI `50249747385` 与重跑后 tag CI `50249753948` 中 65/65 项生产渲染器真实 WebKit 用例全部通过（`PASS all 65 real WebKit cases`）。 |
| 原生测试 | 通过 | Release build `50249753584` 与 master CI `50249747385` 远端 Xcode 16.4 `MarkdownTests` 均执行 568 项、563 项通过、5 项跳过、0 失败；本地 macOS 27.2.1（`LOCAL_DEPLOYMENT_TARGET=12.0`）执行 568 项、564 项通过、4 项跳过、0 失败（跳过渲染基准）。 |
| macOS 11 与 arm64/x86_64 | 通过 | DMG 内 `FluxMarkdown`、`MarkdownPreview`、`FluxMarkdownSearchLauncher` 三个二进制均验证为 `x86_64 arm64`，双架构 `minos` 均为 `11.0`。通用包体积 `84M`，Quick Look `.appex` `23M`。 |
| 嵌套签名与 release entitlements | 通过 | `verify-release-entitlements.sh build/artifacts/FluxMarkdown.dmg` 与隔离解压后 `codesign --verify --strict --deep` 均通过（Apple Silicon 与 Intel 两侧均验签通过）；当前 ad-hoc 分发无 Apple 公证票据。 |
| manifest 与原始 notes | 通过 | `release-manifest.py verify` 通过；版本 `1.66.973`，提交 `09d2e549a7d46f37f0718a0fabd5cdcdba73dcc6`；DMG SHA-256 `6eff0514a08a049dfc522592d48f5ea1b2d17942b0ad80285a17657609d9164b`；MacPorts SHA-256 `8a2deabaa77a6cc409cce0acedc41680c4a2bc83f358204f12c930ee0d1967a7`；`release_notes_tmp.md` SHA-256 `af1423522c798a764fcc333f2753acc122ace3aa16765ed05332e9eb4b5aa28f`。 |
| 实际安装/功能复测 | 部分执行 | 同一份正式 DMG 分别在 Apple Silicon macOS 27.2.1（隔离解压后对目录符号链接+`..` H1 布局执行 CLI `--export-pdf`，于 `entry/link.pdf` 生成 1 页 / 26 字符 / `8,742` B PDF 且含 `TargetToken166`、不含旁邻 `DecoyToken999`）与 Intel `x86_64` macOS 26.7.3（`he-macpro`，SHA-256 一致、严格深签名通过、同一 H1 符号链接导出 1 页 / 26 字符 / `8,560` B PDF 且含 `IntelTarget166`、不含 `DecoyToken999`）完成复测。未执行原位 Sparkle 升级、`brew upgrade` 实机命令、macOS 14.8.5 实机复现或 macOS 11 运行时测试（macOS 11 运行时不阻塞发布，按 2026-11-09 维护者决定）。 |

## 分发渠道

| 渠道/产物 | 状态 | 远端证据 |
| --- | --- | --- |
| GitHub Release 状态与标签 | 通过 | [Release v1.66.973](https://github.com/xykong/flux-markdown/releases/tag/v1.66.973)，`draft=false`、`prerelease=false`、`releases/latest` 指向 `v1.66.973`。 |
| DMG 公共下载 | 通过 | `33,402,457` bytes，SHA-256 `6eff0514a08a049dfc522592d48f5ea1b2d17942b0ad80285a17657609d9164b`，公网下载与本地 `cmp` 逐字节一致。 |
| MacPorts 源码包公共下载 | 通过 | `21,170,524` bytes，SHA-256 `8a2deabaa77a6cc409cce0acedc41680c4a2bc83f358204f12c930ee0d1967a7`，公网下载与本地 `cmp` 逐字节一致；`macports/Portfile` 已同步提交 `69367c0`。 |
| Sparkle 签名与包一致性 | 通过 | 提交 `878c47f`；`shortVersionString=1.66.973`、`version=973`、`minimumSystemVersion=11.0`、`length=33402457`、URL 精确匹配；使用包内 `SUPublicEDKey` 验证 `edSignature` 通过并确认篡改 1 字节即验签失败。 |
| 实际公共 `master/appcast.xml` | 通过 | 从 [公共 feed](https://raw.githubusercontent.com/xykong/flux-markdown/master/appcast.xml) 回读与本地 `cmp` 逐字节一致，SHA-256 `1ea82d3ba357247df2ddb50188040ff6ff7c8ebc45e0bc24c74b3a6e391670c0`。 |
| Sparkle 条目内署名和 HTML 链接 | 通过 | 实际公共 XML `description` 中 `<li>` 内含 `<a href="https://github.com/hy200104">@hy200104</a>` 与 `<a href="https://github.com/xykong/flux-markdown/issues/84">#84</a>`，无独立致谢章节、无截断或原始 Markdown。 |
| Homebrew tap | 通过 | 推送至 [tap `aa5a18f`](https://github.com/xykong/homebrew-tap/commit/aa5a18fbb378454473f6605cfe22ce3d8da01021)；`origin/master` 远端比对无差异、`ruby -c` 通过、`version` 与 DMG SHA-256 一致。 |
| 官方 cask 草稿 | 通过（未提交上游） | `Drafts/flux-markdown-official.rb` 同步于 [tap `aa5a18f`](https://github.com/xykong/homebrew-tap/commit/aa5a18fbb378454473f6605cfe22ce3d8da01021)，`ruby -c` 通过且版本/摘要一致；草稿更新不等于已向官方 `homebrew-cask` 提交或获接收。 |

## 本版宣传图

- **生成工具与模型**：Animal MediaKit（`v1.42.123`），请求模型 `gpt-image-2.5-flare`，实际解析模型 `azure/gpt-image-2.5-flare`，trace ID `650b4f21de2c81cab6221ca9a7764f55`。
- **Prompt 与本地产物**：提示词见 [v1.66.973-prompt.txt](artwork/v1.66.973-prompt.txt)；原始 PNG（`1536×1024`，`1,878,270` B）与日志保留在 ignored 目录 `build/release-artwork-1.66.973/`。
- **原图视觉检查**：通过——深靛蓝/蓝紫渐变背景、右上/左上角克制金色烟花与底部细金丝带、左侧 `FluxMarkdown` / `v1.66.973` / `Seamless Opening` 三行清晰无拼写错误、右侧磨砂玻璃与拉丝金属 Markdown 文档卡片以三条细金弧线连接右侧链接/替身/文档卡片，无遮挡和多余文字。
- **最终 WebP**：`1200×800`，`133,178` bytes（`q=95`，位于 100–200 KB 目标区间），SHA-256 `5b7242484de920b1f50738583f6ebb90c3d612df0c35292746bd0688e38c5a60`，GitHub 资产 ID `899996446`、`content_type=image/webp`，路径 `build/release-artwork-1.66.973/flux-markdown-v1.66.973-celebration.webp`。
- **压缩图视觉检查**：通过——文字锐利、背景渐变平滑、无明显色带或压缩伪影。
- **公网下载核对**：从 [公开下载 URL](https://github.com/xykong/flux-markdown/releases/download/v1.66.973/flux-markdown-v1.66.973-celebration.webp) 回读，与本地 `cmp` 逐字节一致（经 302 跳转返回 HTTP 200、`application/octet-stream`、`133,178` B）。
- **页面渲染与截图验收**：通过——使用真实 WebKit 加载 [Release v1.66.973](https://github.com/xykong/flux-markdown/releases/tag/v1.66.973) 页面，确认顶部横幅 `complete=true`、`naturalWidth=1200`、`naturalHeight=800`、`rendered=1182×788`、`@hy200104` 与 `#84` 署名可见，并目视检查截图 `build/release-verification-1.66.973/release-page-screenshot.png` 无破图且原正文完整保留。

## Issue 与最终状态

- **Issue 跟进**：[Issue #84](https://github.com/xykong/flux-markdown/issues/84) 已用英文[回复 `v1.66.973` 发布内容与更新方式](https://github.com/xykong/flux-markdown/issues/84#issuecomment-7834268573)；回读确认保持 `OPEN` 且未提前添加 `done` 标签（待 `@hy200104` 用原文件验证确认）。
- **已完成项**：Codex 复盘加固、`CHANGELOG.md` 内联署名准备、Xcode 16.4 正式标签构建与全量 CI/WebKit/XCTest 验证、Apple Silicon 与 Intel `he-macpro` 同包复测、GitHub / Sparkle / Homebrew 分发与公网逐字节回读和 Ed25519 验签、宣传图生成/目检/置顶与真实浏览器渲染验收、Issue #84 跟进、本发布记录归档。
- **未完成项**：无（适用发布门禁全部通过；未执行的项目——原位 Sparkle 升级、`brew upgrade`、macOS 14.8.5 实机复测、官方 `homebrew-cask` 上游提交与 macOS 11 运行时——及 Issue #84 仍待报告者验证已在上方如实记录）。
- **最终状态**：**发布及验收完成**（原始回读快照与页面截图保留在 `build/release-verification-1.66.973/`）。
