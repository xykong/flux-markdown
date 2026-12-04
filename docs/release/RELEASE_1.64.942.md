# v1.64.942 发布与验收记录

## 发布身份与范围

维护者授权实现、测试并发布 [Issue #82](https://github.com/xykong/flux-markdown/issues/82)，由 [@4pure](https://github.com/4pure) 提出。按常规 minor 发布。实现提交为 `f1872ab`，Intel 欢迎页回退为 `3ed66e8`，正式标签提交为 `deb971c9ec41a9826017fc53f57f3fec28056aea`。本版提供独立的启动文档恢复开关，并重做更新失败弹窗。

内部候选 `v1.63.939` 没有公开 Release。该候选在 Intel macOS 26.7.3 拒绝恢复旧文档时没有自动显示欢迎页，阻止了发布。修正后先在同一台机器复测，再以新标签重新构建和验收。参见 [启动恢复排查记录](../debug/DEBUG_ISSUE_82_LAUNCH_RESTORE.md)。

## 测试与正式包

- [标签 CI](https://github.com/xykong/flux-markdown/actions/runs/47264681252) 和 [正式构建](https://github.com/xykong/flux-markdown/actions/runs/47264682891) 均通过。784 项 renderer 测试、63 项真实 WebKit 用例通过。两次远端 XCTest 均执行 517 项，512 项通过、5 项跳过、零失败。排除渲染基准，appcast、publication、MacPorts 导出与文档链接适用检查通过。
- 本地早期全量 XCTest 的既有跨文档 WebKit 用例出现超时，重试中的文件错误弹窗阻塞测试，已保留日志与采样并停止该次运行。该用例在本地 16 项定向测试及最终标签的两次远端测试中均通过。
- 正式 DMG 的来源 SHA、版本、manifest 与原始说明一致。主 App、Quick Look 扩展和 SearchLauncher 均含 arm64/x86_64，且两架构最低部署目标均为 macOS 11。主 App ad-hoc 签名、嵌套签名及 release entitlements 均通过严格校验。stapler 检查未发现随包附加的 Apple 公证票据。
- 同一 DMG 在 Apple Silicon macOS 27.2.1 和 Intel macOS 26.7.3 分别安装到隔离目录并校验。隔离测试副本实际验证默认保持恢复、关闭后普通启动和模拟更新后重启均显示欢迎页、开启后仍可处理新的更新恢复、旧标记不会重放，以及关闭时文件和文档 URL 仍能直接打开。Intel 另用包内程序导出 PDF 并读回测试文本。
- 用无版本号的隔离测试副本触发原生更新错误，检查中文浅色、英文深色和德文长按钮布局，已确认主操作、展开、收起和关闭。Intel 正式包隔离副本也成功呈现新版弹窗。XCTest 验证下载目的地、上下文反馈、附加材料接力和 Sparkle 单次确认。正式包的六种本地化文本均通过读回。未执行真实旧版原位 Sparkle 安装、Homebrew 安装命令、VoiceOver 语音或 macOS 11 运行时测试。

## 分发渠道

- [GitHub Release v1.64.942](https://github.com/xykong/flux-markdown/releases/tag/v1.64.942) 已公开且为 latest。公开 DMG 46,534,934 bytes，SHA-256 `fdbf557c57c1c303cd30c2b5c731b8c0a222b56c8c6bc948111867d966010504`。MacPorts 源码包 33,018,296 bytes，SHA-256 `da0f264d1eaa6b51bd954c52556ce2ebc094b3d21666bd52219bbe24028892d0`。完整下载、GitHub asset digest 和 manifest 一致。
- Sparkle 提交 `6b0361a`。包内配置的 [公共 feed](https://raw.githubusercontent.com/xykong/flux-markdown/master/appcast.xml) 已读回，和本地逐字节相同，SHA-256 `ef261744325e0b7eda91d627219f7f07edfdc87c23d3ddcdf6a37cfd7949415c`。版本、build、最低系统、文件长度与 URL 均匹配，正式包公钥验签成功且拒绝改动后的数据。三处说明均保留对应条目内的完整报告者主页与 Issue 链接。
- Homebrew updater 在非交互模式准备两个文件后按预期返回 2。已检查差异，只改版本和摘要。随后提交并推送到 [tap `75206a8`](https://github.com/xykong/homebrew-tap/commit/75206a8deb44d98f728548403a0b656013fbc237)，从远端独立读回 tap cask 与官方格式草稿，确认 Ruby 语法、版本及摘要一致。官方格式草稿没有提交上游。

## 本版宣传图

Animal MediaKit 请求 `gpt-image-2.5-flare`，实际模型 `azure/gpt-image-2.5-flare`，trace `2278868a34b05ba7f1f1e14c7cf1a035`。提示词见 [本版 prompt](artwork/v1.64.942-prompt.txt)。目视检查原始 1536×1024 PNG 与最终 1200×800 WebP。发布页顶部图已在浏览器中看到，页面 HTTP 200，图片完整加载。公开文件、GitHub 的 `image/webp` 资产元数据、尺寸及 SHA-256 均验证一致，下载响应使用通用附件 Content-Type。WebP 104,192 bytes，SHA-256 `c516cc47b5d6e185c7c6e564ca194dfe558a6087e6182c12cca9c56fc0d70cc9`。

## 收尾

发布及适用验收完成。Issue #82 已用中文[回复发布版本和更新方式](https://github.com/xykong/flux-markdown/issues/82#issuecomment-7401240329)，已回读 `done` 标签，Issue 保持开放供发起人确认。OpenSpec 已归档。原始回读、正式包复测、弹窗截图与发布页截图位于 `build/release-verification-1.64.942/`。
