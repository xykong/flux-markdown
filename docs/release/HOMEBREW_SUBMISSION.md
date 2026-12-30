# Homebrew 官方库提交与维护指南

## 双轨策略

| 版本 | 文件 | 安装方式 | 特性 |
|------|------|----------|------|
| **功能版（个人 tap，当前可用）** | `../homebrew-tap/Casks/flux-markdown.rb` | `brew install --cask xykong/tap/flux-markdown` | 内置 vendor 安装脚本、auto_updates、Sparkle livecheck |
| **官方版草稿（需公证后提交）** | `../homebrew-tap/Drafts/flux-markdown-official.rb` | 提交并合入 `Homebrew/homebrew-cask` 后：`brew install --cask flux-markdown` | 纯 `app` stanza，符合官方规范，无自定义安装脚本 |

---

## 首次提交到官方库

### 前提条件（硬性门禁）

- **Apple Developer ID 签名与公证（Notarization）**：官方 `Homebrew/homebrew-cask` CI 会在 macOS 环境中校验应用签名与公证，ad-hoc 签名版本会被拒绝（历史尝试 [`Homebrew/homebrew-cask#259976`](https://github.com/Homebrew/homebrew-cask/pull/259976) 已在 `macos-15-intel` 与 `macos-26` CI 检查中失败并关闭）。在发布包完成 Apple Developer ID 签名与公证前，**不要**向 `Homebrew/homebrew-cask` 提交 PR；Homebrew 用户请继续使用个人 tap：
  ```bash
  brew install --cask xykong/tap/flux-markdown
  ```
- `gh` CLI 已安装且已登录（`gh auth status`）
- 当前版本已 release 并已运行 `./scripts/update-homebrew-cask.sh`
- `./scripts/submit-to-homebrew.sh` 在创建分支或 PR 前会自动检查：
  1. `brew style`（按官方 `Casks/f/flux-markdown.rb` 路径检查）
  2. DMG 的 `sha256` 与官方草稿一致
  3. `FluxMarkdown.app` 已使用 `Developer ID Application:` 签名（拒绝 `adhoc`）
  4. `spctl -a -vvv -t exec` 与 `xcrun stapler validate` 均通过

### 预检与提交

先执行本地只读预检（不 fork、不建 PR）：

```bash
./scripts/submit-to-homebrew.sh --check-only
```

当版本具备有效 Developer ID 签名与公证且 `--check-only` 通过后，再执行正式提交（默认不会自动勾选个人确认项；仅在提交人实际阅读贡献指南并完成本机安装验证后显式传入对应环境变量）：

```bash
HOMEBREW_GUIDELINES_READ=1 HOMEBREW_INSTALL_VERIFIED=1 ./scripts/submit-to-homebrew.sh
```

未设置 `HOMEBREW_GUIDELINES_READ=1` 时，PR 模板中的 `I have read the contribution guidelines` 复选框会保持未勾选状态；未设置 `HOMEBREW_INSTALL_VERIFIED=1` 时，`Verified install works cleanly on macOS` 同样保持未勾选状态。

脚本自动完成：预检（style + 签名/公证）→ Fork → clone → sync upstream → 新分支 → 复制 cask → 最终 style 检查 → 提交 → 创建 PR。

---

## 后续版本更新

### 每次 release 时（文件生成自动化，提交与验收仍需确认）

`update-homebrew-cask.sh` 会同时更新两个文件：

```bash
./scripts/update-homebrew-cask.sh
```

非交互运行准备修改后可能返回 2，需要显式提交、推送，再 fetch/diff 两份远端文件。
本地“已是最新”不等于远端验证通过。按 [发布操作手册](RELEASE_RUNBOOK.md) 完成渠道验收；
官方草稿更新不代表已向上游提交或被接收。

### 官方库版本更新

**推荐：依赖 Homebrew Bot**

PR 合并后，Homebrew 的 `BrewTestBot` 会自动通过 livecheck 检测新版本并提 PR。
只需 approve 即可（Comment `@BrewTestBot approved`）。

**备用：手动提 PR**

请务必从对应版本的冻结发布清单（`build/artifacts/release-manifest-v<VERSION>.json`）解析版本化 DMG 路径，并与公网 GitHub Release 下载校验一致后再计算 `sha256`（不要直接对可变共享副本 `build/artifacts/FluxMarkdown.dmg` 求哈希）：

```bash
set -euo pipefail
VERSION="<NEW_VERSION>"
MANIFEST="build/artifacts/release-manifest-v${VERSION}.json"
DMG_PATH=$(python3 -c 'import json, sys; p = json.load(open(sys.argv[1]))["dmg_path"]; assert isinstance(p, str) and p; print(p)' "$MANIFEST")
MANIFEST_SHA256=$(python3 -c 'import json, re, sys; m=json.load(open(sys.argv[1])); h=m["sha256"][m["dmg_path"]]; assert isinstance(h, str) and re.fullmatch(r"[0-9a-f]{64}", h); print(h)' "$MANIFEST")
[ -f "$DMG_PATH" ] || { echo "Local DMG missing: $DMG_PATH" >&2; exit 1; }
LOCAL_SHA256=$(shasum -a 256 "$DMG_PATH" | awk '{print $1}')
TMP_DL=$(mktemp "${TMPDIR:-/tmp}/flux-hb-check.XXXXXX.dmg")
trap 'rm -f "$TMP_DL"' EXIT
curl -fsSL "https://github.com/xykong/flux-markdown/releases/download/v${VERSION}/FluxMarkdown.dmg" -o "$TMP_DL"
PUBLIC_SHA256=$(shasum -a 256 "$TMP_DL" | awk '{print $1}')
[[ "$MANIFEST_SHA256" =~ ^[0-9a-f]{64}$ ]] || { echo "Invalid manifest SHA256!" >&2; exit 1; }
[ "$LOCAL_SHA256" = "$MANIFEST_SHA256" ] && [ "$PUBLIC_SHA256" = "$MANIFEST_SHA256" ] || { echo "SHA256 mismatch!" >&2; exit 1; }
SHA256="$PUBLIC_SHA256"

cd ~/your-fork/homebrew-cask
git fetch upstream && git merge upstream/master
git checkout -b "bump-flux-markdown-${VERSION}"

sed -i '' "s/version \".*\"/version \"${VERSION}\"/" Casks/f/flux-markdown.rb
sed -i '' "s/sha256 \".*\"/sha256 \"${SHA256}\"/" Casks/f/flux-markdown.rb

brew style Casks/f/flux-markdown.rb

git add Casks/f/flux-markdown.rb
git commit -m "flux-markdown ${VERSION}"
gh pr create --repo Homebrew/homebrew-cask --title "flux-markdown ${VERSION}" --body "Version bump."
```

---

## 两版本差异说明

| 字段 | 功能版（tap） | 官方版草稿 |
|------|-------------|------------|
| `auto_updates` | ✅ `true` | ❌ 官方草稿未启用 |
| 安装方式 | `installer script`（`install-flux-markdown.sh`） | 标准 `app "FluxMarkdown.app"` |
| livecheck | Sparkle + `appcast.xml` | GitHub Latest |
| 签名要求 | 支持当前 ad-hoc 发布包（安装脚本与内置修复可处理本地注册） | 必须 Apple Developer ID 签名并完成公证 |
| caveats | 说明保留默认编辑器关联及 `Help → Repair Quick Look` | 仅 QuickLook 故障排除 |

---

## 常见问题

**Q: 为什么当前还没有合入官方 `Homebrew/homebrew-cask`？**

当前版本采用 ad-hoc 签名发布，尚未配置 Apple Developer ID 签名与公证。官方 `Homebrew/homebrew-cask` 对未公证应用无法通过 CI 检查（参考 [`Homebrew/homebrew-cask#259976`](https://github.com/Homebrew/homebrew-cask/pull/259976)）。后续接入 Apple Developer ID 签名与公证后，通过 `./scripts/submit-to-homebrew.sh --check-only` 即可重新提交。

**Q: 官方合并后与 tap 版如何共存？**

完全兼容。用户可以选择：
- `brew install --cask flux-markdown` — 官方版（标准 `app` 安装）
- `brew install --cask xykong/tap/flux-markdown` — tap 版（完整功能）

从官方版切换到 tap 版：
```bash
brew uninstall --cask flux-markdown
brew install --cask xykong/tap/flux-markdown
```
