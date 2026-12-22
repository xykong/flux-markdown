# 宽表格横向滚动验收夹具

用于验证窄窗口与正常窗口下，真实 Markdown 宽表格（包含表头、表体与 14 列超出窗口宽度的数据）的独立横向滚动与排版稳定性；验证完成后可使用返回/前进历史回到引导文档。

- **窄窗口预期**：正文段落适配窗口宽度，表格容器自身出现横向滚动，不导致整页横向溢出。
- **横向滚动预期**：可平滑滚动查看从第 1 列到第 14 列的完整表头与单元格内容。
- **返回历史预期**：点击主应用返回按钮或按 `⌘[` 应回到上一文档。

| Column 01 (ID) | Column 02 (Component) | Column 03 (Platform) | Column 04 (Architecture) | Column 05 (Renderer) | Column 06 (Layout Mode) | Column 07 (Viewport Width) | Column 08 (Table Behavior) | Column 09 (Zoom Level) | Column 10 (Theme) | Column 11 (Language) | Column 12 (Export Format) | Column 13 (History State) | Column 14 (Verification Notes) |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| ROW-001 | HostApp | macOS 15 | arm64 | WebKit | Normal | 960px | Horizontal scroll inside table container | 100% | Light | zh-Hans | PDF | Back/Forward intact | Confirm header alignment remains crisp while scrolling horizontally |
| ROW-002 | HostApp | macOS 15 | x86_64 | WebKit | Narrow | 640px | Horizontal scroll inside table container | 100% | Dark | en | HTML | Back/Forward intact | Confirm document body does not overflow viewport width |
| ROW-003 | QuickLook | macOS 15 | arm64 | WebKit | Compact | 520px | Horizontal scroll inside table container | 125% | System | de | Preview | Independent session | Confirm borders and cell padding stay legible at elevated zoom |
| ROW-004 | QuickLook | macOS 15 | x86_64 | WebKit | Full | 1080px | Horizontal scroll inside table container | 90% | Light | fr | Preview | Independent session | Confirm rightmost columns remain reachable via trackpad or scrollbar |
| ROW-005 | CLIExporter | macOS 15 | arm64 | WebKit | Print | 794px | Paginated output without clipping body | 100% | Light | es | PDF | Not applicable | Confirm wide table renders without throwing export preparation errors |
| ROW-006 | HostApp | macOS 15 | arm64 | WebKit | RTL | 900px | Horizontal scroll starts on logical start edge | 100% | Dark | ar | Preview | Back/Forward intact | Confirm RTL layout preserves readable column progression |
