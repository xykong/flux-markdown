# Sparkle Auto Update (FluxMarkdown)

> 目标：让 **FluxMarkdown** 使用 Sparkle 实现应用内自动更新。
> 
> 结论：**不需要启用 GitHub Pages**。推荐直接使用 `raw.githubusercontent.com` 托管 `appcast.xml`。

---

## 1. 更新源（SUFeedURL）

Sparkle 需要访问 `appcast.xml` 来检查更新。

### 方法 1（推荐）：GitHub Raw（无需 Pages）

在 `Sources/Markdown/Info.plist` 中设置：

```xml
<key>SUFeedURL</key>
<string>https://raw.githubusercontent.com/xykong/flux-markdown/master/appcast.xml</string>
```

优点：
- 无需 GitHub Pages
- 链路简单，稳定可控

注意：
- 必须使用 **raw** URL（返回 XML 原文），不要用 GitHub 的 `blob` 页面 URL（会返回 HTML）。

### 方法 2（仅限自定义分发，不兼容本仓库默认发布检查）：GitHub Pages

⚠️ **注意**：本仓库的默认发布与验签策略（`scripts/publish-release.sh` 与 `scripts/verify-release-entitlements.sh`）强制校验 `SUFeedURL` 必须指向 `https://raw.githubusercontent.com/<owner>/<repo>/master/appcast.xml`。如果仅修改 `Info.plist` 指向 `github.io`，正式发布校验会直接拒绝通过。

仅在维护自定义 fork/分发渠道，并同步调整上述发布策略脚本的 `SUFeedURL` 校验规则时，才可采用 Pages：

1. 在 GitHub 仓库设置中启用 Pages
2. 选择 `master` 分支的根目录（或你指定的目录）
3. 确保 `appcast.xml` 在该目录下
4. 同步调整发布校验策略并设置：

```xml
<key>SUFeedURL</key>
<string>https://YOUR_USERNAME.github.io/YOUR_REPO/appcast.xml</string>
```

---

## 2. 正式发布与更新 `appcast.xml`

⚠️ **不要**直接单独运行 `generate-appcast.sh` 后手工 `git commit && git push` 发布更新源：在 GitHub Release 公开附件下载字节与长度尚未验证前，提前推送 `appcast.xml` 会把不可用或字节不匹配的下载链接暴露给自动更新客户端。

### 2.1 标准准备与发布流程

请始终遵循 [发布操作手册](../release/RELEASE_RUNBOOK.md)（B 节与 C 节）：

1. 准备带 manifest 绑定的版本产物，并保留校验通过的目标版本号：
   ```bash
   RELEASE_REMOTE_BUILD=1 RELEASE_PREPARE_ONLY=1 make release minor
   release_version="$(cat .version)"
   ```
2. 验证最终产物、权限与签名后，携带校验通过的 `--expected-version "$release_version"` 调用发布器，按顺序公开 GitHub Release、回读下载的公开 DMG 字节/长度/Ed25519 签名，再原子提交并推送 `appcast.xml`（先检查发布器退出码，非零失败时不直接假定检查点已完成）：
   ```bash
   publish_rc=0
   ./scripts/publish-release.sh --expected-version "$release_version" || publish_rc=$?
   if [ "$publish_rc" -ne 0 ]; then
     echo "发布失败（退出码 ${publish_rc}），先排查失败原因后再读取 build/artifacts/publication-checkpoint-v${release_version}.json" >&2
     exit "$publish_rc"
   fi
   ```

### 2.2 本地预览（仅本地验证，勿直接推送）

`scripts/generate-appcast.sh` 会从当前检出目录的 `.version` 读取版本号、tag 与 manifest 绑定关系。由于新建的干净 worktree 不包含未跟踪的 `build/artifacts/` 与 `web-renderer/node_modules/`，预览前应先在**已准备好的主检出目录**校验前置工具并通过 manifest 解析绝对 DMG 路径与 `FLUX_EXPECTED_DMG_SHA256`，再在匹配 tag 的一次性 detached worktree 中安装锁定依赖、核对 `.version` 并运行预览（清理 worktree 时保留子 shell 的退出状态）：

