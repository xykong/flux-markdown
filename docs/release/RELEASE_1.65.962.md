# v1.65.962 发布与验收记录

## 发布身份与范围

- **用户授权及发布类型**：维护者试用确认后授权完成收尾并发布新版本；按常规 **minor** 递增为 `1.65.962`（由 `scripts/release.sh` 根据 commit count 生成）。
- **发布标签、标签提交 SHA、`.version`**：标签 `v1.65.962`，提交 `3661796431d45d19defc3bd7c8d752e42996a5da`，`.version` = `1.65.962`。
- **已合入的功能/修复提交（全部自有工作直接合并 `master`，无外部 PR）**：
  - `9d1e903`：支持 LaTeX `\boldsymbol{…}` 渲染；
  - `7d15251`、`17aaa75`、`0518a5f`、`f4d0c35`、`3d07af2`、`6487d36`、`1cab34b`、`0e222e2`、`7a122fe`、`a368aed`、`bb73478`、`619249b`、`2426062`：启动负载缩减 55%、Quick Look 扩展瘦身 30 MiB（通用 App `112 MiB → 84 MiB`，`.appex` `53 MiB → 23 MiB`）、Quick Look 与宿主功能对齐、无打印机环境 CorePrinting 通用打印机 PDF 导出修复、XPC `auditToken` 鉴权与私有文件原子 `0o600` 写入、MathJax `\cancel`/`\coloneq`/`\eqcolon`、Safari 14 / macOS 11 兼容修复、6 语言补全与 `docs/PRIVACY.md` 透明披露；
  - `076fd28`：实现 [Issue #83](https://github.com/xykong/flux-markdown/issues/83)（Control-Tab / Control-Shift-Tab 最近访问顺序切页，默认开启且可在设置→通用切换，保留位置切页与系统自定义快捷键），同步修复渲染器 5 处修饰键守卫、原生缩放/Quick Look CapsLock 兼容与 `WindowAccessor` 多 Tab 尺寸保护；
  - `668b411`：发版前收尾（面向用户精炼 `CHANGELOG.md`、更新双语快捷键文档、消除 `AuditEpic5Tests` 50ms CI 竞态）。
- **对应 Issue 与署名核实**：
  - [Issue #83](https://github.com/xykong/flux-markdown/issues/83)：发起人 [@maprihoda](https://github.com/maprihoda)（Marek Příhoda），实现为自有提交 `076fd28`。
  - [Issue #73](https://github.com/xykong/flux-markdown/issues/73)（`@syutheoria`）：仍缺少匿名公式复现材料，未归入本版修复、未标 `done`。
- **三处文案一致性**：`CHANGELOG.md`、GitHub Release Notes 与 Sparkle `appcast.xml` `description` 均在对应条目内保留 `[@maprihoda](https://github.com/maprihoda)` 与 `[#83](https://github.com/xykong/flux-markdown/issues/83)` 链接，无独立致谢章节。

## 测试与正式包

| 检查 | 状态 | 证据、对应提交、限制 |
| --- | --- | --- |
| 最终标签构建及来源校验 | 通过 | [Release build #48708567340](https://github.com/xykong/flux-markdown/actions/runs/48708567340) 与 [标签 CI #48708567255](https://github.com/xykong/flux-markdown/actions/runs/48708567255)，均精确对应 `3661796431d45d19defc3bd7c8d752e42996a5da`（固定 Xcode 16.4）。 |
| renderer / appcast / publication 测试 | 通过 | 标签 CI 运行 83 套件 / 802 项 Jest 全部通过；本地运行 `appcast-generation.test.py`（5/5）、`release-publication.test.py`（5/5）、`macports-export.test.py`（2/2）、`update-diagnostics.test.py`（10/10）、`workflow-security.test.cjs`（5/5）及 `scripts/check-links.sh` 均通过。 |
| 真实 WebKit 测试 | 通过 | Release build `48708567340` 中 65/65 项生产渲染器真实 WebKit 用例全部通过（`PASS all 65 real WebKit cases`）。 |
| 原生测试 | 通过 | 标签 CI 与 Release build 两次远端 `MarkdownTests` 均执行 554 项、549 项通过、5 项跳过、0 失败（跳过渲染基准）。 |
| macOS 11 与 arm64/x86_64 | 通过 | DMG 内 `FluxMarkdown`、`MarkdownPreview`、`FluxMarkdownSearchLauncher` 三个二进制均验证为 `x86_64 arm64`，双架构 `minos` 均为 `11.0`。通用包体积 `84M`，Quick Look `.appex` `23M`。 |
| 嵌套签名与 release entitlements | 通过 | `verify-release-entitlements.sh build/artifacts/FluxMarkdown.dmg` 与隔离解压后 `codesign --verify --strict --deep` 均通过；`stapler validate` 确认 ad-hoc 包无 Apple 公证票据（符合当前分发模式）。 |
| manifest 与原始 notes | 通过 | `release-manifest.py verify` 通过；版本 `1.65.962`，提交 `3661796431d45d19defc3bd7c8d752e42996a5da`；DMG SHA-256 `2e196dc127f044e1cdd152596ca1e9467102b14ea3dd7edbd5a74fa5cd056d85`；MacPorts SHA-256 `9754eaadc426de7694e237cdb00579f9c9f342c3e6b7c28e4121f539246c63e2`；`release_notes_tmp.md` SHA-256 `362abcd402426ef945deb27b71caa53dd9b14504c665926674c3eefe4858db1e`。 |
| 实际安装/功能复测 | 部分执行 | 同一份正式 DMG 分别在 Apple Silicon macOS 27.2.1（导出 PDF 7 页 / 2,419 字符 / 116,278 B，6 语言编译 `.strings` 读回通过）与 Intel `x86_64` macOS 26.7.3（`he-macpro`，严格深签名通过，导出 PDF 5 页 / 2,419 字符 / 107,155 B）完成隔离目录复测。未执行旧版原位 Sparkle 升级、`brew upgrade` 实机命令、VoiceOver 语音或 macOS 11 运行时测试（macOS 11 运行时不阻塞发布，按 2026-11-09 维护者决定）。 |

## 分发渠道

| 渠道/产物 | 状态 | 远端证据 |
| --- | --- | --- |
| GitHub Release 状态与标签 | 通过 | [Release v1.65.962](https://github.com/xykong/flux-markdown/releases/tag/v1.65.962)，`draft=false`、`prerelease=false`、`releases/latest` 指向 `v1.65.962`。 |
| DMG 公共下载 | 通过 | `33,244,314` bytes，SHA-256 `2e196dc127f044e1cdd152596ca1e9467102b14ea3dd7edbd5a74fa5cd056d85`，公网下载与本地 `cmp` 逐字节一致。 |
| MacPorts 源码包公共下载 | 通过 | `21,229,320` bytes，SHA-256 `9754eaadc426de7694e237cdb00579f9c9f342c3e6b7c28e4121f539246c63e2`，公网下载与本地 `cmp` 逐字节一致；`macports/Portfile` 已同步提交 `509f678`。 |
| Sparkle 签名与包一致性 | 通过 | 提交 `41ef20c`；`shortVersionString=1.65.962`、`version=962`、`minimumSystemVersion=11.0`、`length=33244314`、URL 精确匹配；使用包内 `SUPublicEDKey` 验证 `edSignature` 通过并确认篡改 1 字节即验签失败。 |
| 实际公共 `master/appcast.xml` | 通过 | 从 [公共 feed](https://raw.githubusercontent.com/xykong/flux-markdown/master/appcast.xml) 首次回读即与本地逐字节一致，SHA-256 `f1cc31070298bbbbab5de72b96f30db7da2f58a892fe67b8c3a1f77f20003bf7`。 |
| Sparkle 条目内署名和 HTML 链接 | 通过 | 实际公共 XML `description` 中 `<li>` 内含 `<a href="https://github.com/maprihoda">@maprihoda</a>` 与 `<a href="https://github.com/xykong/flux-markdown/issues/83">#83</a>`，无独立致谢章节、无截断或原始 Markdown。 |
| Homebrew tap | 通过 | 推送至 [tap `66d76d9`](https://github.com/xykong/homebrew-tap/commit/66d76d9399ff3b5acda73b7de8783276993b67c6)；`origin/master` 远端比对无差异、`ruby -c` 通过、`version` 与 DMG SHA-256 一致。 |
| 官方 cask 草稿 | 通过（未提交上游） | `Drafts/flux-markdown-official.rb` 同步于 [tap `66d76d9`](https://github.com/xykong/homebrew-tap/commit/66d76d9399ff3b5acda73b7de8783276993b67c6)，`ruby -c` 通过且版本/摘要一致；草稿更新不等于已向官方 `homebrew-cask` 提交或获接收。 |

## 本版宣传图

- **生成工具与模型**：Animal MediaKit（`v1.42.123`），请求模型 `gpt-image-2.5-flare`，实际解析模型 `azure/gpt-image-2.5-flare`，trace ID `6ca8f12f1357bc0cfbfb35e05a358f06`。
- **Prompt 与本地产物**：提示词见 [v1.65.962-prompt.txt](artwork/v1.65.962-prompt.txt)；原始 PNG（`1536×1024`，`1,863,836` B）与日志保留在 ignored 目录 `build/release-artwork-1.65.962/`。
- **原图视觉检查**：通过——深靛蓝/蓝紫渐变背景、边角克制金色烟花与丝带、左侧 `FluxMarkdown` / `v1.65.962` / `Swift & Fluid` 三行清晰无拼写错误、右侧三层磨砂玻璃与拉丝金属标签页由金色弧线连接，无遮挡和多余文字。
- **最终 WebP**：`1200×800`，`128,464` bytes（q=95，处于 100–200 KB 目标区间），SHA-256 `dfb62b90d5e7fe310f911de03ce06aedab6aabe63aa594663e27b5e0423851f5`，GitHub 资产 ID `863647703`、`content_type=image/webp`，路径 `build/release-artwork-1.65.962/flux-markdown-v1.65.962-celebration.webp`。
- **压缩图视觉检查**：通过——缩放压缩后文字边缘锐利、渐变平滑无明显色带或伪影。
- **公网下载核对**：从 [公开下载 URL](https://github.com/xykong/flux-markdown/releases/download/v1.65.962/flux-markdown-v1.65.962-celebration.webp) 回读，与本地 `cmp` 逐字节一致（下载响应经 302 跳转返回 HTTP 200、`application/octet-stream`、`128,464` B）。
- **页面渲染与截图验收**：通过——使用真实 WebKit 浏览器加载 [Release v1.65.962](https://github.com/xykong/flux-markdown/releases/tag/v1.65.962) 页面（HTTP 200），确认顶部横幅图片 `complete=true`、`naturalWidth=1200`、`naturalHeight=800`、`@maprihoda` 内联署名可见，并目视检查截图 `build/release-verification-1.65.962/release-page-screenshot.png` 无破图且原正文完整保留。

## Issue 与最终状态

- **Issue 跟进**：[Issue #83](https://github.com/xykong/flux-markdown/issues/83) 已用英文[回复发布版本、具体变更与更新方式](https://github.com/xykong/flux-markdown/issues/83#issuecomment-7609513223)，回读确认已添加 `done` 标签且保持 `OPEN` 供 `@maprihoda` 验证关闭。
- **已完成项**：收尾清理与 CI 竞态修复、正式标签构建与全量验证、GitHub / Sparkle / Homebrew 分发与远端独立回读、宣传图生成/验收/置顶渲染、Issue #83 跟进、本发布记录归档。
- **未完成项**：无（适用门禁全部通过；未执行的项目——原位 Sparkle 升级、`brew upgrade`、VoiceOver、官方 `homebrew-cask` 上游提交与 macOS 11 运行时——已在上方如实记录为限制）。
- **最终状态**：**发布及验收完成**（原始回读快照与页面截图保留在 `build/release-verification-1.65.962/`）。
