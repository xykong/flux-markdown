# Testing Guide

## Local Verification (本地验证)

### Step 1: Build the App
Choose one explicit configuration (`Debug` or `Release`) and use it for both building and locating the product (default `make app` uses `CONFIGURATION=Release`):
```bash
CONFIG=Debug
make app CONFIGURATION="$CONFIG"
```

### Step 2: Run the Host App
Resolve the exact build product path for this checkout from Xcode build settings (`TARGET_BUILD_DIR` + `FULL_PRODUCT_NAME`) instead of a DerivedData wildcard:
```bash
BUILD_SETTINGS=$(xcodebuild -project FluxMarkdown.xcodeproj -target Markdown -configuration "$CONFIG" -showBuildSettings 2>/dev/null)
TARGET_BUILD_DIR=$(printf '%s\n' "$BUILD_SETTINGS" | awk '/^[[:space:]]*TARGET_BUILD_DIR = / {sub(/^[[:space:]]*TARGET_BUILD_DIR = /, ""); print; exit}')
FULL_PRODUCT_NAME=$(printf '%s\n' "$BUILD_SETTINGS" | awk '/^[[:space:]]*FULL_PRODUCT_NAME = / {sub(/^[[:space:]]*FULL_PRODUCT_NAME = /, ""); print; exit}')
open "${TARGET_BUILD_DIR}/${FULL_PRODUCT_NAME}"
```

Or in Xcode:
1. Open `FluxMarkdown.xcodeproj`
2. **重要**: 在顶部工具栏确保选择的是 **Markdown** scheme (不是 MarkdownPreview)
   - 点击 scheme 下拉菜单（在 Run/Stop 按钮旁边）
   - 选择 "Markdown"
3. Press `Cmd+R` to run
4. 如果弹出 "Choose an app to run"，选择任意应用（如 Finder），这是 Extension 的正常行为

**Important**: Keep the app running while testing. This registers the Quick Look extension with the system.

### Step 3: Reset Quick Look Cache
```bash
qlmanage -r
qlmanage -r cache
```

### Step 4: Test with a Markdown File
1. Create or select a `.md` file in Finder
2. Press **Space** to trigger Quick Look
3. Verify the rendering

## Test Cases

### Test File: `Tests/fixtures/feature-validation.md`
This file validates a broad set of features (YAML front matter, alerts/callouts, code highlighting, charts/diagrams, export shortcuts, settings hints, etc.).

```markdown
# Markdown Quick Look Test

## Basic Markdown
**Bold**, *Italic*, ~~Strikethrough~~

## Code Block
\`\`\`javascript
const hello = () => {
  console.log("Hello, World!");
};
\`\`\`

## Math (MathJax 4)
Inline: $E=mc^2$

Block:
$$
\frac{-b \pm \sqrt{b^2 - 4ac}}{2a}
$$

## Mermaid Diagram
\`\`\`mermaid
graph TD;
    A[Start] --> B{Is it working?};
    B -->|Yes| C[Great!];
    B -->|No| D[Debug];
\`\`\`

## Task List
- [x] Build project
- [x] Run tests
- [ ] Deploy
```

## Feature-Specific Testing

### Zoom Feature Testing

#### Quick Test

1. **Reveal the fixture in Finder**:
   ```bash
   open -R Tests/fixtures/zoom-test.md
   ```

2. **Preview with QuickLook**:
   - In Finder, confirm `zoom-test.md` is selected
   - Press `Space` explicitly to open the QuickLook preview window

3. **Test zoom methods**:
   
   **Method 1: Keyboard shortcuts**
   - Try pressing `CMD + '+'` (zoom in)
   - Try pressing `CMD + '-'` (zoom out)
   - Try pressing `CMD + '0'` (reset)
   
   **Method 2: Mouse wheel zoom (RECOMMENDED)**
   - Hold `CMD` key
   - Scroll up/down with mouse wheel or trackpad
   - This should work more reliably in QuickLook
   
   **Method 3: Pinch gesture**
   - Use two-finger pinch on trackpad
   - Pinch out to zoom in, pinch in to zoom out