```bash
(
  set -euo pipefail
  release_version="1.25.310" # 替换为实际已验证的版本号
  for tool in git node npm python3; do
    command -v "$tool" >/dev/null 2>&1 || { echo "Missing required tool: $tool" >&2; exit 1; }
  done
  repo_root="$(pwd)"
  resolved_manifest="$(python3 scripts/verify-release-correction.py resolve-manifest-dmg --version "$release_version")"
  dmg_path="$(python3 -c 'import json, pathlib, sys; print(pathlib.Path(json.loads(sys.argv[1])["dmg_path"]).resolve())' "$resolved_manifest")"
  expected_dmg_sha256="$(python3 -c 'import json, sys; print(json.loads(sys.argv[1])["dmg_sha256"])' "$resolved_manifest")"
  [ -n "$expected_dmg_sha256" ] || { echo "Missing expected_dmg_sha256 for v${release_version}" >&2; exit 1; }

  preview_dir="$(mktemp -d "${TMPDIR:-/tmp}/flux-appcast-preview.XXXXXX")"
  worktree_added=0
  preview_rc=0
  cleanup_preview() {
    preview_rc=$?
    if [ "$worktree_added" -eq 1 ]; then
      git -C "$repo_root" worktree remove --force "$preview_dir" >/dev/null 2>&1 || true
    else
      rm -rf "$preview_dir" 2>/dev/null || true
    fi
    exit "$preview_rc"
  }
  trap cleanup_preview EXIT

  git worktree add --detach "$preview_dir" "v${release_version}"
  worktree_added=1
  cd "$preview_dir"
  checkout_version="$(tr -d '[:space:]' < .version)"
  if [ "$checkout_version" != "$release_version" ]; then
    echo "Checkout .version (${checkout_version}) does not match release_version (${release_version})" >&2
    exit 1
  fi
  npm --prefix web-renderer ci
  FLUX_EXPECTED_DMG_SHA256="$expected_dmg_sha256" \
    ./scripts/generate-appcast.sh --from-tag --require-packaged-key "$dmg_path"
)
```

预览完成后移除临时 worktree 且不要推送未验证改动；待公开资产与 manifest 校验通过后再经由 `scripts/publish-release.sh` 正式发布。

---

## 3. 安全最佳实践

### 3.1 私钥管理

⚠️ **绝对不要提交私钥到 Git**。

`.gitignore` 应包含：

```gitignore
.sparkle-keys/
```

推荐存储方式：
- 1Password / Bitwarden 等
- 加密的离线存储

### 3.2 CI/CD

如果你在 CI 里生成签名：
- 使用 GitHub Secrets 存储私钥
- 运行时写入临时文件，用完即删

---

## 4. 常见排障

### 4.1 更新源拿到的是 HTML

现象：更新检查失败，日志里出现 XML 解析错误。

原因：`SUFeedURL` 指向了 GitHub 的 `blob` 页面。

修复：改成 raw：

`https://raw.githubusercontent.com/xykong/flux-markdown/master/appcast.xml`

### 4.2 签名校验失败或公开资产不一致

原因：
- `sparkle:edSignature`、文件长度或已公开 GitHub Release DMG 字节与 `appcast.xml` 不一致

处理：
- **停止直接用本地 DMG 重跑 `generate-appcast.sh` 覆盖 `appcast.xml`**（本地共享副本可能与已公开附件不一致）。
- 按 [发布操作手册](../release/RELEASE_RUNBOOK.md)（D 节与 G 节）下载实际公开附件并对照目标版本的 `release-manifest-v<VERSION>.json` 核查具体差异，仅在核实公开资产与 manifest 一致后按手册恢复更新源。
