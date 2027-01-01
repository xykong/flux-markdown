# 发布操作手册

先读 [发布流程与验收要求](RELEASE_PROCESS.md)。本文命令默认从仓库根目录执行。
每一步检查返回码和证据后再进入下一步；示例不是一段可以忽略失败连续执行的脚本。
命令块使用 Bash 的 `set -euo pipefail`，避免前一步失败被最后一个成功命令掩盖；
连续远端写入另包在子 shell 内，任一校验失败即停止。后续块需沿用前面已核实的变量。
本手册不手工修改版本号，也不替代已授权任务的实际判断。

## A. 发布前准备

```bash
set -euo pipefail
git status --short
git branch --show-current
git fetch origin
git log --oneline origin/master..HEAD
cat .version
gh auth status
```

核对变更范围和无关改动；自有工作测试后直接合并 master、提交并推送，不创建 PR。
若存在外部 PR，另行核实实现者和授权范围。版本升级默认 minor。
指定完整版本号通常用于检查、纠错或恢复已有版本，不能直接写入 `.version` 发版。

对每个相关报告核实作者、正文和已确认的实现：

```bash
set -euo pipefail
issue_number=68  # 替换为当前条目对应的真实 issue
gh issue view "$issue_number" --json number,title,author,body,comments
```

在 `[Unreleased]` 的对应功能/修复条目中写入个人主页与 issue 链接，不建独立致谢章节。
有实现贡献者时同条目保留其署名/PR 链接；部分修复和诊断工具写明限制。
记录每个条目的证据，核对重复版本标题和多个报告的归属。

按改动运行必要测试；发布脚本/说明生成链相关检查为：

```bash
set -euo pipefail
npm --prefix web-renderer ci
python3 scripts/tests/appcast-generation.test.py
python3 scripts/tests/release-publication.test.py
bash scripts/check-links.sh
git diff --check
```

产品改动还需相应 renderer/native/WebKit 测试及最终标签构建。现有 CI 会执行它们，
以实际 job/step 结果为准。仅写文档不为获得测试结果而运行发布命令。

## B. 准备最终版本产物

在已授权发布、变更已合入 master、已跟踪文件干净后执行：

```bash
set -euo pipefail
RELEASE_PREPARE_ONLY=1 make release minor
```

这是实际准备操作：脚本会提交版本、创建并推送标签、在隔离目录构建正式包（或传 `RELEASE_REMOTE_BUILD=1` 走远程构建）、生成 DMG 和源码包。
它在 manifest 生成后停下。patch/major 仅在用户明确指定时替换命令中的 minor。
无论本地构建还是远程构建，均须保持正式包 macOS 12.0 和 `arm64/x86_64` 双架构。

准备成功后确定本次目标版本，并从该版本已验证的 manifest 解析唯一的版本绑定 DMG 路径与摘要（不要复用可被新版本覆盖的共享 `build/artifacts/FluxMarkdown.dmg`）；后续命令沿用这些变量：

```bash
set -euo pipefail
release_version=$(tr -d '[:space:]' < .version)
release_tag="v$release_version"
evidence_dir="build/release-verification-$release_version"
mkdir -p "$evidence_dir"
git rev-parse "$release_tag^{commit}"
git show "$release_tag:.version"
python3 scripts/release-manifest.py verify
manifest_dmg_json=$(python3 scripts/verify-release-correction.py resolve-manifest-dmg --version "$release_version")
release_dmg=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["dmg_path"])' "$manifest_dmg_json")
./scripts/verify-release-entitlements.sh --expected-version "$release_version" "$release_dmg"
node scripts/render-release-notes.cjs CHANGELOG.md "$release_version" > "$evidence_dir/update-notes-preview.html"
```

检查远程工作流 SHA 与标签一致、构建来源/包版本、主程序/扩展/搜索服务的双架构和
macOS 12.0 最低目标、嵌套签名和权限。远程下载脚本已有这些检查，但仍需记录执行结果。
查看原始 `release_notes_tmp.md` 和 HTML 预览：用户条目、发起人/实现者、链接和限制
说明正确，署名在对应条目内。不要改写已绑定 manifest 的 notes。

记录本次实际执行的安装或升级测试；未执行的项目写明限制。若准备后的内容必须改动，
先明确它属于新产物还是仅发布后元数据纠错；不能覆盖 manifest 掩盖不一致。

## C. 发布当前版本与历史 Homebrew 恢复

