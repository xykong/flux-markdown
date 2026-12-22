#!/bin/bash
# Isolated Local Sparkle Update Testing Script
# Never modifies git worktree, stash, index, .version, or /Applications/FluxMarkdown.app.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

SOURCE_APP="${1:-}"
WORK_DIR=""
HTTP_PID=""
HTTP_LSTART=""
SUCCESS=0

pid_lstart() {
    LC_ALL=C /bin/ps -p "$1" -o lstart= 2>/dev/null | /usr/bin/tr -s ' ' | /usr/bin/sed 's/^ *//;s/ *$//'
}
pid_lstart_retry() {
    local pid=$1 val="" i=0
    while [ "$i" -lt 6 ]; do
        val=$(pid_lstart "$pid")
        if [ -n "$val" ]; then printf '%s' "$val"; return 0; fi
        kill -0 "$pid" 2>/dev/null || return 0
        sleep 0.05
        i=$((i+1))
    done
}
pid_ppid() {
    LC_ALL=C /bin/ps -p "$1" -o ppid= 2>/dev/null | /usr/bin/tr -d ' '
}
stop_owned_http_server() {
    [ -n "$HTTP_PID" ] || return 0
    if ! kill -0 "$HTTP_PID" 2>/dev/null; then
        wait "$HTTP_PID" 2>/dev/null || true
        HTTP_PID=""
        HTTP_LSTART=""
        return 0
    fi
    if [ -z "$HTTP_LSTART" ] || [ "$(pid_lstart "$HTTP_PID")" != "$HTTP_LSTART" ] || [ "$(pid_ppid "$HTTP_PID")" != "$$" ]; then
        return 1
    fi
    kill -TERM "$HTTP_PID" >/dev/null 2>&1 || true
    local ticks=0
    while kill -0 "$HTTP_PID" 2>/dev/null && [ "$ticks" -lt 25 ]; do
        sleep 0.1
        ticks=$((ticks + 1))
    done
    if kill -0 "$HTTP_PID" 2>/dev/null; then
        if [ "$(pid_lstart "$HTTP_PID")" = "$HTTP_LSTART" ] && [ "$(pid_ppid "$HTTP_PID")" = "$$" ]; then
            kill -KILL "$HTTP_PID" >/dev/null 2>&1 || true
            sleep 0.1
        fi
    fi
    if kill -0 "$HTTP_PID" 2>/dev/null; then
        return 1
    fi
    wait "$HTTP_PID" 2>/dev/null || true
    HTTP_PID=""
    HTTP_LSTART=""
    return 0
}

SIGNAL_EXIT=0
cleanup() {
    local code=$?
    trap '' HUP INT TERM
    if [ "$SIGNAL_EXIT" -ne 0 ]; then
        code="$SIGNAL_EXIT"
    fi
    if [ "$SUCCESS" -ne 1 ]; then
        if ! stop_owned_http_server; then
            echo "⚠️  Could not confirm loopback HTTP server shutdown (pid=${HTTP_PID:-unknown}); retaining diagnostics at $WORK_DIR" >&2
            exit "$code"
        fi
        if [ -n "$WORK_DIR" ] && [ -d "$WORK_DIR" ]; then
            rm -rf "$WORK_DIR"
        fi
    fi
    exit "$code"
}
on_signal() {
    SIGNAL_EXIT=$((128 + $1))
    exit "$SIGNAL_EXIT"
}
trap cleanup EXIT
trap 'on_signal 1' HUP
trap 'on_signal 2' INT
trap 'on_signal 15' TERM

if [ -z "$SOURCE_APP" ]; then
    if [ -d "/Applications/FluxMarkdown.app" ]; then
        SOURCE_APP="/Applications/FluxMarkdown.app"
    else
        echo "❌ Usage: $0 [/path/to/built/FluxMarkdown.app]" >&2
        echo "   Provide a built FluxMarkdown.app (or build first with 'make app LOCAL_DEPLOYMENT_TARGET=12.0')." >&2
        exit 2
    fi
fi

[ -d "$SOURCE_APP" ] && [ -f "$SOURCE_APP/Contents/Info.plist" ] || {
    echo "❌ Invalid application bundle: $SOURCE_APP" >&2
    exit 2
}

BUNDLE_ID=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$SOURCE_APP/Contents/Info.plist" 2>/dev/null || true)
[ "$BUNDLE_ID" = "com.xykong.Markdown" ] || {
    echo "❌ Expected FluxMarkdown bundle identifier (got: '$BUNDLE_ID')" >&2
    exit 2
}

