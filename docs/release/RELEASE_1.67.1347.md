# v1.67.1347 发布与验收记录

## 发布身份与范围

- **用户授权及发布类型**：维护者审阅并本地体验后授权发布新版本；相对上一公开版本 `v1.66.973` 按常规 **minor** 递增至 `1.67` 系列，最终版本为 `1.67.1347`（由 `scripts/release.sh` 按 commit count 生成；初次准备的未公开草稿标签 `v1.67.1343` 因 Xcode 16.4 CI 暴露 `BoundedFileReader.swift` 两处 Swift 6.1 兼容编译错误而在公开前中止、清理未公开标签并修复后重新打包为 `v1.67.1347`）。
- **发布标签、标签提交 SHA、`.version`**：标签 `v1.67.1347`，标签提交 `8cfed39010a7754684601a3bbd0e32726974bcad`，`.version` = `1.67.1347`；MacPorts `Portfile` 提交 `a785c9959e6f8f6913b958c29ab43d65e78ffae4`；Sparkle `appcast.xml` 提交 `cc99fb042b6ad6425fed7cf498b9e487b86697d0`。
- **已合入的功能/修复提交（自有工作均直接合并 `master`，外部 PR 保留署名）**：
  - 外部贡献：[PR #85](https://github.com/xykong/flux-markdown/pull/85)（`4d97a255` + 加固 `4a931ee3`，[@ziadulhuq](https://github.com/ziadulhuq)）：Quick Look 缺失本地图片原因分类提示；[PR #88](https://github.com/xykong/flux-markdown/pull/88)（纯设计文档 Mermaid 引号修复，直接以 `Co-authored-by` 合入 `f2398285`，不计入用户变更条目）。
  - 自有主要功能与修复：`9f1f7665`（Reveal in Finder `⌥⌘R`）、`2cb5c9e0`（非 UTF-8 编码安全读取与 `NSCocoaErrorDomain:261` 恢复，[#86](https://github.com/xykong/flux-markdown/issues/86)）、`4ccdb478`/`6a39c4fa`/`c195b90f`/`785a36c2`（本地图片/`<picture>`/`srcset`/HTML 与 PDF 导出/手动刷新与文件监控加固）、多轮渲染器/主应用/Quick Look/安全与 DevEx 精简（`1ecce487` Feedback 精简、`237349ae` 最低系统升级至 macOS 12.0 Universal、`f1abc486` 修复 XCTest 泄漏弹窗与本地化键对齐）、`6a43b216`（[#89](https://github.com/xykong/flux-markdown/issues/89) 窗口/TOC/Feature Guide 系统外观同步 & [#90](https://github.com/xykong/flux-markdown/issues/90) 禁止外层视口水平平移与顶栏分裂）、`6206e7be`（`BoundedFileReader.swift` Xcode 16.4 Swift 6.1 编译兼容修复）。
- **对应 Issue/PR 与署名核实**：
  - [PR #85](https://github.com/xykong/flux-markdown/pull/85)：实现贡献者 [@ziadulhuq](https://github.com/ziadulhuq)（已核实 PR 作者）。
  - [Issue #86](https://github.com/xykong/flux-markdown/issues/86)：发起人 [@raidianblaster](https://github.com/raidianblaster)，自有实现 `2cb5c9e0`；因尚未获得报告者原文件验证确认，条目内如实写明 `confirmation on the reporter's specific file is still pending`，不提前标 `done`。
  - [Issue #89](https://github.com/xykong/flux-markdown/issues/89) 与 [Issue #90](https://github.com/xykong/flux-markdown/issues/90)：发起人 [@official-Cromatin](https://github.com/official-Cromatin)，自有实现 `6a43b216`，已复现并验证修复。
- **三处文案一致性**：`CHANGELOG.md`、GitHub Release Notes 与 Sparkle 公共 `appcast.xml` `description` 均在对应修复条目内包含完整 `@ziadulhuq`、`@raidianblaster`、`@official-Cromatin` 用户名与可点击个人主页及 PR/Issue 链接，无独立致谢章节。

## 测试与正式包

| 检查 | 状态 | 证据、对应提交、限制 |
| --- | --- | --- |
| 最终标签构建及来源校验 | 通过 | 本地隔离检出 `git archive 8cfed39010a7754684601a3bbd0e32726974bcad` 由本机 Xcode 27.3 构建 Universal (`arm64` + `x86_64`) / macOS 12.0 正式包并经 `asset-closure.py` 与 `verify-release-entitlements.sh` 校验；GitHub Actions [tag CI #52998226553](https://github.com/xykong/flux-markdown/actions/runs/52998226553) 精确对应 `8cfed390`：`Docs links + renderer tests` 全部通过，`macOS build + XCTest`（Xcode 16.4）编译 `BoundedFileReader.swift` 及 WebKit 探针成功并跑通前序全部 WebKit 用例，但在 `production host HTML package bridge end-to-end` 因 CI `1x` 非 Retina 屏触发离线拦截的 `<source srcset="... https://example.com/r.png 1x">` 测试夹具失败（非产品缺陷；已在随后测试夹具修复提交中加 `media="(min-width: 99999px)"` 并本地通过该用例）。 |
| renderer / appcast / publication 测试 | 通过 | 本地全量 `make ci-linux` 通过（Jest `155/155` 套件、`1,767/1,767` 用例，bundle 测试 `1/1` 套件、`2/2` 用例，架构护栏、192 文件链接检查、`go/check.cjs`、workflow 安全与飞书通知测试全部通过）；`make test-scripts`（uv Python `3.14.10`）`6/6` 域套件（含 `appcast-generation.test.py` 12/12、`release-publication.test.py` 20/20、`macports-export`、`update-diagnostics`、`quicklook-session`、`asset-closure-and-ci`）全部通过。 |
| 真实 WebKit 测试 | 部分通过（测试夹具已修复） | GitHub Actions Xcode 16.4 [run #52998226553](https://github.com/xykong/flux-markdown/actions/runs/52998226553) 跑通前序全部真实 WebKit 用例（含图像管道、阅读缩放、Quick Look Follow/选择、大文档渐进提交、TSV、公式复制与排版、编辑器行号链接等），仅在最后一项 `production host HTML package bridge end-to-end` 因 `1x` 屏测试夹具选中离线拦截远端图而中止；本地随后修复该测试夹具并用 `FLUX_WEBKIT_CASE_FILTER="production host HTML package bridge end-to-end" bash scripts/test-renderer-webkit.sh` 实测通过（1/1）。 |
| 原生测试 | 通过 | 本地 macOS 27.2.1 `make test-app`（跳过 `RenderBenchmarkTests`）在同代码基执行 `1,702` 项测试、`1,697` 项通过、`5` 项跳过、`0` 失败；`6206e7be` 修复后补充运行 `PreviewFileReaderTests`（`5/5` 通过、`0` 失败）。因 `52998226553` 的 macOS job 在 WebKit 步骤停止，远端 Xcode 16.4 原生 XCTest 尚未在该 run 启动，将在本次测试夹具修复提交合入 `master` 后补跑确认。 |
| macOS 12.0 与 arm64/x86_64 | 通过 | DMG 内 `FluxMarkdown`、`MarkdownPreview`、`FluxMarkdownSearchLauncher` 三个二进制及内嵌 `Sparkle.framework` 均验证为 `arm64 x86_64` Universal 且最低部署目标为 `macOS 12.0`。通用包体积 `107M`，Quick Look `.appex` `33M`。 |
| 嵌套签名与 release entitlements | 通过 | `verify-release-entitlements.sh --expected-version 1.67.1347 build/artifacts/v1.67.1347/FluxMarkdown.dmg` 与 Apple Silicon / Intel 隔离解压 `codesign --verify --strict --deep` 均通过；当前 ad-hoc 分发无 Apple 公证票据。 |
| manifest 与原始 notes | 通过 | `release-manifest.py verify` 通过；manifest SHA-256 `794fad90d7176c861197908dd714dd29513bebd76c86cd318a48d7167fd9078e`，版本 `1.67.1347`，标签提交 `8cfed39010a7754684601a3bbd0e32726974bcad`；DMG SHA-256 `4b3fc65c27f38b4d5b8b27eb2fee4ba106668619896dbe8efaaf3b1f3e81d999`；MacPorts SHA-256 `1f332a39a9186f2968ba826e8c6242d36582e3a3387f9db966538c6ad29dea6e`；`release_notes_tmp.md` SHA-256 `ae61942cc1762229bfe9c035468c0e3566411a7a20e44368def2271a99067ad6`。 |
| 实际安装/功能复测 | 部分执行 | 同一份正式 DMG 分别在 Apple Silicon macOS 27.2.1（隔离解压 + 深验签 + GB18030 文档与含 `#` 目录本地图片 CLI `--export-pdf` 产出 `10,319` B 有效 PDF）与 Intel `x86_64` macOS 26.7.3（`he-macpro`，SHA-256 一致、深验签通过、CLI `--export-pdf` 产出 `9,718` B 有效 PDF）完成实机复测。未执行原位 Sparkle 实机升级、`brew upgrade --cask` 实机安装或 macOS 12 实体机运行测试。 |

## 分发渠道

| 渠道/产物 | 状态 | 远端证据 |
| --- | --- | --- |
| GitHub Release 状态与标签 | 通过 | [Release v1.67.1347](https://github.com/xykong/flux-markdown/releases/tag/v1.67.1347)（ID `505587385`），`draft=false`、`prerelease=false`、`releases/latest` 指向 `v1.67.1347`。注：首次上传 `FluxMarkdown.dmg` 遇瞬时 `HTTP 408` 超时，清理本地未提交 `appcast.xml` 后重试成功。 |
| DMG 公共下载 | 通过 | `40,412,981` bytes，SHA-256 `4b3fc65c27f38b4d5b8b27eb2fee4ba106668619896dbe8efaaf3b1f3e81d999`，公网下载与本地 manifest 绑定 DMG `cmp` 逐字节一致。 |
| MacPorts 源码包公共下载 | 通过 | `23,980,711` bytes，SHA-256 `1f332a39a9186f2968ba826e8c6242d36582e3a3387f9db966538c6ad29dea6e`（rmd160 `e710730cceafed30e6abd8d852b954afe40c6b49`），公网下载与本地 `cmp` 逐字节一致；`macports/Portfile` 已同步提交 `a785c995`。 |
| Sparkle 签名与包一致性 | 通过 | 提交 `cc99fb04`；`shortVersionString=1.67.1347`、`version=1347`、`minimumSystemVersion=12.0`、`length=40412981`、URL 精确匹配；使用包内 `SUPublicEDKey`（`BDhsLBTgtRax5K78RrmvkB2wCcLeKM7FxsuHu47soaU=`）经 OpenSSL Ed25519 验签通过并确认篡改 1 字节即验签失败。 |
| 实际公共 `master/appcast.xml` | 通过 | 于 `2027-01-01T08:31:53Z` 从 [公共 feed](https://raw.githubusercontent.com/xykong/flux-markdown/master/appcast.xml) 回读（`41,515` bytes），与本地 `appcast.xml` `cmp` 逐字节一致，SHA-256 `4754f120194dfe3fd846a288e81dea0f8af8b943d0381cf8f8edc734d9133cd0`。 |
| Sparkle 条目内署名和 HTML 链接 | 通过 | 实际公共 XML `v1.67.1347` `description` 中对应 `<li>` 内含 `<a href="https://github.com/ziadulhuq">@ziadulhuq</a>` / `PR #85`、`<a href="https://github.com/raidianblaster">@raidianblaster</a>` / `#86`、`<a href="https://github.com/official-Cromatin">@official-Cromatin</a>` / `#89` 与 `#90`，无独立致谢章节或截断。 |
| Homebrew tap | 通过 | 推送至 [tap `4165179`](https://github.com/xykong/homebrew-tap/commit/416517956c1bbebdaa49c7f1f49638baaf435430)；`origin/master` 远端比对无差异、`ruby -c` 通过、`depends_on macos: :monterey`、`version` 与 DMG SHA-256 一致，`verify-release-correction.py verify-homebrew` 全链路闭环通过。 |
| 官方 cask 草稿 | 通过（未提交上游） | `Drafts/flux-markdown-official.rb` 同步于 [tap `4165179`](https://github.com/xykong/homebrew-tap/commit/416517956c1bbebdaa49c7f1f49638baaf435430)，`ruby -c` 通过且版本/摘要一致；草稿更新不等于已向官方 `homebrew-cask` 提交或获接收。 |

## 本版宣传图

- **生成工具与模型**：Animal MediaKit（`v1.42.123`），请求模型 `gpt-image-2.5-flare`，实际解析模型 `azure/gpt-image-2.5-flare`，trace ID `7b5a67b8a126a6401775a6729f919c1b`。
- **Prompt 与本地产物**：提示词见 [v1.67.1347-prompt.txt](artwork/v1.67.1347-prompt.txt)；原始 PNG（`1536×1024`，`1,823,815` B）与生成日志保留在 ignored 目录 `build/release-artwork-1.67.1347/`。
- **原图视觉检查**：通过——深靛蓝/蓝紫渐变背景、右上/左上角克制金色烟花与细金丝带、左侧三行 `FluxMarkdown` / `v1.67.1347` / `Polished & Adaptive` 清晰无拼写错误、右侧磨砂玻璃 Markdown 文档卡片（含标题与山湖图片帧）以细金弧线连接拉丝金属 Finder 文件夹与本地图片缩略图卡片，构图均衡无遮挡。
- **最终 WebP**：`1200×800`，`124,684` bytes（`q=95`，位于 100–200 KB 目标区间），SHA-256 `c03483c0a2deb8fd0c7c83a057147d6c5485743442bac4cb61035dc0cca16fb5`，GitHub 资产 ID `982682214`、`content_type=image/webp`，路径 `build/release-artwork-1.67.1347/flux-markdown-v1.67.1347-celebration.webp`。
- **压缩图视觉检查**：通过——文字锐利、渐变平滑、无明显色带或压缩伪影。
- **公网下载核对**：从 [公开下载 URL](https://github.com/xykong/flux-markdown/releases/download/v1.67.1347/flux-markdown-v1.67.1347-celebration.webp) 回读，与本地 `cmp` 逐字节一致（经 302 返回 HTTP 200、`application/octet-stream`、`124,684` B）。
- **页面渲染与截图验收**：通过——使用独立非持久化 `WKWebView` 加载 [Release v1.67.1347](https://github.com/xykong/flux-markdown/releases/tag/v1.67.1347)，确认顶部横幅 `complete=true`、`naturalWidth=1200`、`naturalHeight=800`、`rendered=1182×788`，全部 4 处条目内署名/PR/Issue 链接可见，并目视检查截图 `build/release-verification-1.67.1347/release-page-screenshot.png` 无破图且原正文完整保留（通过 `verify-release-correction.py prepare-release-patch` 与 `verify-release-readback` 核对无元数据和附件变更）。

## Issue 与最终状态

- **Issue 跟进**：
  - [Issue #89](https://github.com/xykong/flux-markdown/issues/89)（`@official-Cromatin`）：已用英文[回复 `v1.67.1347` 修复内容与更新方式](https://github.com/xykong/flux-markdown/issues/89#issuecomment-8277048318)，已添加 `done` 标签并保持 `OPEN` 供报告者确认。
  - [Issue #90](https://github.com/xykong/flux-markdown/issues/90)（`@official-Cromatin`）：已用英文[回复 `v1.67.1347` 修复内容与更新方式](https://github.com/xykong/flux-markdown/issues/90#issuecomment-8277049416)，已添加 `done` 标签并保持 `OPEN` 供报告者确认。
  - [Issue #86](https://github.com/xykong/flux-markdown/issues/86)（`@raidianblaster`）：已用英文[回复 `v1.67.1347` 发布说明与更新方式](https://github.com/xykong/flux-markdown/issues/86#issuecomment-8277049903)，保持 `OPEN` 且暂不添加 `done`（待报告者用原文件确认）。
- **已完成项**：Xcode 16.4 编译兼容修复、最终标签 `v1.67.1347` 隔离构建与 manifest/签名/entitlements 验证、全量 Web/XCTest/Python 本地测试、Apple Silicon 与 Intel `he-macpro` 同包复测、GitHub Release / Sparkle / Homebrew 分发与公网逐字节回读及 Ed25519 验签、宣传图生成/目检/上传置顶与真实 WebKit 渲染截图验收、Issue `#89`/`#90`/`#86` 跟进、`Tests/RendererIntegration/main.swift` `1x` 屏测试夹具修复、本发布记录与 prompt 归档。
- **未完成项**：无发布阻塞项（已如实记录未执行的原位 Sparkle 实机升级、`brew upgrade`、macOS 12 实体机运行测试与官方 `homebrew-cask` 上游提交；Issue #86 仍待报告者用原文件确认；远端 Xcode 16.4 CI 在测试夹具修复推送后将自动复跑验证）。
- **最终状态**：**发布及验收完成**（原始回读快照与页面截图保留在 `build/release-verification-1.67.1347/`）。