#### Debug with Logs

In a separate terminal window, monitor Quick Look / Host App logs while you open and zoom `Tests/fixtures/zoom-test.md` in Finder:

```bash
log stream --predicate 'subsystem == "com.markdownquicklook.app"' --level debug
```

Note that `log stream` only monitors real-time logs — it does not open Finder or start a QuickLook preview. Run `open -R Tests/fixtures/zoom-test.md` and press `Space` in Finder separately to trigger zoom events.

Look for these log messages:
- `readingZoom in` / `readingZoom out` / `readingZoom reset` - Native zoom step called on the reading column
- `Zoom In triggered` / `Zoom Out triggered` / `Reset Zoom triggered` - Quick Look zoom action handled
- `Local event monitor triggered` - Event captured by local key monitor
- `performKeyEquivalent handled the event` - Key equivalent intercepted when Quick Look delivers the shortcut directly to the preview view

#### Expected Behavior

**In Host App** (works):
- Keyboard shortcuts work correctly
- Mouse wheel zoom works
- Pinch gesture works
- Zoom is applied and persisted

**In QuickLook Preview** (partial):
- Mouse wheel zoom and pinch gestures work reliably
- Keyboard shortcuts may be intercepted by system
- Focus handling may require clicking in the window first

### Link Navigation Testing

See:

- [Tests/TEST_LINK_ALERT.md](../../Tests/TEST_LINK_ALERT.md)
- [Tests/fixtures/reading-workflow/origin.md](../../Tests/fixtures/reading-workflow/origin.md)

## Debug Tools

### View Extension Logs

Stream logs from the extension in real-time:

```bash
log stream --predicate 'subsystem == "com.markdownquicklook.app"' --level debug
```

Or manually:
```bash
log stream --predicate 'subsystem contains "com.markdownquicklook"' --level debug
```

### Verify Extension Installation

Check if the extension is registered:

Manually:
```bash
qlmanage -m | grep -i markdown
```

### Fixtures overview

Manual app and Quick Look test fixtures live under `Tests/fixtures/`. Benchmark workloads (Markdown and TSV inputs read by `benchmark/js-bench/bench.mjs`, `RenderBenchmarkTests`, and `benchmark/ql-bench/ql-bench.sh`) live separately under `benchmark/fixtures/`.

## Troubleshooting

### Extension not loading?
1. Check if the app is running
2. Run `qlmanage -m` to list registered extensions
3. Look for `MarkdownPreview.appex`

### Old version cached?
```bash
killall Finder
qlmanage -r
qlmanage -r cache
```

### Zoom shortcuts not working?
1. Click inside the preview window first to give it focus
2. Check logs to see if events are being captured
3. Try with the Host App first to verify it works there
4. Use mouse wheel zoom (CMD + scroll) or pinch gesture as alternative

### No log output?
- Make sure the app is installed: `/Applications/FluxMarkdown.app`
- Check if the process is running: `ps aux | grep MarkdownPreview`

### Still not working?
The issue may be that QuickLook system intercepts CMD+key combinations before they reach the extension. This is a known limitation. Use alternative input methods:
1. Mouse wheel zoom (CMD + scroll) - Most reliable
2. Pinch gesture - Natural for macOS users
3. Use the Host App directly for full keyboard shortcut support

## Helper Scripts (Repo)

| Resource | Purpose |
|----------|---------|
| [Tests/scripts/watch-link-clicks.sh](../../Tests/scripts/watch-link-clicks.sh) | Stream link-click related logs |

For general extension or image-loading log inspection, run `log stream` directly:

```bash
log stream --predicate 'subsystem == "com.markdownquicklook.app"' --level debug
log stream --predicate 'subsystem == "com.markdownquicklook.app" AND eventMessage CONTAINS[c] "image"' --level debug
```

## Automated Tests

- Swift unit tests: `Tests/MarkdownTests/`
- Renderer unit tests: `web-renderer/test/`
- Benchmarks: `benchmark/` (inputs in `benchmark/fixtures/`, runner in `benchmark/run-all.sh`)
