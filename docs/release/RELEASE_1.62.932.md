# v1.62.932 发布与验收记录

## 发布身份与范围

维护者授权发布已合入的 [PR #80](https://github.com/xykong/flux-markdown/pull/80)，按默认 minor 发布。贡献者为 [@Schnee013](https://github.com/Schnee013)。修正提交 `e865f97`，合并提交 `a49511d`，正式标签提交 `244361ebdf9b4a6f5214d8c1b22a4ca6798524fd`。渲染 Markdown 时可设定默认复制格式，Markdown 跨块选区保留源空行和局部标题、引用标记。默认使用 WebKit 原生富文本复制。

## 测试与正式包

- [标签 CI](https://github.com/xykong/flux-markdown/actions/runs/46844995316) 首轮通过。784 项 renderer 测试、63 项真实 WebKit 用例通过，513 项 XCTest 中 508 项通过、5 项跳过，零失败。CI 按配置排除渲染基准，并通过 appcast、publication 和文档链接检查。
- [正式构建](https://github.com/xykong/flux-markdown/actions/runs/46844997657) 首轮通过。下载包的提交、内嵌版本和构建 SHA-256 已核对。主 App、Quick Look 扩展和 SearchLauncher 均含 arm64/x86_64，两架构的最低系统均为 macOS 11。DMG 内应用严格嵌套 ad-hoc 签名、release entitlements 和 manifest 均已校验；应用无随包附加的 Apple 公证票据。
- 同一 DMG 分别在 Apple Silicon 和 Intel he-macpro 的隔离目录安装，两台机器均实际运行正式 App 导出 PDF，并读回预期文本。真实 WKWebView 加载正式主 App 的资源，在 app / expanded Quick Look 两种 context 下，默认复制交给系统，Markdown 输出与源空行逐字一致，纯文本输出不带语法标记。正式扩展资源也在两台机器验证了部分标题及引用、TSV 与紧凑 Finder 维持原生复制。复制事件使用独立 DataTransfer，本轮未改动系统剪贴板。检查了正式 App 的六种本地化设置项，以及包内更新源地址。
- 未执行 Finder 前台操作、旧版本 Sparkle 原位升级、Homebrew 命令安装或 macOS 11 运行时测试。

## 分发渠道

- [GitHub Release v1.62.932](https://github.com/xykong/flux-markdown/releases/tag/v1.62.932) 已公开且为 latest。公开 DMG 与本地逐字节相同：46,506,158 bytes，SHA-256 `c4303697330287a164f78a28c1864ab9ad01140b8e28f677a3b003ce5ce36e93`。MacPorts 源码包 33,006,120 bytes，SHA-256 `7a5e717c86e264a04daee4873c274ae82d80cfb468d2d618cc7c8ddd0300b253`，公开下载及 GitHub asset digest 均匹配 manifest。
- Sparkle feed 提交 `f44db4d`，已从包内配置的公共 master/appcast.xml 地址回读，内容与本地一致。版本、build、最低系统、长度及下载地址匹配，并用正式 App 的公钥验证了公开 DMG 的 Ed25519 签名。CHANGELOG、公开 Release 和 Sparkle HTML 中两项变更均保留完整作者主页及 PR 链接。
- Homebrew 非交互脚本在准备两个 cask 后退出 2，随后按 runbook 核对仅有本版 version 和 sha256 的差异，在 tap 的 `032931d` 提交推送，已独立从远端 master 校验 tap cask 和官方格式草稿版本、摘要以及 Ruby 语法。官方格式草稿保留在项目 tap。

## 本版宣传图

Animal MediaKit 请求 gpt-image-2.5-flare，实际模型 azure/gpt-image-2.5-flare，trace `ac90c1fe29d879a384d68ba57c19dff5`。已目视检查 1536×1024 原图与 1200×800 WebP 中的产品名、完整版本和主题。最终图 104,440 bytes，SHA-256 `ba74e8443a95e7ba100c20ebfae830fdd967044b96fb3a319b91135039fcc14a`。提示词见 `docs/release/artwork/v1.62.932-prompt.txt`，原件与日志在 `build/release-artwork-1.62.932/`。已校验公开图片的 MIME、字节及摘要。发布正文顶部图片实测成功显示，浏览器返回 HTTP 200、naturalWidth/Height 为 1200×800，已检查截图。

## 最终状态

发布及适用验收完成。PR #80 已合并并在两条用户变更中署名，GitHub 显示该 PR 没有关联待关闭的 Issue。复制偏好 OpenSpec 已归档并验证。原始回读、架构复测和发布页证据位于 `build/release-verification-1.62.932/`。