**发布 B 节已核实的版本**（沿用 B 节已核实的 `release_version` 或显式赋值，切勿在此重新读取可能已被其他会话推进的 `.version`；使用 `--expected-version` 在 checkout 锁内校验 `.version`，防止误将未核实的新版本推广到外部渠道；同时用条件语句捕获发布脚本返回码，确保非零退出例如预期的 Homebrew 非交互退出 2 不会跳过状态与按版本检查点读取）：

```bash
set -euo pipefail
: "${release_version:?Set release_version from Section B verification before publishing}"
publish_rc=0
# 已获授权自动化执行传 `--yes` 直接完成受保护 Homebrew 提交与推送；若需先人工审查再续跑，传 `--non-interactive`（或在 PTY 下由 120s 超时自动转交接退出 2）
./scripts/publish-release.sh --expected-version "$release_version" --yes || publish_rc=$?
echo "publish_rc=$publish_rc"
if [ -f "build/artifacts/publication-status-v${release_version}.txt" ]; then
  echo "versioned_status (v${release_version}):"
  cat "build/artifacts/publication-status-v${release_version}.txt"
elif [ "$publish_rc" -ne 0 ]; then
  echo "No versioned status file written for v${release_version} (preflight or lock contention failed before target publication; inspect stderr above and any build/artifacts/publication-preflight-failed-*.txt)." >&2
fi
if [ -f "build/artifacts/publication-checkpoint-v${release_version}.json" ]; then
  if [ "$publish_rc" -ne 0 ]; then
    echo "prior_or_partial_checkpoint (v${release_version}):"
  fi
  cat "build/artifacts/publication-checkpoint-v${release_version}.json"
fi
```

> 恢复历史未完成版本的 Homebrew 渠道时，**严禁**运行无版本限定的 `./scripts/publish-release.sh`（该命令始终读取当前 `.version`）：若存在匹配的交接文件 `../homebrew-tap/.flux-cask-pending-v<version>.json`（即使远端已推送、检查点最终化曾瞬时失败），请始终运行下方按版本受保护的 `./scripts/update-homebrew-cask.sh --resume-manual <version>` 以完成检查点闭环并安全清理交接文件；仅当已确认写入 `homebrew-verified-v<version>.json` 且**不存在**待处理交接文件时，才单独运行 `./scripts/publish-release.sh --finalize-homebrew <version>`。

按实际返回码与按版本检查点区分处理（脚本先验证签名/manifest，再公开 GitHub，推送 Sparkle，最后处理 Homebrew；后续失败不能说“全部没发布”，也不能说“全部成功”）：

- **`publish_rc=0`**：全部渠道已发布并完成回读，继续执行 D 节公共附件回读。
- **`publish_rc=2`（仅当匹配的交接文件 `../homebrew-tap/.flux-cask-pending-v<version>.json` 存在）**：非交互模式已准备 cask 修改但等待受保护续跑；确认 `../homebrew-tap` 仅有本版对应改动后，使用下方 `--resume-manual` 与优化安全核验脚本完成闭环。
- **`publish_rc=3`**：本地 tap 已存在匹配的已验证提交但尚未推送/回读；先核对 `git -C ../homebrew-tap log -n 2` 与远端 `origin/master`，完成推送后重新运行发布脚本回读闭环（不要在无交接文件时重复 `--resume-manual`）。
- **`publish_rc=4` 或 `publish_rc=5`**：远端分叉或预检失败（例如版本/校验不匹配，尚未生成交接文件）；先排查实际分叉或版本不一致原因，解决后再重试，不要盲目调用 `--resume-manual`。
- **`publish_rc=6`（`pending-manual-finalization`）**：远端两个 cask 已推送并校验一致，但匹配的交接文件 `../homebrew-tap/.flux-cask-pending-v<version>.json` 仍待写入验证回执与检查点最终化；**不要重新推送**，请直接运行下方按版本绑定的 `./scripts/update-homebrew-cask.sh --resume-manual <version>` 与 `verify-release-correction.py verify-homebrew` 完成闭环并安全清理交接文件。

仅在确认目标版本号 `release_version` 且对应交接文件 `../homebrew-tap/.flux-cask-pending-v${release_version}.json` 存在时执行以下受保护续跑与独立回读核验（校验使用优化安全的 `scripts/verify-release-correction.py`，不受 `PYTHONOPTIMIZE=1` 影响，且始终绑定目标版本 manifest 内的 DMG 而非共享 `build/artifacts/FluxMarkdown.dmg`）：

