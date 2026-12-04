# Issue #82 — launch document restoration

On macOS 27.2.1, the prior build reopened the Markdown file on an ordinary relaunch
when AppKit Resume was enabled. The host app's `pendingUpdate` flag was absent.
The Sparkle handoff is independent and explicitly saves a one-shot marker.

The native app preference defaults to on. When disabled, the Application
restoration override declines saved-window requests before AppKit opens a
document. The host keeps the normal welcome view available. The app initializes the
AppKit subclass before entering the SwiftUI app, and forwards all restoration
requests to AppKit unchanged when enabled. This uses the public restoration funnel
in `NSWindowRestoration.h`, which is available on the existing minimum OS.

The updater consumes its pending flag before checking the preference or saved
path. Skipping restoration does not clear recent documents or reading positions.
Explicit opens still go through the existing Finder, URL and Open Recent paths.
The Finder extension does not consume this host-only preference.

For native reproduction use an isolated bundle and document. Enable AppKit Resume
for the test process, open a fixture, quit normally, then launch with no document
and the preference first on and then off. Use a separate fixture to verify
cold explicit opens. Seed `pendingUpdate` in the isolated preference domain to
exercise the app side of a Sparkle relaunch with the switch in both positions.
With the switch off, verify that the welcome window is shown and the marker is
gone, and that turning the switch back on does not replay that marker. This
simulation does not download or install a Sparkle update.

Candidate `v1.63.939` blocked before public release. On Intel macOS 26.7.3,
declining AppKit Resume stopped the document from reopening, but SwiftUI did
not create its welcome window until a second reopen event. Apple Silicon
macOS 27.2.1 showed the welcome window automatically. The host now waits for
the normal launch handlers, then presents the same WelcomeView if restoration
is off and neither a visible main window nor an open document exists. The
native fixture must see that first welcome window without a second reopen.