ORIG_VERSION=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$SOURCE_APP/Contents/Info.plist")
ORIG_BUILD=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$SOURCE_APP/Contents/Info.plist")
if ! [[ "$ORIG_BUILD" =~ ^[0-9]+$ ]]; then
    echo "❌ Invalid CFBundleVersion in source app: '$ORIG_BUILD'" >&2
    exit 1
fi

OLD_BUILD=$((ORIG_BUILD > 1 ? ORIG_BUILD - 1 : 0))
OLD_VERSION="0.0.${OLD_BUILD}"

WORK_DIR=$(umask 077 && mktemp -d "${TMPDIR:-/tmp}/flux-sparkle-local-test.XXXXXX")
OLD_APP="$WORK_DIR/FluxMarkdown-old.app"
NEW_APP="$WORK_DIR/FluxMarkdown-new.app"
UPDATE_ZIP="$WORK_DIR/FluxMarkdown-update.zip"

echo "════════════════════════════════════════════════════════════════"
echo "  🧪 Isolated Local Sparkle Update Fixture"
echo "════════════════════════════════════════════════════════════════"
echo "   Source app (read-only): $SOURCE_APP (v$ORIG_VERSION, build $ORIG_BUILD)"
echo "   Disposable workspace:   $WORK_DIR"
echo "   Note: git worktree, stash, index, and /Applications are NEVER modified."
echo ""

# 1. Create disposable old & new app copies (signed with an ephemeral Ed25519 key pair)
/usr/bin/ditto "$SOURCE_APP" "$NEW_APP"
/usr/bin/ditto "$SOURCE_APP" "$OLD_APP"

# Generate ephemeral Ed25519 key pair for this disposable test run.
OPENSSL_BIN=""
for candidate in "${FLUX_OPENSSL_BIN:-}" /opt/homebrew/opt/openssl@3/bin/openssl /usr/local/opt/openssl@3/bin/openssl "$(command -v openssl 2>/dev/null || true)"; do
    if [ -n "$candidate" ] && [ -x "$candidate" ] && "$candidate" version 2>/dev/null | grep -vq "LibreSSL"; then
        OPENSSL_BIN="$candidate"
        break
    fi
done
if [ -z "$OPENSSL_BIN" ]; then
    echo "❌ OpenSSL 3 is required to sign the disposable local Sparkle archive (install with: brew install openssl@3)." >&2
    exit 1
fi

KEY_PRIV="$WORK_DIR/ephemeral-ed25519.pem"
KEY_PUB_DER="$WORK_DIR/ephemeral-ed25519.pub.der"
"$OPENSSL_BIN" genpkey -algorithm ed25519 -out "$KEY_PRIV" >/dev/null 2>&1
chmod 600 "$KEY_PRIV"
"$OPENSSL_BIN" pkey -in "$KEY_PRIV" -pubout -outform DER -out "$KEY_PUB_DER" >/dev/null 2>&1

EPHEMERAL_PUBKEY=$(python3 - "$KEY_PUB_DER" <<'PY'
import base64, sys
from pathlib import Path
der = Path(sys.argv[1]).read_bytes()
prefix = bytes.fromhex("302a300506032b6570032100")
assert len(der) == 44 and der.startswith(prefix)
print(base64.b64encode(der[len(prefix):]).decode("ascii"))
PY
)