```bash
(
set -euo pipefail
# 显式沿用本次目标版本（恢复旧版本时直接填写对应版本号，不读取已前进的 .version）
release_version="${release_version:?set release_version from target handoff or checkpoint}"
test -f "../homebrew-tap/.flux-cask-pending-v${release_version}.json"
git -C ../homebrew-tap status --short
git -C ../homebrew-tap diff -- Casks/flux-markdown.rb Drafts/flux-markdown-official.rb
HOMEBREW_TAP_DIR=../homebrew-tap ./scripts/update-homebrew-cask.sh --resume-manual "$release_version"

# 独立回读核验：确认远端两个 cask、Ruby 语法、版本绑定 manifest 校验、正式检查点及交接记录已完整闭环
git -C ../homebrew-tap fetch origin master
git -C ../homebrew-tap diff --exit-code origin/master -- Casks/flux-markdown.rb Drafts/flux-markdown-official.rb
ruby -c ../homebrew-tap/Casks/flux-markdown.rb
ruby -c ../homebrew-tap/Drafts/flux-markdown-official.rb
python3 scripts/verify-release-correction.py verify-homebrew \
  --version "$release_version" \
  --tap-dir ../homebrew-tap
)
```

若 tap 的 master 因无关提交已前进（例如仅修改 README 且两个 cask 文件的 blob 与 mode 均未变化），先正常 fast-forward 整合本地 tap 并保留渲染后的两个 cask，再用受保护的基线刷新命令原子更新交接记录后再执行 `--resume-manual` 续跑（不强推、不覆盖他人修改）：

```bash
HOMEBREW_TAP_DIR=../homebrew-tap ./scripts/update-homebrew-cask.sh --refresh-handoff-base "$release_version"
HOMEBREW_TAP_DIR=../homebrew-tap ./scripts/update-homebrew-cask.sh --resume-manual "$release_version"
```

不要仅靠裸 `git commit` + `git push` 结束退出 2 现场，否则 `homebrew-verified-v<version>.json`、
正式检查点与 `.flux-cask-pending-v<version>.json` 不会被自动闭环。草稿不等于官方 homebrew-cask 已接收。

## D. 公共附件与更新源验证

从目标版本的已验证 manifest 解析唯一 DMG 路径，避免将公共下载错误比对到其他版本的共享 `build/artifacts/FluxMarkdown.dmg`：

```bash
set -euo pipefail
release_version="${release_version:?set release_version explicitly}"
release_tag="v$release_version"
evidence_dir="build/release-verification-$release_version"
manifest_dmg_json=$(python3 scripts/verify-release-correction.py resolve-manifest-dmg --version "$release_version")
release_dmg=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["dmg_path"])' "$manifest_dmg_json")
gh api "repos/xykong/flux-markdown/releases/tags/$release_tag" > "$evidence_dir/release-before-artwork.json"
mkdir -p "$evidence_dir/downloads"
curl --fail --location --show-error --max-time 180 \
  "https://github.com/xykong/flux-markdown/releases/download/$release_tag/FluxMarkdown.dmg" \
  -o "$evidence_dir/downloads/FluxMarkdown.dmg"
cmp "$release_dmg" "$evidence_dir/downloads/FluxMarkdown.dmg"
curl --fail --location --show-error --max-time 180 \
  "https://github.com/xykong/flux-markdown/releases/download/$release_tag/FluxMarkdown-$release_version-macports-source.tar.gz" \
  -o "$evidence_dir/downloads/macports-source.tar.gz"
cmp "build/artifacts/FluxMarkdown-$release_version-macports-source.tar.gz" "$evidence_dir/downloads/macports-source.tar.gz"
curl --fail --location --show-error --max-time 30 \
  https://raw.githubusercontent.com/xykong/flux-markdown/master/appcast.xml \
  -o "$evidence_dir/appcast-public.xml"
cmp appcast.xml "$evidence_dir/appcast-public.xml"
```

核对 API 中 `draft=false`、`prerelease=false`、正确标签与附件 digest；最新版状态按
本次发布意图检查。Sparkle 的版本/build、URL、长度和签名须指向同一个 DMG。
使用包内公钥进行签名校验，或记录等价可靠证据；不要读取或输出私钥。

查看公开 Sparkle `description` 的实际 HTML：完整 `@用户名` 在正确条目内，个人主页
和 issue 链接可点击。不要以 GitHub Release 已改好推断自动更新提示也改好了。

若出现缓存或 504，保留失败响应、时间和已成功的路径。固定提交 URL、公开 API 或
另一下载路径可帮助区分原因，但还需回读实际默认 feed/下载路径。不要不停修改标签、
重上传相同附件或留下临时缓存参数，来代替对原路径的验收。

## E. 生成、压缩和发布宣传图

将核对过的 prompt 保存到本版 `docs/release/artwork/` 文件，然后执行：

