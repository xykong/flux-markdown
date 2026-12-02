# v1.61.923 发布与验收记录

## 发布身份与范围

用户要求修复并发布 [#81](https://github.com/xykong/flux-markdown/issues/81)。默认 minor。主 App 修复提交 `cee3bbf`，正式标签为 `0082d1232e615a090049ddc0cf8c1f57bf8c2104`。[@sergiomanr](https://github.com/sergiomanr) 提交报告，署名在对应的修复条目内。

## 测试与正式包

- [标签 CI](https://github.com/xykong/flux-markdown/actions/runs/46829905200) 和[双架构正式构建](https://github.com/xykong/flux-markdown/actions/runs/46829906645) 对应相同标签 SHA。779 项 renderer 测试、62 项真实 WebKit 用例通过。512 项 XCTest 中 507 项通过、5 项显式跳过，零失败，按工作流排除渲染基准。appcast 4 项、publication 5 项、文档链接通过。
- 复现用例使用自建 PNG。调试 App 窗口实测文档目录内图片显示、外部图片显示选目录和反馈两个按钮。额外后台宿主使用标签的 SwiftUI 主视图、WebKit、桥接、图片处理器和重载代码，仅用测试选择器返回取消或指定目录。取消后按钮可再次点击，选目录后两张图片分别解码至 220 像素，错误按钮消失。随后在真正的正式 App 窗口实际点击系统目录面板：取消后外部图片保持待授权，可再次选择；选中外部目录后，蓝色 PNG 与原已显示的绿色 PNG 同时呈现，恢复和反馈按钮消失，源 Markdown 字节一致。截图见证据目录的 formal-chooser-after.png。
- 本地首次使用旧的生成工程缺少新源文件，重新运行 XcodeGen 后 27 项定向原生测试通过。本地默认后台模式的完整 WebKit 套件在已有的前台焦点用例停止，定向 #81 用例通过。标签 CI 的完整 WebKit 套件通过。
- 正式 DMG 安装到独立验收目录，在 Apple Silicon 及 Intel he-macpro 上实际导出并读回 PDF。两台机器还用 DMG 内的 renderer 与标签原生资源处理器复测绝对路径 PNG 和恢复按钮。主程序、Quick Look 和 SearchLauncher 均具有 arm64、x86_64 及 macOS 11 最低目标。严格嵌套 ad-hoc 签名、entitlements、manifest 与原始 notes 校验通过。DMG 内 App 无附加 Apple 公证票据。未做 macOS 11 实机、Homebrew 命令安装或旧版 Sparkle 原位升级。
- Manifest 绑定的 DMG 为 46,447,113 bytes，SHA-256 `d8d4c373f372816f41e3bfd308b5f32209fbdad6ab8a05c847e412172f231701`。MacPorts 源码包 32,986,660 bytes，SHA-256 `c533a22e745ba8e82c5e7003fed494b35a4985afb13ccab51805006c6b66c610`。

## 分发渠道

GitHub Release 已公开并设为 latest，DMG 与 MacPorts 源码包分别从公开下载地址取回，字节与 manifest 绑定的本地制品完全一致。Homebrew 非交互更新器退出 2，随后将 tap 与官方 cask 草稿提交为 `c574136` 并推送；从远程 master 独立读取两个文件，版本、摘要与 Ruby 语法均通过。

Sparkle master 提交 `763a3c1`。默认 raw 地址首次回读仍为 v1.60.918，固定提交 URL 与本地新 feed 字节一致。缓存刷新后，默认 master/appcast.xml 的字节与本地一致（SHA-256 `d651cba6b02afcf17d9ac8169f15b072b6e7f4b3032288115cc5849f258f177c`）。已用正式 App 内公钥验证公开 DMG 的 Sparkle Ed25519 签名、大小、下载 URL、版本与最低系统。CHANGELOG、Release、Sparkle 均含条目内报告者与 Issue 链接。

## 本版宣传图

Animal MediaKit 实际返回 azure/gpt-image-2.5-flare，trace `ae119f645208217d7b09cf6be211ae57`。原始 1536×1024 PNG 及最终 1200×800 WebP 均已目视检查，主题 Local Images、产品名、版本清晰。最终图 117,706 bytes。提示词见 `docs/release/artwork/v1.61.923-prompt.txt`，原件与日志位于 `build/release-artwork-1.61.923/`。公开 WebP 与本地逐字节一致，SHA-256 `2e429a8d73965aba534ab72b3f82d4c36f73cb4c29fc7252f44dc02f5febaaee`。GitHub 正文顶部显示图片，浏览器 HTTP 200，naturalWidth/Height 为 1200×800。已目视检查页面截图。

## Issue 与最终状态

已向 [#81 发布英文回复](https://github.com/xykong/flux-markdown/issues/81#issuecomment-7338159751)，说明文件夹选择、Homebrew 更新方式与 DMG 下载。已回读正文、`done` 标签及 OPEN 状态，供报告者确认。

GitHub、Sparkle、Homebrew tap、官方 cask 草稿及宣传图发布和适用验收均已完成。公开渠道及正式包证据在 `build/release-verification-1.61.923/`。