# Start a loopback-only (127.0.0.1) ephemeral HTTP server FIRST so BOTH the new and old app copies
# receive the exact loopback SUFeedURL and ephemeral SUPublicEDKey before signing/archiving (P2-07, B9-28).
SERVE_DIR="$WORK_DIR/www"
mkdir -p "$SERVE_DIR"
FEED_SUBDIR="${FLUX_LOCAL_UPDATE_SUBDIR:-}"
ZIP_BASENAME="FluxMarkdown-update.zip"
if [ -n "$FEED_SUBDIR" ]; then
    # B12-28: Validate FLUX_LOCAL_UPDATE_SUBDIR strictly as a safe relative subdirectory inside
    # SERVE_DIR (rejecting absolute paths, `..` parent traversal, backslashes, or symlinks escaping
    # SERVE_DIR) while preserving spaces and punctuation.
    VALIDATED_SUBDIR=$(python3 - "$SERVE_DIR" "$FEED_SUBDIR" <<'PY_SUBDIR'
import os, sys
from pathlib import Path, PurePosixPath

serve_root = Path(sys.argv[1]).resolve()
raw = sys.argv[2]
if "\0" in raw or "\\" in raw or raw.startswith("/"):
    sys.exit(f"❌ FLUX_LOCAL_UPDATE_SUBDIR must be a relative POSIX subdirectory inside server root (got: {raw!r})")
parts = [p for p in raw.split("/") if p != ""]
if not parts or any(p in (".", "..") for p in parts):
    sys.exit(f"❌ FLUX_LOCAL_UPDATE_SUBDIR must not contain '.' or '..' traversal components (got: {raw!r})")
rel = PurePosixPath(*parts)
candidate = (serve_root / Path(*parts)).resolve()
try:
    candidate.relative_to(serve_root)
except ValueError:
    sys.exit(f"❌ FLUX_LOCAL_UPDATE_SUBDIR escapes disposable server root: {raw!r}")
if candidate == serve_root:
    sys.exit(f"❌ FLUX_LOCAL_UPDATE_SUBDIR must point to a subdirectory inside server root: {raw!r}")
print(rel.as_posix())
PY_SUBDIR
    )
    FEED_SUBDIR="$VALIDATED_SUBDIR"
    mkdir -p "$SERVE_DIR/$FEED_SUBDIR"
    python3 - "$SERVE_DIR" "$SERVE_DIR/$FEED_SUBDIR" <<'PY_SUBDIR_POST'
import sys
from pathlib import Path
root = Path(sys.argv[1]).resolve()
dest = Path(sys.argv[2]).resolve()
try:
    dest.relative_to(root)
except ValueError:
    sys.exit(f"❌ Resolved FLUX_LOCAL_UPDATE_SUBDIR destination escapes server root: {dest}")
PY_SUBDIR_POST
    ZIP_REL_PATH="$FEED_SUBDIR/$ZIP_BASENAME"
else
    ZIP_REL_PATH="$ZIP_BASENAME"
fi
APPCAST_PATH="$SERVE_DIR/appcast.xml"
SERVER_INFO="$WORK_DIR/server.json"
SERVER_PID_FILE="$WORK_DIR/server.pid"
HANDOFF_FILE="$WORK_DIR/server-handoff.ready"

python3 -c '
import functools, http.server, json, os, pathlib, socketserver, subprocess, sys, threading, time
serve_dir, info_path, pid_path, parent_pid_str, handoff_path = sys.argv[1:6]
parent_pid = int(parent_pid_str)
handler = functools.partial(http.server.SimpleHTTPRequestHandler, directory=serve_dir)
class QuietServer(socketserver.TCPServer):
    allow_reuse_address = True
with QuietServer(("127.0.0.1", 0), handler) as httpd:
    port = httpd.server_address[1]
    pid = os.getpid()
    lstart = " ".join(subprocess.check_output(["/bin/ps", "-p", str(pid), "-o", "lstart="], text=True, env=dict(os.environ, LC_ALL="C")).split())
    pathlib.Path(pid_path).write_text(str(pid), encoding="utf-8")
    tmp_info = info_path + ".tmp"
    pathlib.Path(tmp_info).write_text(
        json.dumps({"host": "127.0.0.1", "port": port, "pid": pid, "lstart": lstart, "serve_dir": serve_dir}),
        encoding="utf-8",
    )
    os.replace(tmp_info, info_path)
    # Monitor parent liveness until explicit handoff so early interruption never orphans the server (B8-25).
    def watch_parent():
        while not os.path.exists(handoff_path):
            if os.getppid() != parent_pid:
                httpd.shutdown()
                return
            try:
                os.kill(parent_pid, 0)
            except OSError:
                httpd.shutdown()
                return
            time.sleep(0.1)
    threading.Thread(target=watch_parent, daemon=True).start()
    httpd.serve_forever()
' "$SERVE_DIR" "$SERVER_INFO" "$SERVER_PID_FILE" "$$" "$HANDOFF_FILE" >/dev/null 2>&1 &
HTTP_PID=$!
# Capture child identity immediately at launch BEFORE waiting for server.json (B8-25).
HTTP_LSTART=$(pid_lstart_retry "$HTTP_PID")

PORT=""
for _ in $(seq 1 50); do
    if [ -s "$SERVER_INFO" ]; then
        PORT=$(python3 -c 'import json, pathlib, sys; print(json.loads(pathlib.Path(sys.argv[1]).read_text())["port"])' "$SERVER_INFO")
        if [ -z "$HTTP_LSTART" ]; then
            HTTP_LSTART=$(python3 -c 'import json, pathlib, sys; print(json.loads(pathlib.Path(sys.argv[1]).read_text()).get("lstart", ""))' "$SERVER_INFO")
        fi
        break
    fi
    sleep 0.05
