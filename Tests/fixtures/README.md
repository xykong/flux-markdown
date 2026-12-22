# 图片测试说明

## 快速测试

### 1. 启动日志监控
```bash
log stream --predicate 'subsystem == "com.markdownquicklook.app"' --level debug
```
如需收集结构化的 Quick Look 会话诊断包，可运行：
```bash
bash scripts/diagnose-quicklook-session.sh
```

### 2. 预览测试文档
在 Finder 中打开 `Tests/fixtures/images-test.md`（或子目录中的 `Tests/fixtures/images/parent-link-test.md`），按空格键预览，或在 FluxMarkdown 宿主应用中打开。

### 3. 观察结果
- 查看哪些图片能正常显示
- 查看终端日志中的资源加载与安全边界日志

## 测试文件

- `images-test.md` - 主测试文档（文档同目录、子目录、特殊字符路径、Base64 与拒绝用例）
- `images/parent-link-test.md` - 上级目录相对路径测试文档（引用 `../test-image.png`）
- `test-image.png` - 同目录测试图片
- `images/test-image.png` - 子目录测试图片
- `images/logo.png` - Logo 测试图片
- `test images/test image.png` - 含空格路径测试图片
- `test-images/image (1).png` - 含括号和空格路径测试图片
- `test1.png`, `test2.png`, `test3.png` - 并排显示测试图片
- `images/transparent-1x1-control.png` - 经校验的 1×1 透明 RGBA PNG 正向对照资源（所有 PNG chunk CRC 均有效，alpha=0；用于弥补历史冻结样例 `issues/64/markdown-preview-test.md` 第 514–516 行内联 1×1 PNG 的 IDAT CRC 错误及不透明像素缺陷）

## 预期结果

✅ **文档相对路径与内联资源（应正常显示）：**
- 同目录下的图片 (`./test-image.png`)
- 子目录下的图片 (`./images/test-image.png`, `./images/logo.png`)
- 含空格路径（使用尖括号包裹 `<./test images/test image.png>`）与百分比编码路径 (`./test-images/image%20(1).png`)
- 位于当前用户主目录（Home）内可读的上级目录相对图片（例如在用户主目录下的本仓库中打开 `Tests/fixtures/images/parent-link-test.md`，其 `../test-image.png` 与文档共享可读公共祖先目录，在 Quick Look 与宿主 App 中均属于正常显示的正例）
- Base64 内嵌图片 (`data:image/png;base64,...`)
- 网络图片 (HTTPS，在开启外部图片加载时)

⚠️ **刻意拒绝或预期失败的用例（安全边界 / 负向测试）：**
- 越出用户主目录（Home）可读边界的上级目录相对路径（例如位于 `/tmp` 或跨出用户主目录的 `../...` 引用）：受可读边界限制，需在宿主 App 中查看或授权对应目录
- 绝对文件系统路径（如 `/Users/Shared/test-image.png` 或 `file:///Users/Shared/test-image.png`）：默认受文档目录边界拒绝
- 系统目录图片（如 `/System/...`）：拒绝访问
- 不存在的相对路径 (`./does-not-exist.png`)：显示错误占位符与上下文反馈入口

## 诊断日志关键词

在 `log stream` 输出中查找：
- `LocalSchemeHandler` - 本地图片授权与读取日志
- `LocalResources` / `Local image failure` - 图片发现、路径校验与本地资源失败诊断日志
