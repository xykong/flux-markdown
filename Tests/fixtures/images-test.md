# Markdown 图片显示测试文档

本文档用于测试 FluxMarkdown 宿主应用与 Quick Look 扩展的本地图片显示与安全边界。

## 1. 文档相对路径图片（正向用例）

### 1.1 同目录相对路径
![Test Image - Same Directory](./test-image.png)

### 1.2 子目录相对路径
![Test Image - Subdirectory](./images/test-image.png)

### 1.3 显式子目录 Logo
![Test Image - Explicit Subdirectory](./images/logo.png)

### 1.4 上级目录相对路径测试
上级目录用例位于独立子目录文档 [images/parent-link-test.md](./images/parent-link-test.md)（引用真实存在的 `../test-image.png`）。

## 2. 图片带标题与链接包裹

### 2.1 带标题图片
![测试图片](./test-image.png "这是图片标题")

### 2.2 链接包裹的图片
[![Clickable Image](./test-image.png)](https://github.com/xykong/flux-markdown)

## 3. 特殊字符路径（正向用例）

### 3.1 含空格路径（使用 CommonMark 尖括号语法）
![Space Path](<./test images/test image.png>)

### 3.2 含括号与编码空格路径
![Special Chars](./test-images/image%20(1).png)

## 4. HTML img 标签

<img src="./test-image.png" alt="HTML Image" width="200">

## 5. 多个图片并排

![Image 1](./test1.png) ![Image 2](./test2.png) ![Image 3](./test3.png)

## 6. Base64 内嵌图片

![Base64 Image](data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==)

## 7. 网络图片（可选，依赖外部图片开关）

### 7.1 HTTPS 图片
![GitHub Logo](https://github.githubassets.com/images/modules/logos_page/GitHub-Mark.png)

## 8. 负向用例（安全边界拒绝 / 缺失资源）

### 8.1 不存在的本地图片（应显示失败占位与上下文反馈）
![Missing Image](./does-not-exist.png)

### 8.2 文档目录外的绝对路径（默认拒绝）
![Denied Absolute Path](/Users/Shared/flux-denied-test-image.png)

### 8.3 文档目录外的 file:// 绝对路径（默认拒绝）
![Denied File Protocol](file:///Users/Shared/flux-denied-test-image.png)

### 8.4 系统目录路径（默认拒绝）
![Denied System Path](/System/Library/CoreServices/CoreTypes.bundle/Contents/Resources/GenericDocumentIcon.icns)

---

## 预期行为

- ✅ 第 1–6 节文档相对路径与 Base64 图片应正常渲染
- ✅ 第 2.1 节悬停显示标题，第 2.2 节链接可点击
- ⚠️ 第 8 节缺失资源及文档目录外绝对路径应按安全策略拒绝并显示失败提示，而非静默放行