done
if [ -z "$PORT" ]; then
    echo "❌ Failed to start loopback HTTP server for local Sparkle feed." >&2
    exit 1
fi
LOCAL_FEED_URL="http://127.0.0.1:${PORT}/appcast.xml"

# Configure new app copy with BOTH ephemeral public key AND loopback SUFeedURL before signing & zipping
# so subsequent update checks after upgrading stay inside the isolated local fixture (B9-28).
/usr/libexec/PlistBuddy -c "Set :SUPublicEDKey $EPHEMERAL_PUBKEY" "$NEW_APP/Contents/Info.plist" 2>/dev/null || \
    /usr/libexec/PlistBuddy -c "Add :SUPublicEDKey string $EPHEMERAL_PUBKEY" "$NEW_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :SUFeedURL $LOCAL_FEED_URL" "$NEW_APP/Contents/Info.plist" 2>/dev/null || \
    /usr/libexec/PlistBuddy -c "Add :SUFeedURL string $LOCAL_FEED_URL" "$NEW_APP/Contents/Info.plist"
/usr/bin/codesign --force --deep --sign - "$NEW_APP" >/dev/null 2>&1
/usr/bin/codesign --verify --deep --strict "$NEW_APP"

# Package disposable update zip and sign it with the ephemeral Ed25519 key.
/usr/bin/ditto -c -k --sequesterRsrc --keepParent "$NEW_APP" "$UPDATE_ZIP"
# Read back archived Info.plist inside UPDATE_ZIP to verify local feed & ephemeral key survived packaging (B9-28).
python3 - "$UPDATE_ZIP" "$LOCAL_FEED_URL" "$EPHEMERAL_PUBKEY" <<'PY_VERIFY_NEW'
import plistlib, sys, zipfile
zip_path, expected_feed, expected_key = sys.argv[1:4]
with zipfile.ZipFile(zip_path) as zf:
    plist_bytes = zf.read("FluxMarkdown-new.app/Contents/Info.plist")
info = plistlib.loads(plist_bytes)
if info.get("SUFeedURL") != expected_feed:
    sys.exit(f"❌ Archived new app SUFeedURL mismatch: {info.get('SUFeedURL')!r} != {expected_feed!r}")
if info.get("SUPublicEDKey") != expected_key:
    sys.exit("❌ Archived new app SUPublicEDKey mismatch")
PY_VERIFY_NEW
ln -sf "$UPDATE_ZIP" "$SERVE_DIR/$ZIP_REL_PATH"
UPDATE_SIZE=$(python3 -c 'import pathlib, sys; print(pathlib.Path(sys.argv[1]).stat().st_size)' "$UPDATE_ZIP")
SIG_BIN="$WORK_DIR/update.sig"
"$OPENSSL_BIN" pkeyutl -sign -inkey "$KEY_PRIV" -rawin -in "$UPDATE_ZIP" -out "$SIG_BIN"
UPDATE_SIG=$(python3 -c 'import base64, pathlib, sys; print(base64.b64encode(pathlib.Path(sys.argv[1]).read_bytes()).decode("ascii"))' "$SIG_BIN")
python3 "$SCRIPT_DIR/verify-ed25519.py" "$UPDATE_ZIP" "$UPDATE_SIG" "$EPHEMERAL_PUBKEY"

