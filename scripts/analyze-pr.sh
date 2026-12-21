#!/bin/bash
set -euo pipefail

PR_NUMBER="${1:-}"
if ! [[ "$PR_NUMBER" =~ ^[0-9]+$ ]] || [ "$PR_NUMBER" -le 0 ]; then
    echo "Usage: $0 <PR_NUMBER>" >&2
    echo "Example: $0 2" >&2
    exit 1
fi

if ! command -v gh &> /dev/null; then
    echo "❌ Error: 'gh' (GitHub CLI) is not installed." >&2
    exit 1
fi

if ! command -v jq &> /dev/null; then
    echo "❌ Error: 'jq' is not installed. Install with: brew install jq" >&2
    exit 1
fi

DIFF_FILE=$(mktemp)
trap 'rm -f "$DIFF_FILE"' EXIT

echo "📊 Analyzing PR #$PR_NUMBER..."
echo ""

# Fetch PR metadata (including headRefOid) and full diff ONCE so both display and line count share one snapshot.
PR_INFO=$(gh pr view "$PR_NUMBER" --json title,body,author,files,additions,deletions,headRefOid)
if ! gh pr diff "$PR_NUMBER" > "$DIFF_FILE"; then
    echo "❌ Error: Failed to fetch diff for PR #$PR_NUMBER" >&2
    exit 1
fi

PR_TITLE=$(printf '%s' "$PR_INFO" | jq -r '.title')
PR_AUTHOR=$(printf '%s' "$PR_INFO" | jq -r '.author.login')
PR_AUTHOR_NAME=$(printf '%s' "$PR_INFO" | jq -r '.author.name // .author.login')
PR_BODY=$(printf '%s' "$PR_INFO" | jq -r '.body // "No description provided"')
PR_ADDITIONS=$(printf '%s' "$PR_INFO" | jq -r '.additions')
PR_DELETIONS=$(printf '%s' "$PR_INFO" | jq -r '.deletions')
PR_HEAD_SHA=$(printf '%s' "$PR_INFO" | jq -r '.headRefOid // "unknown"')

echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "📋 PR #$PR_NUMBER: $PR_TITLE"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "👤 Author: @$PR_AUTHOR ($PR_AUTHOR_NAME)"
echo "🔑 Head SHA: $PR_HEAD_SHA"
echo "📊 Changes: +$PR_ADDITIONS / -$PR_DELETIONS lines"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo ""
echo "📝 Description:"
printf '%s\n' "$PR_BODY"
echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo ""

echo "📁 Modified Files:"
FILES=$(printf '%s' "$PR_INFO" | jq -r '.files[].path')
printf '%s\n' "$FILES"
echo ""

SCOPE="TODO"
CATEGORY="TODO"

if printf '%s\n' "$FILES" | grep -q "Sources/MarkdownPreview/"; then
    SCOPE="QuickLook"
fi
if printf '%s\n' "$FILES" | grep -q "Sources/Markdown/"; then
    SCOPE="App"
fi
if printf '%s\n' "$FILES" | grep -q "web-renderer/"; then
    SCOPE="渲染器 (Renderer)"
fi
if printf '%s\n' "$FILES" | grep -qE "Makefile|project\.yml|scripts/"; then
    SCOPE="构建系统 (Build)"
fi

if printf '%s\n' "$PR_TITLE" | grep -qiE "fix|bug|修复"; then
    CATEGORY="Fixed"
elif printf '%s\n' "$PR_TITLE" | grep -qiE "add|feat|新增"; then
    CATEGORY="Added"
elif printf '%s\n' "$PR_TITLE" | grep -qiE "update|improve|优化|改进"; then
    CATEGORY="Changed"
elif printf '%s\n' "$PR_TITLE" | grep -qiE "remove|delete|删除"; then
    CATEGORY="Removed"
fi

DIFF_LINES=$(wc -l < "$DIFF_FILE" | tr -d ' ')
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "🔍 Code Changes ($DIFF_LINES total diff lines):"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
head -n 200 "$DIFF_FILE"
echo ""

if [ "$DIFF_LINES" -gt 200 ]; then
    echo "... (diff truncated, showing first 200 of $DIFF_LINES lines)"
    echo ""
fi

echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "📝 Suggested CHANGELOG Entry:"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo ""
echo "### $CATEGORY"
echo "- **$SCOPE**: $PR_TITLE。（感谢 [@$PR_AUTHOR](https://github.com/$PR_AUTHOR) 的贡献 [#$PR_NUMBER](https://github.com/xykong/flux-markdown/pull/$PR_NUMBER)）"
echo "  - [TODO: 分析代码变更，填写技术实现细节 1]"
echo "  - [TODO: 技术实现细节 2]"
echo "  - [TODO: 技术实现细节 3]"
echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
