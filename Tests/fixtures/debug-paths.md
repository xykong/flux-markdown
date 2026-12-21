# 路径测试

## 1. 同目录（正向样例：应正常显示）
![Same Dir](./test-image.png)

## 2. 上级目录（正向样例请打开专用子目录夹具）
请使用专用夹具 [images/parent-link-test.md](./images/parent-link-test.md) 验证真实存在的 `../test-image.png` 上级目录图片。

## 3. 子目录（正向样例：应正常显示）
![Sub Dir](./images/test-image.png)

## 4. 不存在的上级文件（负向缺失样例，非目录权限规则）
下面引用的 `../test-image.png` 在 `Tests/test-image.png` 路径上**本身不存在**，仅用于观察缺失图片错误提示：
![Missing Parent Image](../test-image.png)