PUB_DATE=$(LC_ALL=C date -u +"%a, %d %b %Y %H:%M:%S +0000")
APPCAST_FEED_URI=$(python3 - "$APPCAST_PATH" "$PORT" "$ZIP_REL_PATH" "$ORIG_VERSION" "$ORIG_BUILD" "$OLD_BUILD" "$PUB_DATE" "$UPDATE_SIG" "$UPDATE_SIZE" "$EPHEMERAL_PUBKEY" "$SCRIPT_DIR/verify-ed25519.py" "$WORK_DIR/fetched-update.zip" <<'PY'
from __future__ import annotations

from pathlib import Path
import subprocess
import sys
import urllib.parse
import urllib.request
import xml.etree.ElementTree as ET

appcast_path = Path(sys.argv[1]).resolve()
port = int(sys.argv[2])
zip_rel_path = sys.argv[3]
orig_version, orig_build, old_build, pub_date, update_sig, update_size, pubkey, verify_script, fetched_zip = sys.argv[4:13]

base_url = f"http://127.0.0.1:{port}"
encoded_rel = "/".join(urllib.parse.quote(seg, safe="") for seg in zip_rel_path.split("/") if seg)
enclosure_url = f"{base_url}/{encoded_rel}"
feed_url = f"{base_url}/appcast.xml"

SPARKLE_NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"
ET.register_namespace("sparkle", SPARKLE_NS)

rss = ET.Element("rss", {"version": "2.0"})
channel = ET.SubElement(rss, "channel")
ET.SubElement(channel, "title").text = "FluxMarkdown (Isolated Local Test)"
item = ET.SubElement(channel, "item")
ET.SubElement(item, "title").text = f"Version {orig_version}"
ET.SubElement(item, f"{{{SPARKLE_NS}}}version").text = orig_build
ET.SubElement(item, f"{{{SPARKLE_NS}}}shortVersionString").text = orig_version
ET.SubElement(item, f"{{{SPARKLE_NS}}}minimumSystemVersion").text = "11.0"
ET.SubElement(item, "pubDate").text = pub_date
ET.SubElement(
    item,
    "enclosure",
    {
        "url": enclosure_url,
        f"{{{SPARKLE_NS}}}edSignature": update_sig,
        "length": update_size,
        "type": "application/octet-stream",
    },
)
ET.SubElement(item, "description").text = "<h2>Isolated Local Update Fixture</h2>"

xml_bytes = ET.tostring(rss, encoding="utf-8", xml_declaration=True)
appcast_path.write_bytes(xml_bytes)

# Validate round-trip HTTP fetch, Sparkle SUAppcastItem invariants (HTTP/HTTPS scheme, version ordering,
# single enclosure, matching length), and Ed25519 signature over the HTTP-downloaded archive (P2-07).
with urllib.request.urlopen(feed_url, timeout=5) as resp:
    fetched_xml = resp.read()
parsed = ET.fromstring(fetched_xml)
items = parsed.findall("./channel/item")
if len(items) != 1:
    sys.exit("❌ Generated local appcast.xml must contain exactly 1 item")
parsed_item = items[0]
enclosures = parsed_item.findall("enclosure")
if len(enclosures) != 1:
    sys.exit("❌ Generated local appcast.xml must contain exactly 1 enclosure")
enc = enclosures[0]
enc_url = enc.get("url") or ""
parsed_url = urllib.parse.urlsplit(enc_url)
if parsed_url.scheme not in ("http", "https") or parsed_url.hostname != "127.0.0.1" or enc_url != enclosure_url:
    sys.exit(f"❌ Enclosure URL failed Sparkle HTTP/HTTPS loopback validation: {enc_url!r}")
if int(parsed_item.findtext(f"{{{SPARKLE_NS}}}version") or "0") <= int(old_build):
    sys.exit("❌ Candidate build does not exceed old app build")
with urllib.request.urlopen(enc_url, timeout=5) as zresp:
    downloaded = zresp.read()
if len(downloaded) != int(update_size):
    sys.exit("❌ Loopback HTTP server enclosure size mismatch")
fetched_path = Path(fetched_zip)
fetched_path.write_bytes(downloaded)
subprocess.run(
    [sys.executable, verify_script, str(fetched_path), enc.get(f"{{{SPARKLE_NS}}}edSignature") or "", pubkey],
    check=True,
    stdout=subprocess.DEVNULL,
)
fetched_path.unlink(missing_ok=True)
print(feed_url)
PY
)

# If the source bundle includes Sparkle.framework, run an in-process Objective-C check against
# Sparkle's own SUAppcastItem / SUStandardVersionComparator via dlopen (no Headers required) to
# verify item construction, version ordering, and minimumSystemVersion compatibility (including a
# negative control for an incompatible minimumSystemVersion) (P2-07, B5-12).
SPARKLE_BIN="$SOURCE_APP/Contents/Frameworks/Sparkle.framework/Sparkle"
if [ -f "$SPARKLE_BIN" ] && [ -x /usr/bin/clang ]; then
    SPARKLE_PROBE_SRC="$WORK_DIR/sparkle_probe.m"
    SPARKLE_PROBE_BIN="$WORK_DIR/sparkle_probe"
    cat > "$SPARKLE_PROBE_SRC" <<'OBJC'
#import <Foundation/Foundation.h>
#import <dlfcn.h>

@protocol FluxSUAppcastItem <NSObject>
@property (nonatomic, copy, readonly) NSString *versionString;
@property (nonatomic, copy, readonly) NSString *displayVersionString;
@property (nonatomic, copy, readonly, nullable) NSString *minimumSystemVersion;
@property (nonatomic, readonly, nullable) NSURL *fileURL;
- (nullable instancetype)initWithDictionary:(NSDictionary *)dict
                              relativeToURL:(nullable NSURL *)appcastURL
                              failureReason:(NSString * _Nullable __autoreleasing * _Nullable)error;