```bash
set -euo pipefail
artwork_dir="build/release-artwork-$release_version"
mkdir -p "$artwork_dir"
animal-mediakit --json generate image "$(cat "docs/release/artwork/$release_tag-prompt.txt")" \
  --model gpt-image-2.5-flare --size 1536x1024 --quality high --output-format png \
  -o "$artwork_dir/original.png" > "$artwork_dir/generate.json"
```

先查看原图，再从无损缩放结果生成 WebP，避免反复压缩已有 WebP：

```bash
set -euo pipefail
animal-mediakit image resize "$artwork_dir/original.png" \
  --width 1200 --height 800 -o "$artwork_dir/resized.png"
animal-mediakit image compress "$artwork_dir/resized.png" --quality 82 \
  -o "$artwork_dir/flux-markdown-$release_tag-celebration.webp"
file "$artwork_dir/flux-markdown-$release_tag-celebration.webp"
wc -c "$artwork_dir/flux-markdown-$release_tag-celebration.webp"
shasum -a 256 "$artwork_dir/flux-markdown-$release_tag-celebration.webp"
```

按 100–200 KB 目标调整质量，必须重新查看最终压缩图。模型不可用时记录真实替代方案。
确认后上传：

```bash
set -euo pipefail
gh release upload "$release_tag" "$artwork_dir/flux-markdown-$release_tag-celebration.webp"
```

使用下面 F 节的正文快照/比较/独立 notes 文件流程，在原正文顶部插入图片 Markdown。
首次使用 `flux-markdown-v<VERSION>-celebration.webp`；新图用新文件名，不覆盖旧图。
不要用原始 PNG、不动 manifest 绑定 notes、DMG 或 appcast。

从该公开 URL 重新下载并与本地比较，核对 MIME、1200×800、字节数和哈希。
浏览器打开 Release 页面，确认图片实际显示，检查截图。图片 `naturalWidth=0`、
破图、超时或浏览器不可用都算待验收；附件下载成功不能把这一项自动打勾。

## F. 已发布正文或致谢纠错

先明确修正范围；同一个用户变更要同步检查 CHANGELOG、Release 和 Sparkle。
历史任务列出所有版本与作者依据，逐条处理，不推断不存在的 issue/版本关系。
每一条署名移入真实的对应功能/修复条目，不创建统一名单。

下面示例只准备当前 `.version` 的纠错工作区。旧版本应明确设置 `target_version`，
不改 `.version`；每个版本独立快照。

```bash
set -euo pipefail
target_version=$(cat .version)
target_tag="v$target_version"
mkdir -p build
correction_dir=$(mktemp -d "$PWD/build/release-correction-$target_version.XXXXXX")
gh api "repos/xykong/flux-markdown/releases/tags/$target_tag" > "$correction_dir/release-before.json"
cp appcast.xml "$correction_dir/appcast-before.xml"
cp CHANGELOG.md "$correction_dir/changelog-before.md"
python3 - "$correction_dir" <<'PY'
import json, sys
from pathlib import Path
root = Path(sys.argv[1])
release = json.loads((root / 'release-before.json').read_text())
(root / 'notes-after.md').write_text(release['body'] or '')
PY
```

编辑该版本 CHANGELOG 条目和 `notes-after.md`，保留宣传图、其他正文及所有既有署名。
署名来源是 issue 作者时写清反馈；实现贡献者另保留 PR/实现链接。
对于重复版本标题，按具体功能条目定位；不要简单取最后一个同名版本段落。

编辑 appcast 时，通过 XML 解析定位**唯一**目标版本，只替换其 description，HTML
内容作为数据读取。不要调用签名生成器重新生成历史条目，也不要覆盖全部正文来补一个名字。
修改后执行优化安全的不变性检查（禁止依赖会被 `PYTHONOPTIMIZE=1` 移除的 `assert`；允许当前目标的 description 变化，其余整棵 XML 不变）：

```bash
set -euo pipefail
python3 scripts/verify-release-correction.py verify-appcast-invariance \
  --before "$correction_dir/appcast-before.xml" \
  --after appcast.xml \
  --version "$target_version"
```

不存在历史 item 时记录缺项，不能制造下载签名。一次修正多个版本时可重复传递多个 `--version` 参数使用相同不变性原则，并保留每个版本的前后记录。

发布正文前再次读取，使用优化安全脚本拒绝覆盖并发修改；全部校验通过后才生成结构化 `payload.json` 并只更新 body，PATCH 后立即执行显式回读校验：

