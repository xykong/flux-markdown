# v1.68.1356 发布与验收记录

## 发布身份与范围

- **用户授权及发布类型**：维护者明确授权修复 [Issue #91](https://github.com/xykong/flux-markdown/issues/91) 并按常规 **minor** 发布新版本；相对上一公开版本 `v1.67.1347` 递增至 `1.68` 系列，最终版本为 `1.68.1356`（由 `scripts/release.sh` 按 commit count 生成）。
- **发布标签、标签提交 SHA、`.version`**：标签 `v1.68.1356`，标签提交 `5691f433fc065d1b5004dfbc04708c88760d90aa`，`.version` = `1.68.1356`；MacPorts `Portfile` 提交 `917cae050992be3bb34244b9417e185bad259ed4`；Sparkle `appcast.xml` 提交 `74a3482da382209deb814fc03a1a7f833311f65d`。
- **已合入的功能/修复提交（自有工作直接合并 `master`，无 PR）**：
  - `e745aa5d`（[Issue #91](https://github.com/xykong/flux-markdown/issues/91)）：修复 `Sources/Markdown/QuickLookRegistration.swift` 在 Homebrew 升级卸载 `/Applications/FluxMarkdown.app` 瞬间被 LaunchServices 返回的其他应用角色回退（如 `.editor` = Xcode、`.viewer` = calibre，而持久化 `LSHandlers` 已明确 `LSHandlerRoleAll == com.xykong.Markdown` 且无冲突特定角色偏好）误判为用户主动分拆配置导致 `editor-restore-unconfirmed` 的问题；为 `v1.67.1347` 遗留的受污染活跃修复账本增加启动自愈与 `--reconcile-editor-state` 自愈，避免后续升级继续因 `repair-startup-recovery-unresolved` 死锁；修复 `scripts/install-flux-markdown.sh` 在无 `previous.app` 时误报 `previous application restored` 的日志文案。
  - `6318c9cb`：将 `Sources/MarkdownPreview/PreviewViewController.swift` 与 `Sources/Markdown/MarkdownWebView.swift` 两处 Swift 6.2 专用 `weak let` 替换为 `weak var`，恢复 Xcode 16.4 / Swift 6.1 源码构建兼容（含 MacPorts 源码编译与 GitHub Actions macOS CI）。
  - 工程与发布流水线加固（不列入用户变更条目）：`90915ab8`、`958e4eb6`（CI 1x 无头虚拟机真实 WebKit 集成测试夹具修复，已在 CI run `#53127593550` 实测通过）、`85862cc2`（发布脚本 `--yes`/`--non-interactive`、`git --no-pager diff` 防 PTY 分页器阻塞与 `generate-appcast.sh` DerivedData `sign_update` SHA-256 去重）。
- **对应 Issue 与署名核实**：
  - [Issue #91](https://github.com/xykong/flux-markdown/issues/91)：发起人 [@MichielMak](https://github.com/MichielMak)（已通过 `gh issue view 91` 核实作者与诊断报告），自有实现 `e745aa5d`。
- **三处文案一致性**：`CHANGELOG.md`、GitHub Release Notes 与 Sparkle 公共 `appcast.xml` `description` 均在对应修复条目内包含完整 `@MichielMak` 用户名与可点击个人主页及 `#91` 链接，无独立致谢章节。

## 测试与正式包

| 检查 | 状态 | 证据、对应提交、限制 |
| --- | --- | --- |
| 最终标签构建及来源校验 | 通过 | 本地隔离检出 `git archive 5691f433fc065d1b5004dfbc04708c88760d90aa` 由本机 Xcode 构建 Universal (`arm64` + `x86_64`) / macOS 12.0 正式包并经 `asset-closure.py` 与 `verify-release-entitlements.sh` 校验。GitHub Actions [tag CI #53169991638](https://github.com/xykong/flux-markdown/actions/runs/53169991638)（`5691f433`）与 [code CI #53169963956](https://github.com/xykong/flux-markdown/actions/runs/53169963956)（`6318c9cb`）的 `Docs links + renderer tests` 均已通过；记录生成时远端 Xcode 16.4 `macOS build + XCTest` 仍在队列/执行中，未预填通过。 |
| renderer / appcast / publication 测试 | 通过 | 本地 `make check-fast` 在 `6318c9cb` 通过（`tsc`、架构护栏、193 文件内链检查、`go/check.cjs`、60/60 workflow 与飞书通知测试）；GitHub Actions [run #53169991638](https://github.com/xykong/flux-markdown/actions/runs/53169991638) 的 `Docs links + renderer tests` 全套通过（含完整 renderer Jest/bundle/资产闭环验证）；脚本测试：`Tests/scripts/test-vendor-installer.py`（5/5 通过，覆盖 `install-flux-markdown.sh` 修复），完整 6/6 Python 套件（`make test-scripts`，含 `appcast-generation.test.py` 15/15 与 `release-publication.test.py` 22/22）已在脚本最后修改提交 `85862cc2` 全量通过。 |
| 真实 WebKit 测试 | 待远端 CI 完结（前置同类代码基已通过） | 本次未修改 `web-renderer/`；同渲染器代码基在 [run #53127593550](https://github.com/xykong/flux-markdown/actions/runs/53127593550) 真实 WebKit 套件全部通过；`6318c9cb` 的远端 WebKit + XCTest（[run #53169963956](https://github.com/xykong/flux-markdown/actions/runs/53169963956)）正在运行中。 |
| 原生测试 | 通过（本地） | 本地 macOS 27.2.1 `make test-app`（跳过 `RenderBenchmarkTests`）在 `6318c9cb` 执行 `1,704` 项测试、`1,699` 项通过、`5` 项跳过、`0` 失败（含 `QuickLookRegistrationTests` 新增的 Issue #91 缺席应用回退忽略、受污染账本自愈及负向防回归用例）。远端 Xcode 16.4 原生 XCTest 尚在运行/排队中。 |
| macOS 12.0 与 arm64/x86_64 | 通过 | DMG 内 `FluxMarkdown`、`MarkdownPreview`、`FluxMarkdownSearchLauncher` 三个二进制及内嵌 `Sparkle.framework` 均验证为 `arm64 x86_64` Universal 且最低部署目标为 `macOS 12.0`。通用包体积 `107M`，Quick Look `.appex` `33M`。 |
| 嵌套签名与 release entitlements | 通过 | `verify-release-entitlements.sh --expected-version 1.68.1356 build/artifacts/v1.68.1356/FluxMarkdown.dmg` 与 Apple Silicon / Intel 隔离解压 `codesign --verify --strict --deep` 均通过；当前 ad-hoc 分发无 Apple 公证票据。 |
| manifest 与原始 notes | 通过 | `release-manifest.py verify` 通过；manifest SHA-256 `0ec4aae9bb1050f301d6cc62622a6c3ee78c0a6edc34b6dd6cb209ecabe5a7f4`，版本 `1.68.1356`，标签提交 `5691f433fc065d1b5004dfbc04708c88760d90aa`；DMG SHA-256 `774456202231b57761a288b4b61728fd0e676f3a15fbca96799e6068a56b48df`；MacPorts SHA-256 `e7e8872ffb15bb27aaaf75253f9d0f32f6dbd9d2998d1ca66136cc43de3088d3`；`release_notes_tmp.md` SHA-256 `c6a7b8dca07e6c6fa35a6becda3813c3c6cd3670a122807c199ccf5fd97c870b`。 |
| 实际安装/功能复测 | 部分执行 | 同一份正式 DMG 分别在 Apple Silicon macOS 27.2.1（隔离解压 + 核对内含新版 `install-flux-markdown.sh` + 深验签 + CLI `--export-pdf` 产出 `10,278` B 有效 PDF）与 Intel `x86_64` macOS 26.7.3（`he-macpro`，SHA-256 一致、深验签通过、CLI `--export-pdf` 产出 `9,899` B 有效 PDF）完成实机复测。未执行原位 Sparkle 实机升级、`brew upgrade --cask` 实机覆盖安装或 macOS 12 实体机运行测试。 |

## 分发渠道

| 渠道/产物 | 状态 | 远端证据 |
| --- | --- | --- |
| GitHub Release 状态与标签 | 通过 | [Release v1.68.1356](https://github.com/xykong/flux-markdown/releases/tag/v1.68.1356)（ID `506698512`），`draft=false`、`prerelease=false`、`releases/latest` 指向 `v1.68.1356`。`./scripts/publish-release.sh --expected-version 1.68.1356 --yes` 单次无阻断执行完成（耗时 5 分 23 秒，`publish_rc=0`、`github=complete sparkle=complete homebrew=complete`）。 |
| DMG 公共下载 | 通过 | `40,415,175` bytes，SHA-256 `774456202231b57761a288b4b61728fd0e676f3a15fbca96799e6068a56b48df`（资产 ID `984870043`、`application/x-apple-diskimage`），公网下载与本地 manifest 绑定 DMG `cmp` 逐字节一致。 |
| MacPorts 源码包公共下载 | 通过 | `23,992,703` bytes，SHA-256 `e7e8872ffb15bb27aaaf75253f9d0f32f6dbd9d2998d1ca66136cc43de3088d3`（rmd160 `c0bccabc0a43045f96113fde5a07892bcbc49595`，资产 ID `984870046`、`application/x-gtar`），公网下载与本地 `cmp` 逐字节一致；`macports/Portfile` 已同步提交 `917cae05`。 |
| Sparkle 签名与包一致性 | 通过 | 提交 `74a3482d`；`shortVersionString=1.68.1356`、`version=1356`、`minimumSystemVersion=12.0`、`length=40415175`、URL 精确匹配；使用包内 `SUPublicEDKey`（`BDhsLBTgtRax5K78RrmvkB2wCcLeKM7FxsuHu47soaU=`）经 OpenSSL Ed25519 验签通过并确认篡改 1 字节即验签失败。 |
| 实际公共 `master/appcast.xml` | 通过 | 于 `2027-01-01T17:13:04Z` 从 [公共 feed](https://raw.githubusercontent.com/xykong/flux-markdown/master/appcast.xml) 回读（`41,472` bytes），与本地 `appcast.xml` `cmp` 逐字节一致，SHA-256 `2c05e2c13432ba96f6dd96757aca9d49d631c29824298044137569007cdc1c2e`。 |
| Sparkle 条目内署名和 HTML 链接 | 通过 | 实际公共 XML `v1.68.1356` `description` 中对应 `<li>` 内含 `<a href="https://github.com/MichielMak">@MichielMak</a>` 与可点击 `#91` 链接，无独立致谢章节或截断。 |
| Homebrew tap | 通过 | 推送至 [tap `da8c450`](https://github.com/xykong/homebrew-tap/commit/da8c4503e706465c7cf638ae680112eb6a605cd2)；`origin/master` 远端比对无差异、`ruby -c` 通过、`depends_on macos: :monterey`、`version` 与 DMG SHA-256 一致，`verify-release-correction.py verify-homebrew` 全链路闭环通过。 |
| 官方 cask 草稿 | 通过（未提交上游） | `Drafts/flux-markdown-official.rb` 同步于 [tap `da8c450`](https://github.com/xykong/homebrew-tap/commit/da8c4503e706465c7cf638ae680112eb6a605cd2)，`ruby -c` 通过且版本/摘要一致；草稿更新不等于已向官方 `homebrew-cask` 提交或获接收。 |

## 本版宣传图

- **生成工具与模型**：Animal MediaKit（`v1.42.123`），请求模型 `gpt-image-2.5-flare`，实际解析模型 `azure/gpt-image-2.5-flare`，trace ID `029db21f86121da1bbb6b86571986273`。
- **Prompt 与本地产物**：提示词见 [v1.68.1356-prompt.txt](artwork/v1.68.1356-prompt.txt)；原始 PNG（`1536×1024`，`1,894,098` B）与生成日志保留在 ignored 目录 `build/release-artwork-1.68.1356/`。
- **原图视觉检查**：通过——深靛蓝/蓝紫渐变背景、右上/左上角克制金色烟花与细金丝带、左侧三行 `FluxMarkdown` / `v1.68.1356` / `Seamless Upgrades` 清晰无拼写错误、右侧悬浮磨砂玻璃 Markdown 卡片（含 `##` 与排版线）位于金属底座上方并环绕金色向上延续弧线与对勾徽章，构图均衡、对比清晰、无冗余文字或夸大声明。
- **最终 WebP**：`1200×800`，`125,394` bytes（`q=95`，位于 100–200 KB 目标区间），SHA-256 `058484b63db97b02904d1f560c16e54e56ea283f6223b5dc23462c9b5478fe1b`，GitHub 资产 ID `984899455`、`content_type=image/webp`，路径 `build/release-artwork-1.68.1356/flux-markdown-v1.68.1356-celebration.webp`。
- **压缩图视觉检查**：通过——文字边缘锐利、渐变顺滑、无明显色带或压缩伪影。
- **公网下载核对**：从 [公开下载 URL](https://github.com/xykong/flux-markdown/releases/download/v1.68.1356/flux-markdown-v1.68.1356-celebration.webp) 回读，与本地 `cmp` 逐字节一致（经 HTTP 302 返回 HTTP 200、`application/octet-stream`、`125,394` B）。
- **页面渲染与截图验收**：通过——使用独立非持久化 `WKWebView` 加载 [Release v1.68.1356](https://github.com/xykong/flux-markdown/releases/tag/v1.68.1356)，确认顶部横幅 `complete=true`、`naturalWidth=1200`、`naturalHeight=800`、`rendered=1182×788`，`@MichielMak` 与 `#91` 条目内链接可见且无独立致谢章节，目视检查截图 `build/release-verification-1.68.1356/release-page-screenshot.png` 无破图且原正文完整保留（经 `verify-release-correction.py prepare-release-patch` 与 `verify-release-readback` 核对元数据与附件均未变化）。

## Issue 与最终状态

- **Issue 跟进**：
  - [Issue #91](https://github.com/xykong/flux-markdown/issues/91)（`@MichielMak`）：已用英文[回复 `v1.68.1356` 修复内容、更新方式与本地验证边界](https://github.com/xykong/flux-markdown/issues/91#issuecomment-8286463662)，已添加 `done` 标签并保持 `OPEN` 供报告者确认后关闭。
- **已完成项**：Issue #91 修复与回归测试、Xcode 16.4 `weak var` 兼容修复、最终标签 `v1.68.1356` 隔离构建与 manifest/签名/entitlements 验证、Apple Silicon 与 Intel `he-macpro` 同包复测、GitHub Release / Sparkle / Homebrew 无阻断三渠道发布与公网逐字节回读及 Ed25519 验签、宣传图生成/目检/上传置顶与真实 WebKit 页面渲染截图验收、Issue #91 回复与 `done` 标记、本发布记录与 prompt 归档。
- **未完成项**：无发布阻塞项（已如实记录未执行的原位 Sparkle 实机升级、`brew upgrade --cask` 实机覆盖安装、macOS 12 实体机运行测试与官方 `homebrew-cask` 上游提交；远端 Xcode 16.4 CI macOS job 在记录归档时仍在运行/队列中）。
- **最终状态**：**发布及验收完成**（原始回读快照与页面截图保留在 `build/release-verification-1.68.1356/`）。