@end

@protocol FluxSUVersionComparator <NSObject>
+ (id<FluxSUVersionComparator>)defaultComparator;
- (NSComparisonResult)compareVersion:(NSString *)versionA toVersion:(NSString *)versionB;
@end

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc < 5) return 2;
        if (!dlopen(argv[1], RTLD_NOW | RTLD_GLOBAL)) {
            fprintf(stderr, "Failed to load Sparkle.framework: %s\n", dlerror());
            return 1;
        }
        Class itemCls = NSClassFromString(@"SUAppcastItem");
        Class cmpCls = NSClassFromString(@"SUStandardVersionComparator");
        if (!itemCls || !cmpCls) {
            fprintf(stderr, "Missing SUAppcastItem or SUStandardVersionComparator in Sparkle.framework\n");
            return 1;
        }
        NSString *feedURLStr = [NSString stringWithUTF8String:argv[2]];
        NSString *oldBuild = [NSString stringWithUTF8String:argv[3]];
        NSString *expectedVersion = [NSString stringWithUTF8String:argv[4]];
        NSData *xmlData = [NSData dataWithContentsOfURL:[NSURL URLWithString:feedURLStr]];
        if (!xmlData) { fprintf(stderr, "Failed to fetch loopback appcast\n"); return 1; }
        NSXMLDocument *doc = [[NSXMLDocument alloc] initWithData:xmlData options:0 error:nil];
        NSArray<NSXMLElement *> *items = [doc nodesForXPath:@"/rss/channel/item" error:nil];
        if (items.count != 1) { fprintf(stderr, "Expected 1 item\n"); return 1; }
        NSXMLElement *item = items[0];
        NSXMLElement *enc = [[item elementsForName:@"enclosure"] firstObject];
        NSString *encURLStr = [[enc attributeForName:@"url"] stringValue];
        NSString *verStr = [[[item elementsForName:@"sparkle:version"] firstObject] stringValue];
        NSString *shortVer = [[[item elementsForName:@"sparkle:shortVersionString"] firstObject] stringValue];
        NSString *minSysVer = [[[item elementsForName:@"sparkle:minimumSystemVersion"] firstObject] stringValue];
        NSString *edSig = [[enc attributeForName:@"sparkle:edSignature"] stringValue];
        NSString *length = [[enc attributeForName:@"length"] stringValue];
        NSMutableDictionary *dict = [@{
            @"title": [[[item elementsForName:@"title"] firstObject] stringValue] ?: @"",
            @"sparkle:version": verStr ?: @"",
            @"sparkle:shortVersionString": shortVer ?: @"",
            @"enclosure": @{
                @"url": encURLStr ?: @"",
                @"sparkle:edSignature": edSig ?: @"",
                @"length": length ?: @"",
                @"type": @"application/octet-stream",
            },
        } mutableCopy];
        if (minSysVer.length > 0) {
            dict[@"sparkle:minimumSystemVersion"] = minSysVer;
        }
        NSString *errMsg = nil;
        id<FluxSUAppcastItem> parsed = [[itemCls alloc] initWithDictionary:dict
                                                             relativeToURL:[NSURL URLWithString:feedURLStr]
                                                             failureReason:&errMsg];
        if (!parsed || !parsed.fileURL) {
            fprintf(stderr, "Sparkle SUAppcastItem rejected local feed: %s\n", [errMsg UTF8String]);
            return 1;
        }
        if (![parsed.displayVersionString isEqualToString:expectedVersion]) {
            fprintf(stderr, "Sparkle displayVersionString mismatch: %s\n", [parsed.displayVersionString UTF8String]);
            return 1;
        }
        id<FluxSUVersionComparator> cmp = [(id)cmpCls defaultComparator];
        if ([cmp compareVersion:oldBuild toVersion:parsed.versionString] != NSOrderedAscending) {
            fprintf(stderr, "Sparkle did not consider candidate newer than old build\n");
            return 1;
        }
        NSOperatingSystemVersion osVer = [[NSProcessInfo processInfo] operatingSystemVersion];
        NSString *currentOS = [NSString stringWithFormat:@"%ld.%ld.%ld",
            (long)osVer.majorVersion, (long)osVer.minorVersion, (long)osVer.patchVersion];
        if (minSysVer.length > 0) {
            if (![parsed.minimumSystemVersion isEqualToString:minSysVer]) {
                fprintf(stderr, "Sparkle minimumSystemVersion mismatch: %s\n", [parsed.minimumSystemVersion UTF8String]);
                return 1;
            }
            if ([cmp compareVersion:parsed.minimumSystemVersion toVersion:currentOS] == NSOrderedDescending) {
                fprintf(stderr, "Candidate minimumSystemVersion %s exceeds current macOS %s\n",
                    [parsed.minimumSystemVersion UTF8String], [currentOS UTF8String]);
                return 1;
            }
        }
        // Negative control: an item requiring macOS 99.0 must be detected as incompatible with current macOS (B5-12).
        NSMutableDictionary *incompatDict = [dict mutableCopy];
        incompatDict[@"sparkle:minimumSystemVersion"] = @"99.0";
        NSString *incompatErr = nil;
        id<FluxSUAppcastItem> incompatItem = [[itemCls alloc] initWithDictionary:incompatDict
                                                                   relativeToURL:[NSURL URLWithString:feedURLStr]
                                                                   failureReason:&incompatErr];
        if (!incompatItem || ![incompatItem.minimumSystemVersion isEqualToString:@"99.0"] ||
            [cmp compareVersion:incompatItem.minimumSystemVersion toVersion:currentOS] != NSOrderedDescending) {
            fprintf(stderr, "Negative control failed: minimumSystemVersion=99.0 was not rejected as incompatible\n");
            return 1;
        }
        return 0;
    }
}
OBJC
    /usr/bin/clang -fobjc-arc -framework Foundation "$SPARKLE_PROBE_SRC" -o "$SPARKLE_PROBE_BIN"
    "$SPARKLE_PROBE_BIN" "$SPARKLE_BIN" "$APPCAST_FEED_URI" "$OLD_BUILD" "$ORIG_VERSION"
    echo "✅ Sparkle.framework SUAppcastItem constructed item & SUStandardVersionComparator verified v$ORIG_VERSION ordering + minimumSystemVersion compatibility (live Sparkle UI upgrade not executed)"
    rm -f "$SPARKLE_PROBE_SRC" "$SPARKLE_PROBE_BIN"