```bash
(
set -euo pipefail
gh api "repos/xykong/flux-markdown/releases/tags/$target_tag" > "$correction_dir/release-current.json"
python3 scripts/verify-release-correction.py prepare-release-patch --dir "$correction_dir"
release_id=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["id"])' "$correction_dir/release-before.json")
gh api --method PATCH "repos/xykong/flux-markdown/releases/$release_id" --input "$correction_dir/payload.json"
gh api "repos/xykong/flux-markdown/releases/$release_id" > "$correction_dir/release-after.json"
python3 scripts/verify-release-correction.py verify-release-readback --dir "$correction_dir"
)
```

只提交本次 CHANGELOG、appcast、流程/验证记录，直接推送 master。回读实际公共 feed，
验证完整用户名、HTML 链接及对应条目，保留默认 URL 的验证证据。不得改写
`release_notes_tmp.md`、manifest、DMG、源码包或签名，也不运行 `make release`。

## G. 中断恢复

| 现场 | 处理 |
| --- | --- |
| 已有版本/标签，准备失败且尚未发布附件 | 确认 notes、标签版本及 build inputs 未变化，用下方 resume；不重新 bump |
| GitHub/Sparkle 已成功，Homebrew 返回退出 2 且存在对应交接文件 | 确认 `../homebrew-tap/.flux-cask-pending-v<version>.json` 存在后，按 C 节运行 `./scripts/update-homebrew-cask.sh --resume-manual <version>` 与 `verify-release-correction.py verify-homebrew` |
| GitHub/Sparkle 已成功，Homebrew 返回退出 3（本地已有匹配提交待推送） | 核对 `../homebrew-tap` 本地提交与远端状态，完成推送后按当前版本执行 `./scripts/publish-release.sh --expected-version <version>`（或历史版本已具备 `homebrew-verified-v<version>.json` 时执行 `./scripts/publish-release.sh --finalize-homebrew <version>`）回读闭环；不盲目调用 `--resume-manual` |
| GitHub/Sparkle 已成功，Homebrew 返回退出 4 或 5（远端分叉或预检失败） | 此时无待续跑交接文件；先解决 tap 分叉或版本/校验不匹配，再重试更新并回读 |
| GitHub/Sparkle 已成功，Homebrew 返回退出 6（`pending-manual-finalization`，远端已推送但交接/检查点待最终化） | 无需再次推送；确认 `../homebrew-tap/.flux-cask-pending-v<version>.json` 存在后，按 C 节运行按版本绑定的 `./scripts/update-homebrew-cask.sh --resume-manual <version>` 与 `verify-release-correction.py verify-homebrew`，核验回执、检查点与交接文件安全清理 |
| 缺少签名工具或密钥 | 修复实际签名条件；不跳过 Sparkle 后宣布成功 |
| notes 或附件与 manifest 不一致 | 保留现场并调查；不重写 manifest 让错误产物通过 |
| 已公开附件不一致 | 停止，报告具体差异；不覆盖附件或删除标签重来 |
| CI 依赖下载失败 | 读取日志；可针对失败 job 重跑并保留历史。未执行的测试不能算通过 |
| CDN/下载/图片显示仍失败 | 分开记录已发布、已下载、已渲染状态；恢复后补验收记录 |

```bash
set -euo pipefail
RELEASE_REMOTE_BUILD=1 RELEASE_PREPARE_ONLY=1 ./scripts/release.sh --resume
```

只在“准备失败且未发布附件”的条件下使用上述命令。对于发布重试，先检查
`publish-release.sh` 的实际调用：它仍会调用 appcast 生成器，已有版本可能触发替换
询问。不要为补一个渠道自动确认重签、重建或覆盖已成功阶段；按失败阶段单独恢复。

## H. 发布记录与 issue 收尾

从 [发布记录模板](RELEASE_RECORD_TEMPLATE.md) 创建本版记录，逐项填写实际证据；
不要预填“通过”。提交 prompt、记录与相关正文修改，保留 ignored 目录内的原始证据。

修复与发布验收确认后，用 issue 原语言准备回复文件，再执行：

```bash
set -euo pipefail
gh issue edit "$issue_number" --add-label done
gh issue comment "$issue_number" --body-file "$evidence_dir/issue-reply.md"
gh issue view "$issue_number" --json state,labels,comments
```

回复包含版本和具体修复、Homebrew 更新命令、DMG/Release 链接及真实限制。
已解决 issue 不主动关闭；调查工具/未确认修复不标 done。重复执行前检查是否已回复，
避免重复留言。

交付时列明已完成与未完成项。脚本成功、附件公开、图片上传和最终验收是不同状态。
任何必要步骤仍未验证，都不能报告“所有恢复、纠错、验证已完成”。
