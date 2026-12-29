# Zoom Feature

## Quick Start

### How to Use

#### In QuickLook Preview (Select .md file → Press Space)

**Method 1: Mouse Wheel Zoom (RECOMMENDED)**
```
Hold CMD + Scroll Up/Down
```
- Most reliable method
- Works like other Mac apps (Safari, Preview, etc.)

**Method 2: Pinch Gesture**
```
Two-finger pinch on trackpad
```
- Natural gesture for macOS users
- Zoom in (pinch out) / Zoom out (pinch in)

**Method 3: Keyboard Shortcuts**
```
CMD + '+'  or  CMD + '='    → Zoom In
CMD + '-'                    → Zoom Out
CMD + '0'                    → Reset to 100%
```
- May work depending on system configuration
- Click inside preview window first

#### In Host App (Double-click .md file to open)

All methods work:
- ✅ CMD + '+'/'-'/'0'
- ✅ CMD + Scroll Wheel
- ✅ Pinch Gesture

## Features

- **Zoom Range**: 0.5x to 3.0x with 0.1 increments
- **Persistent**: Zoom level is saved and restored across sessions
- **Reading-Column CSS `zoom`**: Scales `#markdown-preview` with `zoom` and `width: auto` while keeping application chrome at 100% and diagram controls counter-scaled via `--diagram-controls-zoom`
- **Multiple Input Methods**: Keyboard, mouse wheel, and trackpad gestures

## Implementation Overview

### Architecture

The zoom functionality is implemented using a hybrid approach:

1. **Swift Native WebView (`Sources/Shared/NativeMagnifyingWebView.swift`)**: Captures zoom commands/gestures, tracks `readingZoom` + `userZoomRevision`, and invokes `window.stepReadingZoom` / `window.requestZoomLevel`
2. **Web Renderer Reading Zoom (`web-renderer/src/reading-zoom.ts`)**: Applies CSS `zoom` to `#markdown-preview`, maintains scroll anchoring, and counter-scales diagram controls
3. **Quick Look & Preferences Integration (`Sources/MarkdownPreview/PreviewViewController.swift`, `Sources/Shared/AppearancePreference.swift`)**: Routes menu/key/wheel/pinch actions to `webView.stepReadingZoom(...)` and persists the zoom level

### Key Components

#### 1. Web Renderer (`web-renderer/src/reading-zoom.ts`)

`applyReadingZoom(level, point, options)` updates `#markdown-preview` directly, explicitly clearing any legacy `transform` and keeping `width: auto` so WebKit computes layout in the zoomed element's units without double-scaling:

```typescript
// web-renderer/src/reading-zoom.ts
root.style.transform = '';
root.style.transformOrigin = '';
root.style.setProperty('zoom', String(zoom));
root.style.setProperty('--diagram-controls-zoom', String(1 / zoom));
root.style.setProperty('width', 'auto');
if (zoom === 1) document.documentElement.style.removeProperty('--zoom-scale');
else document.documentElement.style.setProperty('--zoom-scale', String(zoom));
```

- At **150% (`1.5`)**: `transform: ""`, `transformOrigin: ""`, `zoom: "1.5"`, `--diagram-controls-zoom: "0.6666666666666666"`, `width: "auto"`, and `--zoom-scale: "1.5"` on `document.documentElement`.
- On **Reset (`1.0`)**: `transform: ""`, `transformOrigin: ""`, `zoom: "1"`, `--diagram-controls-zoom: "1"`, `width: "auto"`, and `--zoom-scale` is removed from `document.documentElement`.

#### 2. Swift Integration (`Sources/Shared/NativeMagnifyingWebView.swift` & `Sources/MarkdownPreview/PreviewViewController.swift`)

`NativeMagnifyingWebView` drives reading-column zoom while leaving native chrome at 100%, and `PreviewViewController` routes zoom actions through `webView.stepReadingZoom(...)`:

```swift
// Sources/Shared/NativeMagnifyingWebView.swift
webView.stepReadingZoom(0.1)   // calls window.stepReadingZoom?.(0.1)
webView.stepReadingZoom(-0.1)  // calls window.stepReadingZoom?.(-0.1)
webView.stepReadingZoom(nil)   // resets reading zoom to 1.0
```

#### 3. Preferences Storage (`Sources/Shared/AppearancePreference.swift`)

Persistent storage for zoom level:

```swift
public var zoomLevel: Double {
    get {
        let level = store.double(forKey: zoomLevelKey)
        return level == 0 ? 1.0 : level
    }
    set {
        store.set(newValue, forKey: zoomLevelKey)
        store.synchronize()
    }
}
```

### Event Handling Layers

Multiple event capture mechanisms ensure reliability:

1. **NSEvent Local Monitor**: Captures keyboard events at application level (works in Host App)
2. **performKeyEquivalent**: Intercepts CMD combinations before system processing
3. **keyDown Override**: Standard keyboard event handling
4. **JavaScript Keyboard Events**: Direct event handling in web page
5. **scrollWheel Override**: CMD + scroll wheel zoom handling
6. **Pinch Gesture**: Trackpad pinch-to-zoom support

### Event Flow

1. User performs a zoom action (keyboard shortcut, `Cmd` + scroll wheel, or trackpad pinch)
2. `NativeMagnifyingWebView` / `PreviewViewController` captures the event and calls `stepReadingZoom` or sets `readingZoom` (`window.requestZoomLevel`)
3. `web-renderer/src/reading-zoom.ts` clamps the level to `0.5`–`3.0`, clears `transform`/`transformOrigin`, applies CSS `zoom` with `width: auto` on `#markdown-preview`, sets `--diagram-controls-zoom` to `1 / zoom`, updates `--zoom-scale`, and preserves the reading scroll anchor
4. `NativeMagnifyingWebView` adopts the confirmed zoom level and persists it through `AppearancePreference.zoomLevel`

## Testing

### Quick Test

```bash
open -R Tests/fixtures/zoom-test.md
```

1. Confirm `zoom-test.md` is selected in Finder, then press `Space` explicitly to open QuickLook.
2. Try `Cmd` + scroll wheel, trackpad pinch, or `Cmd` + `+` / `-` / `0`.

### Debug Mode

In a separate terminal window, stream logs while you open and zoom `Tests/fixtures/zoom-test.md` in Finder:

```bash
log stream --predicate 'subsystem == "com.markdownquicklook.app"' --level debug
```

Note that `log stream` only monitors real-time logs — it does not open Finder or start a QuickLook preview. Run `open -R Tests/fixtures/zoom-test.md` and press `Space` in Finder separately.

Look for these log messages:
- `readingZoom in` / `readingZoom out` / `readingZoom reset` - Native zoom step applied
- `Zoom In triggered` / `Zoom Out triggered` / `Reset Zoom triggered` - Keyboard zoom action handled by `PreviewViewController`
- `performKeyEquivalent handled the event` - Emitted only when `performKeyEquivalent` consumes the key event directly

### Expected Behavior

**In Host App** (works perfectly):
- All keyboard shortcuts work
- Mouse wheel zoom works
- Pinch gesture works
- Zoom persists across sessions

**In QuickLook Preview** (partial):
- Keyboard shortcuts may be intercepted by system
- Mouse wheel zoom works reliably
- Pinch gesture works
- Zoom persists across sessions

## Troubleshooting

### Keyboard shortcuts not working in QuickLook?

→ **Use CMD + Scroll Wheel or Pinch Gesture** instead (this is normal for QuickLook)

**Why?** QuickLook extensions run in a restricted environment where macOS intercepts many CMD+key combinations for system use.

### Nothing happens?

1. Click inside the preview window first
2. Make sure file is opened with correct app
3. Check: Right-click .md → Get Info → Open with: "FluxMarkdown"

### Still not working?

Stream logs to see details:

```bash
log stream --predicate 'subsystem == "com.markdownquicklook.app"' --level debug
```

## Technical Notes

### Why Multiple Input Methods?

**QuickLook Limitation**: macOS intercepts many keyboard shortcuts for system use, especially in QuickLook windows. This is why we provide multiple input methods:

1. **Keyboard shortcuts**: Work great in Host App
2. **Mouse wheel zoom**: More reliable in QuickLook (same as Preview.app, Safari)
3. **Pinch gesture**: Most natural for macOS users

### System Limitations

1. **QuickLook owns the window**: The system controls window focus and event routing
2. **Security sandboxing**: QuickLook extensions run in restricted environment
3. **System shortcuts priority**: macOS intercepts many CMD+key combinations for system use
4. **Non-standard window lifecycle**: Preview windows have different event handling than normal app windows

### Why JavaScript Event Handling?

QuickLook preview controllers have limited keyboard event handling because:
- The QuickLook window manages its own event routing
- The system controls window focus and first responder status
- JavaScript keyboard events in WKWebView are more reliable for this use case

## Status

### ✅ Fully Working

- Host App: All input methods (keyboard, scroll, gesture)
- QuickLook: Mouse wheel zoom and pinch gesture
- Zoom persistence across sessions
- Smooth CSS-based scaling
- Range validation (0.5x - 3.0x)

### ⚠️ Partial Support

- QuickLook: Keyboard shortcuts (system may intercept)

### 🔮 Future Enhancements

- Visual zoom indicator (e.g., percentage display in UI)
- Menu items for zoom controls (Host App only)
- Custom zoom levels (preset buttons)
- Animation during zoom transitions