fi

# Configure disposable old app copy with lower version, ephemeral key, and loopback HTTP feed URL, then re-sign ad-hoc.
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $OLD_VERSION" "$OLD_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $OLD_BUILD" "$OLD_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :SUPublicEDKey $EPHEMERAL_PUBKEY" "$OLD_APP/Contents/Info.plist" 2>/dev/null || \
    /usr/libexec/PlistBuddy -c "Add :SUPublicEDKey string $EPHEMERAL_PUBKEY" "$OLD_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :SUFeedURL $APPCAST_FEED_URI" "$OLD_APP/Contents/Info.plist" 2>/dev/null || \
    /usr/libexec/PlistBuddy -c "Add :SUFeedURL string $APPCAST_FEED_URI" "$OLD_APP/Contents/Info.plist"
/usr/bin/codesign --force --deep --sign - "$OLD_APP" >/dev/null 2>&1
/usr/bin/codesign --verify --deep --strict "$OLD_APP"
python3 - "$OLD_APP/Contents/Info.plist" "$APPCAST_FEED_URI" "$EPHEMERAL_PUBKEY" <<'PY_VERIFY_OLD'
import pathlib, plistlib, sys
plist_path, expected_feed, expected_key = sys.argv[1:4]
info = plistlib.loads(pathlib.Path(plist_path).read_bytes())
if info.get("SUFeedURL") != expected_feed:
    sys.exit(f"❌ Old app SUFeedURL mismatch: {info.get('SUFeedURL')!r} != {expected_feed!r}")
if info.get("SUPublicEDKey") != expected_key:
    sys.exit("❌ Old app SUPublicEDKey mismatch")
PY_VERIFY_OLD

if [ "${FLUX_LOCAL_UPDATE_STOP_SERVER:-0}" = "1" ]; then
    stop_owned_http_server
else
    # Generate identity-checked cleanup helper BEFORE releasing server parent-liveness guard (B7-26, B8-25, B9-27, B10-31).
    # Use a single-quoted heredoc locating server.json relative to stop-server.sh at runtime so TMPDIR
    # paths containing `$VAR` or shell metacharacters are never re-expanded under `set -u`.
    cat > "$WORK_DIR/stop-server.sh" <<'STOP_EOF'
#!/bin/bash
set -euo pipefail
export LC_ALL=C
STOP_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
python3 - "$STOP_SCRIPT_DIR/server.json" <<'PY'
import errno, json, os, pathlib, signal, subprocess, sys, time

info = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding='utf-8'))
pid = int(info['pid'])
expected_lstart = ' '.join(str(info.get('lstart', '')).split())
expected_serve_dir = str(info.get('serve_dir', '')).strip()
ps_bin = os.environ.get('FLUX_STOP_SERVER_PS_BIN', '/bin/ps')

def is_pid_absent(target_pid):
    try:
        os.kill(target_pid, 0)
        return False
    except ProcessLookupError:
        return True
    except PermissionError:
        return False

def query_identity(target_pid):
    lstart_out = subprocess.check_output([ps_bin, '-p', str(target_pid), '-o', 'lstart='], text=True, stderr=subprocess.DEVNULL, timeout=5)
    args_out = subprocess.check_output([ps_bin, '-p', str(target_pid), '-o', 'args='], text=True, stderr=subprocess.DEVNULL, timeout=5)
    return ' '.join(lstart_out.split()), args_out

if is_pid_absent(pid):
    sys.exit(0)

if not expected_lstart or not expected_serve_dir:
    sys.stderr.write(f'Refusing to stop server pid={pid}: incomplete identity record; retaining workspace.\n')
    sys.exit(1)

try:
    cur_lstart, cur_cmd = query_identity(pid)
except (OSError, subprocess.SubprocessError):
    if is_pid_absent(pid):
        sys.exit(0)
    sys.stderr.write(f'Refusing to stop server pid={pid}: failed to query process identity; retaining workspace.\n')
    sys.exit(1)

if cur_lstart != expected_lstart or 'SimpleHTTPRequestHandler' not in cur_cmd or expected_serve_dir not in cur_cmd:
    if is_pid_absent(pid):
        sys.exit(0)
    sys.stderr.write(f'Refusing to stop pid={pid}: process identity does not match recorded local update server; retaining workspace.\n')
    sys.exit(1)

try:
    os.kill(pid, signal.SIGTERM)
except ProcessLookupError:
    sys.exit(0)

deadline = time.monotonic() + 5.0
while time.monotonic() < deadline:
    if is_pid_absent(pid):
        sys.exit(0)
    try:
        poll_lstart, _ = query_identity(pid)
        if poll_lstart and poll_lstart != expected_lstart:
            # Original process exited and PID was reused.
            sys.exit(0)
    except (OSError, subprocess.SubprocessError):
        if is_pid_absent(pid):
            sys.exit(0)
    time.sleep(0.1)

sys.stderr.write(f'Local update server pid={pid} did not exit within 5s after SIGTERM; retaining workspace.\n')
sys.exit(1)
PY
STOP_EOF
    chmod 700 "$WORK_DIR/stop-server.sh"
    : > "$HANDOFF_FILE"
fi

SUCCESS=1
echo "✅ Isolated local update fixture prepared (zero mutations to repo or /Applications)."
echo "⚠️  ACCOUNT ISOLATION WARNING (B7-36): The prepared bundle keeps CFBundleIdentifier=com.xykong.Markdown."
echo "   Preparing it is read-only, but LAUNCHING it shares user defaults, Sparkle caches, and launchd jobs"
echo "   with the installed app. Only launch it in a dedicated test macOS user account or snapshot VM."
echo ""
echo "   Disposable old app: $OLD_APP (v$OLD_VERSION, build $OLD_BUILD)"
echo "   Signed update zip:  $UPDATE_ZIP (v$ORIG_VERSION, build $ORIG_BUILD, $UPDATE_SIZE bytes)"
echo "   Local appcast:      $APPCAST_PATH"
echo "   Loopback feed URL:  $APPCAST_FEED_URI"
if [ -n "$HTTP_PID" ]; then
    echo "   Loopback server PID: $HTTP_PID (start: $HTTP_LSTART)"
fi
echo ""
OLD_APP_QUOTED=$(printf '%q' "$OLD_APP")
WORK_DIR_QUOTED=$(printf '%q' "$WORK_DIR")
STOP_HELPER_QUOTED=$(printf '%q' "$WORK_DIR/stop-server.sh")
echo "🧪 To run manually (inside an isolated test account / VM only):"
echo "   open $OLD_APP_QUOTED"
echo ""
echo "🗑️  Cleanup when finished:"
if [ -n "$HTTP_PID" ]; then
    echo "   $STOP_HELPER_QUOTED && rm -rf $WORK_DIR_QUOTED"
else
    echo "   rm -rf $WORK_DIR_QUOTED"
fi
