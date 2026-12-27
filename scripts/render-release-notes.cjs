#!/usr/bin/env node
// Shared CommonMark AST release-notes extractor and Sparkle HTML renderer.
// Both GitHub Release Notes (scripts/release.sh) and Sparkle Appcast HTML
// (scripts/generate-appcast.sh) use this single parser so section boundaries,
// internal-category filtering across all CommonMark list markers, and
// reference-style link definitions stay strictly identical (B8-07, B8-08, B8-22).
const fs = require('node:fs');
const path = require('node:path');
const MarkdownIt = require(path.resolve(__dirname, '../web-renderer/node_modules/markdown-it'));

const INTERNAL_CATEGORIES = new Set([
    '架构', 'architecture', '内部', 'internal', '构建', 'build',
    '测试', 'test', 'tests', 'ci', 'refactor', 'chore', 'infra',
]);
const PLACEHOLDERS = new Set(['_无待发布的变更_', '_No unreleased changes_', '无待发布的变更']);
// B33-18 & B34-32: Reject standalone collective credit / thank-you headings (English & Chinese),
// including decorated trailing emoji/punctuation and collective phrases such as
// `### 致谢 🙏` or `### Thanks to our contributors`.
// Attribution MUST live inline in the corresponding feature/fix item (AGENTS.md / RELEASE_PROCESS.md).
const FORBIDDEN_CREDIT_HEADING_RE = /^(?:(?:special\s+)?acknowledg(?:e)?ments?|community\s+acknowledg(?:e)?ments?|(?:special\s+|many\s+)?thanks?(?:\s+to\s+(?:our\s+|all\s+)?(?:contributors?|reporters?|community|everyone|the\s+community))?|thank\s+you(?:\s+to\s+(?:our\s+|all\s+)?(?:contributors?|reporters?|community|everyone))?|contributors?|community\s+contributors?|release\s+contributors?|credits?|community\s+credits?|特别?(?:致谢|感谢|鸣谢)|致谢(?:名单|列表)?|感谢(?:名单|所有贡献者|各位贡献者|社区贡献者|贡献者)?|鸣谢(?:名单)?|贡献者(?:名单|列表)?)$/i;

function isForbiddenCreditHeadingText(rawHeadingText) {
    const cleaned = String(rawHeadingText || '')
        .replace(/^#+\s*/, '')
        .replace(/[*_`~]/g, '')
        .replace(/^[^A-Za-z0-9\u4e00-\u9fff]+/g, '')
        .replace(/[^A-Za-z0-9\u4e00-\u9fff]+$/g, '')
        .replace(/\s+/g, ' ')
        .trim();
    return Boolean(cleaned && FORBIDDEN_CREDIT_HEADING_RE.test(cleaned));
}

function isStandaloneCreditOnlyClauseText(clauseText) {
    const raw = String(clauseText || '').trim();
    if (!raw) return true;
    // Strip optional leading standalone credit label (e.g. `Thanks:`, `致谢：`) and connector (`and`, `also`, `以及`).
    const normalized = raw
        .replace(/^(?:and\s+also|and|also|as\s+well\s+as|plus|以及|同时|另外|并|和)\s+/i, '')
        .replace(/^(?:(?:special|many|big|huge)\s+)?(?:thanks?|thank\s+you|acknowledg(?:e)?ments?|credits?|shout[- ]?out|(?:特别|衷心|非常)?(?:感谢|致谢|鸣谢))\s*[:：]\s*/i, '')
        .trim();
    if (!normalized) return true;
    // Rule 1 (F-14): Any clause whose leading predicate is solely an attribution/gratitude phrase
    // (even with contextual qualifiers such as platform, OS version, or reproduction steps like
    // `Thanks to @sample for testing on macOS in #42.` or `感谢 @sample 在 #42 中提供复现步骤。`)
    // carries no product change description of its own.
    if (/^(?:(?:special|many|big|huge)\s+)?(?:thanks?|thank\s+you|acknowledg(?:e)?ments?|credits?|shout[- ]?out)\b/i.test(normalized)) {
        return true;
    }
    if (/^(?:reported|contributed|authored|suggested|submitted|filed|raised|identified|discovered|found|verified|tested|spotted|flagged|diagnosed|investigated|requested)\s+by\b/i.test(normalized)) {
        return true;
    }
    if (/^(?:(?:特别|衷心|非常)?(?:感谢|致谢|鸣谢)|由\s*@?[A-Za-z0-9_-]+\s*(?:反馈|提交|报告|发现|测试|复现|建议|贡献|排查|验证))/.test(normalized)) {
        return true;
    }
    // Rule 2: Lexical fallback for credit-only fragments without a leading verb.
    let s = normalized
        .replace(/https?:\/\/\S+/gi, ' ')
        .replace(/@[A-Za-z0-9](?:[A-Za-z0-9-]{0,38})\b/g, ' ')
        .replace(/#[1-9]\d*\b/g, ' ')
        .replace(/[()[\]{}<>《》【】（）「」『』,，.。;；:：!！?？/\\|·•\-–—_'"`~*+]/g, ' ');
    s = s
        .replace(/\b(?:special|many|big|huge)?\s*(?:thanks?|thank\s+you|acknowledg(?:e)?ments?|credits?|shout[- ]?out)\b/gi, ' ')
        .replace(/\b(?:reported|contributed|authored|suggested|submitted|filed|raised|identified|discovered|found|verified|tested|spotted|flagged|helped)\b/gi, ' ')
        .replace(/\b(?:reporting|contributing|contribution|feedback|testing|verifying|identifying|suggesting|raising|filing|helping)\b/gi, ' ')
        .replace(/\b(?:contributors?|reporters?|community|everyone|all|our|the|to|for|by|via|from|with|in|on|of|and|or|this|issue|issues|pr|prs|pull\s+requests?|bug|bugs|report|reports)\b/gi, ' ')
        .replace(/(?:特别|衷心|非常)?(?:感谢|致谢|鸣谢)|各位|所有|社区|贡献者|反馈者|提交者|报告者|问题反馈|反馈|提交|报告|提供|发现|协助|测试|复现|验证|排查|建议|贡献|步骤|用例|日志|信息|的|和|与|及|在|中|了|等/g, ' ')
        .replace(/\s+/g, ' ')
        .trim();
    return s.length === 0;
}

function isStandaloneCreditOnlyItemText(plainText) {
    const raw = String(plainText || '').trim();
    if (!raw) return true;
    // Mask URLs, version numbers, and internal dots in tokens (e.g. `macOS 15.1`, `README.md`)
    // before splitting into top-level sentences/clauses so a real product change in another
    // sentence (`Thanks to @sample for #42. Fixed crash on startup.`) is never misclassified!
    const masked = raw
        .replace(/https?:\/\/\S+/gi, ' ')
        .replace(/([A-Za-z0-9_])\.([A-Za-z0-9_])/g, '$1_$2');
    const clauses = masked
        .split(/(?:[.!?。！？;；\n]+|\s+[—–-]{1,2}\s+)/)
        .map(seg => seg.trim())
        .filter(Boolean);
    if (clauses.length === 0) return true;
    return clauses.every(isStandaloneCreditOnlyClauseText);
}

const mdAst = new MarkdownIt({ html: true, typographer: false });
const mdSafe = new MarkdownIt({ html: false, typographer: false });

function parseTopLevelH2Headings(changelog) {
    const fullEnv = {};
    const tokens = mdAst.parse(changelog, fullEnv);
    const headings = [];
    for (let i = 0; i < tokens.length; i++) {
        const t = tokens[i];
        if (t.type === 'heading_open' && t.tag === 'h2' && t.level === 0 && t.map) {
            const inlineTok = tokens[i + 1];
            const text = inlineTok && inlineTok.type === 'inline' ? inlineTok.content.trim() : '';
            headings.push({ text, startLine: t.map[0], endLine: t.map[1] });
        }
    }
    return { headings, references: fullEnv.references || {} };
}

function extractLeadingCategoryFromInline(inlineToken) {
    if (!inlineToken || !Array.isArray(inlineToken.children) || inlineToken.children.length === 0) {
        return null;
    }
    const children = inlineToken.children;
    // Pattern 1: Leading bold category `**Category**: ...` or `**Category**：...`
    if (children[0].type === 'strong_open') {
        let label = '';
        let closeIdx = -1;
        for (let k = 1; k < children.length; k++) {
            const c = children[k];
            if (c.type === 'strong_close') {
                closeIdx = k;
                break;
            }
            if (c.type === 'text' || c.type === 'code_inline') {
                label += c.content;
            } else if (c.type === 'softbreak' || c.type === 'hardbreak') {
                return null;
            }
        }
        if (closeIdx > 0) {
            const next = children[closeIdx + 1];
            if (next && next.type === 'text' && /^[ \t]*[:：]/.test(next.content)) {
                return label.trim();
            }
        }
    }
    // Pattern 2: Leading plain category `Category: ...` or `Category：...` on the first line
    let firstLineText = '';
    for (let k = 0; k < children.length; k++) {
        const c = children[k];
        if (c.type === 'softbreak' || c.type === 'hardbreak') break;
        if (c.type === 'text' || c.type === 'code_inline') {
            firstLineText += c.content;
        }
    }
    const m = firstLineText.match(/^([^:\r\n：]{1,40})[ \t]*[:：]/);
    return m ? m[1].trim() : null;
}

function hasVisibleInlineContent(inlineToken) {
    if (!inlineToken || !Array.isArray(inlineToken.children) || inlineToken.children.length === 0) {
        return false;
    }
    for (const c of inlineToken.children) {
        if (c.type === 'text' || c.type === 'code_inline') {
            if ((c.content || '').trim().length > 0) return true;
        } else if (c.type === 'image') {
            const src = c.attrGet ? (c.attrGet('src') || '').trim() : '';
            const alt = (c.content || '').trim();
            if (src.length > 0 || alt.length > 0) return true;
        } else if (c.type === 'html_inline') {
            if ((c.content || '').trim().length > 0) return true;
        }
    }
    return false;
}

function isExplicitlyFilteredCategoryInline(inlineToken) {
    if (!hasVisibleInlineContent(inlineToken)) return false;
    const rawTrimmed = (inlineToken.content || '').trim();
    if (PLACEHOLDERS.has(rawTrimmed)) return true;
    const category = extractLeadingCategoryFromInline(inlineToken);
    if (!category) return false;
    const parts = category.split(/[/&+,、|·]+/).map((t) => t.trim().toLowerCase()).filter(Boolean);
    return parts.some((tok) => INTERNAL_CATEGORIES.has(tok));
}

function dedentMarkdownBlock(blockText) {
    const lines = blockText.split('\n');
    let minIndent = Infinity;
    for (const ln of lines) {
        if (!ln.trim()) continue;
        const m = ln.match(/^([ \t]*)/);
        const w = m ? m[1].length : 0;
        if (w < minIndent) minIndent = w;
    }
    if (!Number.isFinite(minIndent) || minIndent === 0) return blockText.trimEnd();
    return lines.map((ln) => (ln.trim() ? ln.slice(minIndent) : '')).join('\n').trimEnd();
}

function stripHtmlComments(text) {
    return String(text || '').replace(/<!--[\s\S]*?-->/g, '');
}

function isHtmlCommentOnlyText(text) {
    const raw = String(text || '').trim();
    if (!raw || !/<!--[\s\S]*?-->/.test(raw)) return false;
    return stripHtmlComments(raw).trim().length === 0;
}

function isHtmlCommentOnlyInline(inlineToken) {
    if (!inlineToken || !Array.isArray(inlineToken.children) || inlineToken.children.length === 0) return false;
    let sawComment = false;
    for (const c of inlineToken.children) {
        if (c.type === 'text' && !(c.content || '').trim()) continue;
        if (c.type === 'softbreak' || c.type === 'hardbreak') continue;
        if (c.type === 'html_inline' && isHtmlCommentOnlyText(c.content)) {
            sawComment = true;
            continue;
        }
        return false;
    }
    return sawComment;
}

function isUserFacingInline(inlineToken) {
    // Reject empty/whitespace-only or HTML-comment-only list items as standalone headings (B9-13, B30-23).
    if (!hasVisibleInlineContent(inlineToken) || isHtmlCommentOnlyInline(inlineToken)) return false;
    const rawTrimmed = (inlineToken.content || '').trim();
    if (PLACEHOLDERS.has(rawTrimmed)) return false;
    const category = extractLeadingCategoryFromInline(inlineToken);
    if (!category) return true;
    const parts = category.split(/[/&+,、|·]+/).map((t) => t.trim().toLowerCase()).filter(Boolean);
    return !parts.some((tok) => INTERNAL_CATEGORIES.has(tok));
}

function appendReferencedDefinitions(bodyMarkdown, fullReferences) {
    if (!fullReferences || Object.keys(fullReferences).length === 0) {
        return bodyMarkdown;
    }
    const localEnv = {};
    mdSafe.parse(bodyMarkdown, localEnv);
    const locallyDefined = new Set(Object.keys(localEnv.references || {}));

    const used = new Set();
    const refCopy = Object.assign(Object.create(null), fullReferences);
    const proxyRefs = new Proxy(refCopy, {
        get(target, prop, receiver) {
            if (typeof prop === 'string' && Object.prototype.hasOwnProperty.call(target, prop)) {
                used.add(prop);
            }
            return Reflect.get(target, prop, receiver);
        },
    });
    mdSafe.parse(bodyMarkdown, { references: proxyRefs });

    const missingDefs = [...used]
        .filter((label) => !locallyDefined.has(label) && Object.prototype.hasOwnProperty.call(fullReferences, label))
        .sort()
        .map((label) => {
            const def = fullReferences[label];
            const safeHref = '<' + String(def.href || '').replace(/[\r\n<>]/g, (c) => encodeURIComponent(c)) + '>';
            const titleSuffix = def.title
                ? ` "${String(def.title).replace(/\\/g, '\\\\').replace(/"/g, '\\"')}"`
                : '';
            // B29-12: markdown-it stores normalized reference labels WITHOUT unescaping backslash
            // escapes (e.g. `[user\]id]` -> key `USER\]ID`). Preserve the exact key spelling first
            // instead of double-escaping `\` / `]`, and verify round-trip re-parsing to the exact key!
            const rawCandidate = `[${label}]: ${safeHref}${titleSuffix}`;
            const rawEnv = {};
            mdSafe.parse(rawCandidate, rawEnv);
            if (rawEnv.references && Object.prototype.hasOwnProperty.call(rawEnv.references, label)) {
                return rawCandidate;
            }
            const escapedLabel = label.replace(/([\\\]])/g, '\\$1');
            const escapedCandidate = `[${escapedLabel}]: ${safeHref}${titleSuffix}`;
            const escEnv = {};
            mdSafe.parse(escapedCandidate, escEnv);
            if (escEnv.references && Object.prototype.hasOwnProperty.call(escEnv.references, label)) {
                return escapedCandidate;
            }
            throw new Error(`Unable to serialize reference definition label ${JSON.stringify(label)} losslessly`);
        });

    if (missingDefs.length === 0) return bodyMarkdown;
    return `${bodyMarkdown}\n\n${missingDefs.join('\n')}`;
}

function extractUserFacingFromSection(sectionRaw, fullReferences) {
    const secLines = sectionRaw.split('\n');
    const secEnv = { references: Object.assign(Object.create(null), fullReferences) };
    const secTokens = mdAst.parse(sectionRaw, secEnv);
    const mergedReferences = Object.assign(Object.create(null), fullReferences, secEnv.references || {});

    const keptBlocks = [];
    // B29-27: Keep a stack of pending headings by level (`h1`..`h6`) so nested subheadings
    // (`### Fixed` -> `#### UI` -> `- A`) preserve their ancestor categories while empty sibling
    // or descendant headings are discarded when a new heading at the same or higher level arrives!
    let pendingHeadings = [];
    let userItemCount = 0;

    function flushSubheadings() {
        if (pendingHeadings.length > 0) {
            for (const entry of pendingHeadings) {
                keptBlocks.push(entry.text);
            }
            pendingHeadings = [];
        }
    }

    for (let i = 0; i < secTokens.length; i++) {
        const t = secTokens[i];
        if (t.level !== 0) continue;
        if (t.type === 'html_block') {
            const rawBlock = t.content.trim();
            if (isHtmlCommentOnlyText(rawBlock)) continue;
            // B31-10: Remove ONLY actual HTML comment tokens (`<!-- ... -->`), preserving visible
            // text surrounded by comments (e.g. `<!-- a --> RESTART FIRST <!-- b -->`)!
            const cleanedBlock = /<!--[\s\S]*?-->/.test(rawBlock)
                ? stripHtmlComments(rawBlock).trim()
                : rawBlock;
            if (!cleanedBlock || PLACEHOLDERS.has(cleanedBlock)) continue;
            flushSubheadings();
            keptBlocks.push(cleanedBlock);
            continue;
        }
        if (t.type === 'bullet_list_open' || t.type === 'ordered_list_open') {
            // B30-23, B31-10 & B31-23: Extract visible user-facing list items (including code-only
            // and other non-inline block items), recursively promote visible children under empty or
            // comment-only parents, and strip nested internal-category child items from visible parents!
            function inspectListItem(itemOpenIdx) {
                const cur = secTokens[itemOpenIdx];
                let firstInline = null;
                let hasDirectVisibleBlock = false;
                let itemCloseIdx = itemOpenIdx + 1;
                const nestedListStarts = [];
                let itemDepth = 0;
                for (let k = itemOpenIdx + 1; k < secTokens.length; k++) {
                    const probe = secTokens[k];
                    if (probe.type === 'list_item_open') itemDepth++;
                    else if (probe.type === 'list_item_close') {
                        if (itemDepth === 0) {
                            itemCloseIdx = k;
                            break;
                        }
                        itemDepth--;
                    }
                    if (itemDepth === 0) {
                        if (probe.type === 'bullet_list_open' || probe.type === 'ordered_list_open') {
                            if (probe.level === cur.level + 1) {
                                nestedListStarts.push(k);
                            }
                        } else if (nestedListStarts.length === 0) {
                            if (!firstInline && probe.type === 'inline') {
                                firstInline = probe;
                            } else if (
                                probe.type === 'fence'
                                || probe.type === 'code_block'
                                || probe.type === 'blockquote_open'
                                || probe.type === 'table_open'
                                || probe.type === 'hr'
                            ) {
                                hasDirectVisibleBlock = true;
                            } else if (probe.type === 'html_block' && !isHtmlCommentOnlyText(probe.content)) {
                                hasDirectVisibleBlock = true;
                            }
                        }
                    }
                }
                return { firstInline, hasDirectVisibleBlock, itemCloseIdx, nestedListStarts };
            }

            function collectExcludedNestedRanges(itemOpenIdx, itemCloseIdx) {
                const ranges = [];
                let k = itemOpenIdx + 1;
                while (k < itemCloseIdx) {
                    const tk = secTokens[k];
                    if (tk.type === 'list_item_open' && tk.map) {
                        const info = inspectListItem(k);
                        if (isExplicitlyFilteredCategoryInline(info.firstInline)) {
                            ranges.push([tk.map[0], tk.map[1]]);
                            k = info.itemCloseIdx + 1;
                            continue;
                        }
                    }
                    k++;
                }
                return ranges;
            }

            function sliceItemWithoutExcludedRanges(startLine, endLine, excludedChildRanges) {
                if (excludedChildRanges.length === 0) {
                    return secLines.slice(startLine, endLine).join('\n').trimEnd();
                }
                const kept = [];
                for (let ln = startLine; ln < endLine; ln++) {
                    if (excludedChildRanges.some(([s, e]) => ln >= s && ln < e)) continue;
                    kept.push(secLines[ln]);
                }
                return kept.join('\n').trimEnd();
            }

            function extractVisibleItemsFromList(listOpenIdx, parentIndentStrip) {
                let d = 0;
                let idx = listOpenIdx;
                const collected = [];
                while (idx < secTokens.length) {
                    const cur = secTokens[idx];
                    if (cur.type === 'bullet_list_open' || cur.type === 'ordered_list_open') d++;
                    if (cur.type === 'bullet_list_close' || cur.type === 'ordered_list_close') {
                        d--;
                        if (d === 0) break;
                    }
                    if (cur.type === 'list_item_open' && d === 1 && cur.map) {
                        const { firstInline, hasDirectVisibleBlock, itemCloseIdx, nestedListStarts } = inspectListItem(idx);
                        const explicitlyFiltered = isExplicitlyFilteredCategoryInline(firstInline);
                        const visibleOwnItem = !explicitlyFiltered && (
                            isUserFacingInline(firstInline) || hasDirectVisibleBlock
                        );
                        if (visibleOwnItem) {
                            userItemCount++;
                            const excludedNested = collectExcludedNestedRanges(idx, itemCloseIdx);
                            const rawItem = sliceItemWithoutExcludedRanges(cur.map[0], cur.map[1], excludedNested);
                            if (rawItem.trim()) {
                                collected.push(parentIndentStrip ? dedentMarkdownBlock(rawItem) : rawItem);
                            }
                        } else if (!explicitlyFiltered && nestedListStarts.length > 0) {
                            // Empty or comment-only parent item: promote its visible user-facing child items!
                            for (const nlIdx of nestedListStarts) {
                                const childRes = extractVisibleItemsFromList(nlIdx, true);
                                collected.push(...childRes.items);
                            }
                        }
                        idx = itemCloseIdx;
                    }
                    idx++;
                }
                return { items: collected, closeIdx: idx };
            }
            const res = extractVisibleItemsFromList(i, false);
            if (res.items.length > 0) {
                flushSubheadings();
                keptBlocks.push(res.items.join('\n'));
            }
            i = res.closeIdx;
            continue;
        }
        if (t.type === 'heading_open' && t.map) {
            const hInline = secTokens[i + 1];
            const hTextRaw = (hInline && hInline.type === 'inline') ? hInline.content : secLines.slice(t.map[0], t.map[1]).join(' ');
            if (isForbiddenCreditHeadingText(hTextRaw)) {
                throw new Error(
                    `Forbidden standalone attribution heading '${hTextRaw.trim()}' in CHANGELOG section; ` +
                    'put reporter/contributor credits directly inside the corresponding feature or fix item instead of a separate Acknowledgments/致谢 section.'
                );
            }
            const hLevel = parseInt(String(t.tag || '').replace(/^h/i, ''), 10) || 6;
            while (pendingHeadings.length > 0 && pendingHeadings[pendingHeadings.length - 1].level >= hLevel) {
                pendingHeadings.pop();
            }
            pendingHeadings.push({
                level: hLevel,
                text: secLines.slice(t.map[0], t.map[1]).join('\n').trimEnd(),
            });
        } else if (t.type === 'blockquote_open' && t.map) {
            // B14-07: Preserve top-level blockquotes (e.g. upgrade notices / compatibility callouts).
            let depth = 0;
            let j = i;
            let endLine = t.map[1];
            while (j < secTokens.length) {
                const cur = secTokens[j];
                if (cur.type === 'blockquote_open') depth++;
                if (cur.map && cur.map[1] > endLine) endLine = cur.map[1];
                if (cur.type === 'blockquote_close') {
                    depth--;
                    if (depth === 0) break;
                }
                j++;
            }
            const quoteBlock = secLines.slice(t.map[0], endLine).join('\n').trimEnd();
            if (quoteBlock) {
                flushSubheadings();
                keptBlocks.push(quoteBlock);
            }
            i = j;
        } else if (t.type === 'table_open' && t.map) {
            // B14-07: Preserve top-level Markdown tables.
            let depth = 0;
            let j = i;
            let endLine = t.map[1];
            while (j < secTokens.length) {
                const cur = secTokens[j];
                if (cur.type === 'table_open') depth++;
                if (cur.map && cur.map[1] > endLine) endLine = cur.map[1];
                if (cur.type === 'table_close') {
                    depth--;
                    if (depth === 0) break;
                }
                j++;
            }
            const tableBlock = secLines.slice(t.map[0], endLine).join('\n').trimEnd();
            if (tableBlock) {
                flushSubheadings();
                keptBlocks.push(tableBlock);
            }
            i = j;
        } else if (t.type === 'hr' && t.map) {
            const hrBlock = secLines.slice(t.map[0], t.map[1]).join('\n').trimEnd();
            if (hrBlock) {
                flushSubheadings();
                keptBlocks.push(hrBlock);
            }
        } else if ((t.type === 'fence' || t.type === 'code_block') && t.map) {
            const codeBlock = secLines.slice(t.map[0], t.map[1]).join('\n').trimEnd();
            if (codeBlock) {
                flushSubheadings();
                keptBlocks.push(codeBlock);
            }
        } else if (t.type === 'paragraph_open' && t.map) {
            const para = secLines.slice(t.map[0], t.map[1]).join('\n').trim();
            if (para && !PLACEHOLDERS.has(para)) {
                flushSubheadings();
                keptBlocks.push(para);
            }
        } else if (!t.type.endsWith('_close')) {
            throw new Error(`Unsupported top-level Markdown block '${t.type}' in CHANGELOG section.`);
        }
    }

    // B12-36 & B14-07: Join extracted blocks with a single blank line without collapsing interior
    // blank lines OR stripping leading indentation from a leading indented code block!
    const rawJoined = keptBlocks
        .map((blk) => blk.replace(/^\n+/, '').replace(/\n+$/, ''))
        .filter((blk) => blk.trim().length > 0)
        .join('\n\n')
        .replace(/^\n+/, '')
        .replace(/\n+$/, '');
    const originalKeptTokens = rawJoined
        ? mdSafe.parse(rawJoined, { references: Object.assign(Object.create(null), mergedReferences) })
        : [];
    // B30-23, B31-10 & B31-23: Build an independent retained-source token view directly from the
    // original section (excluding ONLY explicitly internal-category / placeholder items, pure HTML
    // comment blocks, and actual `<!-- ... -->` comment tokens inside comment-surrounded HTML blocks)
    // so parity verification independently checks ALL retained text, code/fenced blocks, links, and
    // attribution handles!
    const independentTokens = [];
    {
        const rawAstTokens = mdAst.parse(sectionRaw, { references: Object.assign(Object.create(null), mergedReferences) });
        const excludedRanges = [];
        const commentLineOverrides = new Map();
        const inExcludedLine = (ln) => excludedRanges.some(([s, e]) => ln >= s && ln < e);
        for (let idx = 0; idx < rawAstTokens.length; idx++) {
            const tk = rawAstTokens[idx];
            if (tk.type === 'list_item_open' && tk.map) {
                if (inExcludedLine(tk.map[0])) continue;
                let firstInl = null;
                for (let k = idx + 1; k < rawAstTokens.length; k++) {
                    const pr = rawAstTokens[k];
                    if (pr.type === 'list_item_close' && pr.level === tk.level) break;
                    if (pr.type === 'bullet_list_open' || pr.type === 'ordered_list_open') break;
                    if (pr.type === 'inline') {
                        firstInl = pr;
                        break;
                    }
                }
                if (isExplicitlyFilteredCategoryInline(firstInl)) {
                    excludedRanges.push([tk.map[0], tk.map[1]]);
                }
            } else if (tk.type === 'paragraph_open' && tk.level === 0 && tk.map) {
                const pText = secLines.slice(tk.map[0], tk.map[1]).join('\n').trim();
                if (PLACEHOLDERS.has(pText)) {
                    excludedRanges.push([tk.map[0], tk.map[1]]);
                }
            } else if (tk.type === 'html_block' && tk.level === 0 && tk.map) {
                const rawBlock = tk.content.trim();
                if (isHtmlCommentOnlyText(rawBlock)) {
                    excludedRanges.push([tk.map[0], tk.map[1]]);
                } else if (/<!--[\s\S]*?-->/.test(rawBlock)) {
                    const cleaned = stripHtmlComments(rawBlock).trim();
                    if (!cleaned || PLACEHOLDERS.has(cleaned)) {
                        excludedRanges.push([tk.map[0], tk.map[1]]);
                    } else {
                        commentLineOverrides.set(tk.map[0], cleaned);
                        if (tk.map[1] > tk.map[0] + 1) {
                            excludedRanges.push([tk.map[0] + 1, tk.map[1]]);
                        }
                    }
                }
            }
        }
        const retainedLines = [];
        for (let ln = 0; ln < secLines.length; ln++) {
            if (inExcludedLine(ln)) continue;
            if (commentLineOverrides.has(ln)) {
                retainedLines.push(commentLineOverrides.get(ln));
            } else {
                retainedLines.push(secLines[ln]);
            }
        }
        const independentParsed = mdSafe.parse(retainedLines.join('\n'), {
            references: Object.assign(Object.create(null), mergedReferences),
        });
        let inHeading = false;
        for (const tk of independentParsed) {
            if (tk.type === 'heading_open') {
                inHeading = true;
                continue;
            }
            if (tk.type === 'heading_close') {
                inHeading = false;
                continue;
            }
            if (inHeading) continue;
            if (tk.type === 'inline') {
                const trimmed = (tk.content || '').trim();
                if (!trimmed || PLACEHOLDERS.has(trimmed) || isHtmlCommentOnlyText(trimmed)) continue;
                independentTokens.push(tk);
            } else if (tk.type === 'fence' || tk.type === 'code_block' || tk.type === 'html_block') {
                independentTokens.push(tk);
            }
        }
    }
    const markdown = rawJoined ? appendReferencedDefinitions(rawJoined, mergedReferences) : '';
    return { markdown, userItemCount, originalKeptTokens, independentTokens };
}

function extractReleaseNotes(changelog, version) {
    if (!/^\d+\.\d+\.\d+$/.test(version)) throw new Error('Invalid release version');
    const lines = changelog.split(/\r?\n/);
    const { headings, references } = parseTopLevelH2Headings(changelog);
    const matches = headings.filter((h) => h.text === `[${version}]` || h.text.startsWith(`[${version}] `));
    if (matches.length === 0) throw new Error(`Missing CHANGELOG section for ${version}`);
    if (matches.length > 1) throw new Error(`Duplicate CHANGELOG section for ${version}`);
    const match = matches[0];
    const hIdx = headings.indexOf(match);
    const bodyStart = match.endLine;
    const bodyEnd = (hIdx + 1 < headings.length) ? headings[hIdx + 1].startLine : lines.length;
    const sectionRaw = lines.slice(bodyStart, bodyEnd).join('\n');
    return extractUserFacingFromSection(sectionRaw, references);
}

function extractUnreleasedAndBump(changelog, newVersion, dateStr) {
    if (!/^\d+\.\d+\.\d+$/.test(newVersion)) throw new Error('Invalid release version');
    const lines = changelog.split(/\r?\n/);
    const { headings, references } = parseTopLevelH2Headings(changelog);
    const unreleased = headings.filter((h) => h.text === '[Unreleased]');
    if (unreleased.length !== 1) {
        throw new Error(`CHANGELOG.md must contain exactly 1 "## [Unreleased]" heading (found ${unreleased.length}).`);
    }
    const dupVersion = headings.filter((h) => h.text === `[${newVersion}]` || h.text.startsWith(`[${newVersion}] `));
    if (dupVersion.length > 0) {
        throw new Error(`CHANGELOG.md already contains a section for [${newVersion}].`);
    }
    const uIdx = headings.indexOf(unreleased[0]);
    const bodyStart = unreleased[0].endLine;
    const bodyEnd = (uIdx + 1 < headings.length) ? headings[uIdx + 1].startLine : lines.length;
    const sectionRaw = lines.slice(bodyStart, bodyEnd).join('\n');
    const { markdown, userItemCount } = extractUserFacingFromSection(sectionRaw, references);
    if (userItemCount === 0 || !markdown) {
        throw new Error('CHANGELOG.md [Unreleased] section has no top-level user-facing entries. Document changes before releasing.');
    }
    const lineEnding = changelog.includes('\r\n') ? '\r\n' : '\n';
    const updatedLines = [
        ...lines.slice(0, unreleased[0].startLine),
        '## [Unreleased]',
        '_无待发布的变更_',
        '',
        `## [${newVersion}] - ${dateStr}`,
        ...lines.slice(unreleased[0].endLine),
    ];
    return {
        notesMarkdown: markdown,
        updatedChangelog: updatedLines.join(lineEnding),
        userItemCount,
    };
}

function renderReleaseNotes(changelog, version) {
    const { markdown } = extractReleaseNotes(changelog, version);
    return '<h2>更新内容</h2>\n' + mdSafe.render(markdown) +
        `<p><a href="https://github.com/xykong/flux-markdown/releases/tag/v${version}">查看完整更新日志</a></p>`;
}

function decodeHtmlEntities(raw) {
    // B27-40: Decode HTML character references in ONE single pass so nested entities such as
    // `&amp;quot;` decode to `&quot;` rather than being double-decoded into `"`!
    return String(raw || '').replace(/&(amp|quot|#39|apos|lt|gt);/gi, (match, name) => {
        switch (name.toLowerCase()) {
            case 'amp': return '&';
            case 'quot': return '"';
            case '#39':
            case 'apos': return "'";
            case 'lt': return '<';
            case 'gt': return '>';
            default: return match;
        }
    });
}

function extractHtmlLinkHrefs(htmlText) {
    const hrefs = new Set();
    const re = /<a\b[^>]*\bhref\s*=\s*(?:"([^"]*)"|'([^']*)')/gi;
    let m;
    while ((m = re.exec(htmlText)) !== null) {
        const rawHref = m[1] !== undefined ? m[1] : m[2];
        hrefs.add(decodeHtmlEntities(rawHref));
    }
    return hrefs;
}

function isPureArtworkInline(inlineTok) {
    if (!inlineTok || !Array.isArray(inlineTok.children) || inlineTok.children.length === 0) return false;
    let sawImage = false;
    for (const c of inlineTok.children) {
        if (c.type === 'image') {
            sawImage = true;
        } else if (c.type === 'html_inline' && /^<\s*img\b[^>]*>$/i.test((c.content || '').trim())) {
            sawImage = true;
        } else if (c.type === 'text') {
            const trimmed = (c.content || '').trim();
            if (!trimmed) continue;
            // With html: false, standalone raw HTML artwork (<img ...> or wrapped <p><img ...></p>)
            // tokenizes as text; recognize only pure image/comment artwork fragments without enabling HTML rendering (B14-08).
            if (isPureArtworkHtmlBlock(trimmed)) {
                sawImage = true;
            } else {
                return false;
            }
        } else if (c.type === 'softbreak' || c.type === 'hardbreak') {
            continue;
        } else {
            return false;
        }
    }
    return sawImage;
}

function isPureArtworkHtmlBlock(rawContent) {
    const trimmed = String(rawContent || '').trim();
    if (!trimmed) return true;
    // B19-13: Strip individual HTML comment tokens non-greedily so visible text sandwiched
    // between two comments (`<!-- a -->text<!-- b -->`) is NEVER hidden as a pure comment!
    let rest = trimmed;
    while (true) {
        const next = rest.replace(/<!--[\s\S]*?-->/g, '');
        if (next === rest) break;
        rest = next;
    }
    if (rest.includes('<!--') || rest.includes('-->')) return false;
    const remaining = rest.trim();
    if (!remaining) return true;
    if (/^(?:<\s*(?:p|div|figure|center)\b[^>]*>\s*)?<\s*img\b[^>]*\/?>(?:\s*<\/\s*(?:p|div|figure|center)\s*>)?$/i.test(remaining)) {
        return true;
    }
    return false;
}

/// Returns candidate views of the normalized Markdown after stripping 0, 1, 2, ... leading pure
/// celebration artwork blocks (Markdown image paragraphs or standalone raw HTML `<img>` / wrapper
/// / HTML comment blocks at the top of a GitHub Release body), keeping `html: false` AND
/// preserving the FULL document's already-resolved AST tokens so reference definitions placed
/// before an artwork block can NEVER be hidden by suffix reparsing (B14-08, B16-09, B28-17).
function listAllowedArtworkCandidates(markdownText) {
    const normalized = String(markdownText || '').replace(/\r\n/g, '\n');
    const lines = normalized.split('\n');
    const fullEnv = {};
    const tokens = mdSafe.parse(normalized, fullEnv);
    const candidates = [{ text: normalized, tokens }];
    let i = 0;
    while (i < tokens.length) {
        const t = tokens[i];
        if (t.level !== 0) {
            i++;
            continue;
        }
        let nextDropLine = null;
        let nextTokIdx = null;
        if (t.type === 'html_block' && t.map && isPureArtworkHtmlBlock(t.content)) {
            nextDropLine = t.map[1];
            nextTokIdx = i + 1;
            i = nextTokIdx;
        } else if (t.type === 'paragraph_open' && t.map) {
            const inlineTok = tokens[i + 1];
            const closeTok = tokens[i + 2];
            if (inlineTok && inlineTok.type === 'inline' && closeTok && closeTok.type === 'paragraph_close') {
                const rawPara = lines.slice(t.map[0], t.map[1]).join('\n').trim();
                if (isPureArtworkInline(inlineTok) || isPureArtworkHtmlBlock(rawPara)) {
                    nextDropLine = t.map[1];
                    nextTokIdx = i + 3;
                    i = nextTokIdx;
                }
            }
        }
        if (nextDropLine === null || nextTokIdx === null) {
            break;
        }
        const suffix = lines.slice(nextDropLine).join('\n').replace(/^\n+/, '');
        candidates.push({ text: suffix, tokens: tokens.slice(nextTokIdx) });
    }
    return candidates;
}

function listAllowedArtworkSuffixes(markdownText) {
    return listAllowedArtworkCandidates(markdownText).map((c) => c.text);
}

function stripAllowedArtworkPrefix(markdownText) {
    const suffixes = listAllowedArtworkSuffixes(markdownText);
    return suffixes[suffixes.length - 1];
}

function extractHtmlAnchors(htmlText) {
    const anchors = [];
    const re = /<a\b[^>]*\bhref\s*=\s*(?:"([^"]*)"|'([^']*)')[^>]*>([\s\S]*?)<\/a>/gi;
    let m;
    while ((m = re.exec(htmlText)) !== null) {
        const rawHref = m[1] !== undefined ? m[1] : m[2];
        const innerText = decodeHtmlEntities(String(m[3] || '').replace(/<[^>]+>/g, '')).trim();
        anchors.push({ href: decodeHtmlEntities(rawHref), text: innerText });
    }
    return anchors;
}

const PROJECT_GITHUB_OWNER = 'xykong';
const PROJECT_GITHUB_REPO = 'flux-markdown';

function escapeRegExp(str) {
    return String(str).replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
}

function normalizeGitHubProfileUsername(href) {
    const m = String(href || '').trim().match(/^https:\/\/github\.com\/([A-Za-z0-9](?:[A-Za-z0-9-]{0,38}))\/?$/i);
    return m ? m[1].toLowerCase() : null;
}

// B08: Strictly validate GitHub issue/PR owner, repository, route (`issues` or `pull`), number,
// and allowed fragment suffixes so invalid paths (`/issues/44/does-not-exist`) are rejected!
function parseGitHubIssueOrPRUrl(href) {
    const raw = String(href || '').trim();
    const m = raw.match(
        /^https:\/\/github\.com\/([A-Za-z0-9](?:[A-Za-z0-9-]{0,38}))\/([A-Za-z0-9._-]+)\/(issues|pull)\/([1-9]\d*)(?:\/)?(?:#(?:issuecomment-\d+|discussion_r\d+|pullrequestreview-\d+|event-\d+|top|issue-\d+))?$/i
    );
    if (!m) return null;
    const owner = m[1].toLowerCase();
    const repo = m[2].toLowerCase();
    return {
        owner,
        repo,
        kind: m[3].toLowerCase(),
        number: m[4],
        isProjectRepo: owner === PROJECT_GITHUB_OWNER && repo === PROJECT_GITHUB_REPO,
    };
}

function looksLikeGitHubIssueOrPRUrl(href) {
    return /^https:\/\/github\.com\/[^/\s]+\/[^/\s]+\/(?:issues|pull)\/[1-9]\d*(?:[/?#].*)?$/i.test(String(href || '').trim());
}

function parseGitHubIssueOrPRNumber(href) {
    const parsed = parseGitHubIssueOrPRUrl(href);
    return parsed ? parsed.number : null;
}

function anchorTextContainsExactHandle(anchorText, handle) {
    const re = new RegExp(`(?:^|[^A-Za-z0-9._%+-])${escapeRegExp(handle)}(?![A-Za-z0-9-])`, 'i');
    return re.test(String(anchorText || ''));
}

function extractIssueRefsFromText(text) {
    const refs = [];
    const re = /(?:^|[^A-Za-z0-9._/-])(?:([A-Za-z0-9](?:[A-Za-z0-9-]{0,38}))\/([A-Za-z0-9._-]+))?(#([1-9]\d*))\b/g;
    let m;
    while ((m = re.exec(String(text || ''))) !== null) {
        const qualOwner = m[1] ? m[1].toLowerCase() : null;
        const qualRepo = m[2] ? m[2].toLowerCase() : null;
        const refText = qualOwner && qualRepo ? `${m[1]}/${m[2]}${m[3]}` : m[3];
        refs.push({
            refText,
            num: m[4],
            owner: qualOwner,
            repo: qualRepo,
        });
    }
    return refs;
}

// B35-28 & B21: Attribution phrase cues used to detect code-formatted handles (`reported by \`@alice\``)
// and explicit human reporter/contributor attribution items while allowing ordinary technical/system
// diagnostic prose (e.g. "Fixed an error reported by macOS when opening local files.").
const CODE_HANDLE_ATTRIBUTION_BEFORE_RE = /(?:\b(?:reported|contributed|authored|submitted|fixed|implemented|suggested|filed|raised|identified|discovered|spotted|flagged|tested|verified|co-authored)\s+by|\b(?:special\s+|many\s+)?thanks?(?:\s+to)?|\bthank\s+you(?:\s+to)?|\bcredit(?:s|ed)?\s+to|\bshout[- ]?out\s+to|(?:感谢|致谢|鸣谢|由))\s*(?:[,:&/]|and|or|和|与|及|、|\s|@[\w-]+)*$/i;
const CODE_HANDLE_ATTRIBUTION_AFTER_RE = /^\s*(?:(?:for|on)\s+(?:reporting|contributing|feedback|the\s+report|the\s+fix|identifying|testing|verifying|suggesting|filing|raising)|(?:报告|反馈|贡献|提交|发现|协助|排查|提供|修复|测试|验证))/i;
// Phrases that declare a human reporter/contributor credit on a change item unless followed by a
// non-human software/system agent noun:
const UNCONDITIONAL_CREDIT_PHRASE_GLOBAL_RE = /\b(?:reported|contributed|authored|submitted|filed|raised|co-authored)\s+by\b/gi;
const SOFTWARE_AGENT_AFTER_CREDIT_RE = /^\s+(?:macOS|OS\s+X|Apple|Finder|Quick\s*Look|LaunchServices|WebKit|WKWebView|Sparkle|AppKit|SwiftUI|CoreServices|Foundation|Xcode|xcodebuild|clang|Swift|Git|pluginkit|codesign|duti|qlmanage|Node(?:\.js)?|npm|Vite|Jest|Playwright|Mermaid|MathJax|KaTeX|Typst|Graphviz|Vega(?:-Lite)?|Chromium|Safari|Homebrew|MacPorts|GitHub(?:\s+Actions)?|CI|os_log|launchd|cfprefsd|sandboxd|(?:the|a|an)\s+(?:system|os|operating\s+system|kernel|runtime|compiler|browser|renderer|extension|app|application|host|service|daemon|sandbox|api|sdk|framework|library|parser|script|tool|cli|process|worker|helper|installer|updater|server|client|proxy|network|filesystem|volume|error|exception|warning|diagnostic|probe|check|verifier|validator))\b/i;
// Phrases that declare a reporter/contributor credit when paired with a handle or GitHub profile link
// (so ordinary technical prose like "fixed by clearing the cache" or "faster thanks to lazy loading" stays allowed):
const PERSON_PAIRED_CREDIT_PHRASE_RE = /(?:\b(?:reported|contributed|authored|submitted|fixed|implemented|suggested|filed|raised|identified|discovered|spotted|flagged|tested|verified|co-authored)\s+by\b|\b(?:special\s+|many\s+)?thanks?(?:\s+to)?\b|\bthank\s+you(?:\s+to)?\b|\bcredit(?:s|ed)?\s+to\b|\bshout[- ]?out\s+to\b|(?:感谢|致谢|鸣谢|报告|反馈|贡献))/i;

function isAttributionCodeSpan(children, idx) {
    const token = children[idx];
    if (!token || token.type !== 'code_inline') return false;
    const raw = String(token.content || '');
    // Preserve ordinary code/path/package/command snippets such as `$HOME | \path @inside` or `@scope/pkg`.
    if (/[/\\$|=]/.test(raw)) return false;
    let before = '';
    for (let j = idx - 1; j >= 0 && before.length < 120; j--) {
        const prev = children[j];
        if (prev.type === 'text' || prev.type === 'code_inline') {
            before = prev.content + before;
        }
    }
    let after = '';
    for (let j = idx + 1; j < children.length && after.length < 100; j++) {
        const next = children[j];
        if (next.type === 'text' || next.type === 'code_inline') {
            after += next.content;
        }
    }
    return CODE_HANDLE_ATTRIBUTION_BEFORE_RE.test(before) || CODE_HANDLE_ATTRIBUTION_AFTER_RE.test(after);
}

function hasExplicitCreditRequirement(plainText, itemHandles, itemLinks) {
    const text = String(plainText || '');
    const hasPersonHandle = Array.isArray(itemHandles) && itemHandles.length > 0;
    const hasProfileLink = Array.isArray(itemLinks) && itemLinks.some(l => normalizeGitHubProfileUsername(l.href));
    UNCONDITIONAL_CREDIT_PHRASE_GLOBAL_RE.lastIndex = 0;
    let m;
    while ((m = UNCONDITIONAL_CREDIT_PHRASE_GLOBAL_RE.exec(text)) !== null) {
        const after = text.slice(m.index + m[0].length);
        // B21: Ordinary software/system diagnostic prose ("reported by macOS") is not a human
        // reporter credit unless the item also contains a person handle or GitHub profile link.
        if (SOFTWARE_AGENT_AFTER_CREDIT_RE.test(after) && !hasPersonHandle && !hasProfileLink) {
            continue;
        }
        return true;
    }
    if (!PERSON_PAIRED_CREDIT_PHRASE_RE.test(text)) return false;
    return hasPersonHandle || hasProfileLink;
}

function collectNormalizedSemantics(markdownText, preParsedTokens = null) {
    const tokens = Array.isArray(preParsedTokens) ? preParsedTokens : mdSafe.parse(markdownText, {});
    const items = [];
    const blocks = [];
    const links = [];
    const handles = new Set();
    const forbiddenCreditHeadings = [];
    // B32-11 & B33-19: Track raw HTML anchor markup in prose, per-inline handle-to-profile-anchor
    // bindings, AND issue/PR `#N` references associated with credits so bare `#42` or mismatched
    // `[#42](.../issues/45)` never pass parity!
    const rawHtmlAnchorSnippets = [];
    const proseHandleAudits = [];
    const creditOnlyItems = [];
    const listItemStack = [];

    function walkInline(inlineTok, targetScope) {
        if (!inlineTok || !Array.isArray(inlineTok.children)) return;
        let activeHref = null;
        let activeLinkIdx = null;
        let nextLinkIdx = 0;
        let activeText = '';
        let activeHasProseText = false;
        let activeHasAttributionCode = false;
        let plainText = '';
        const itemLinks = [];
        const itemProseHandles = [];
        const itemIssueRefs = [];
        // B12 & B11: Build a contiguous visible-character stream with per-character link ownership
        // across adjacent inline/formatting tokens so `[@ali](https://github.com/ali)ce` and
        // `[@ali](https://github.com/ali)**ce**` are evaluated as the complete visible handle `@alice`
        // (whose single profile anchor must span all visible characters!), AND track character spans
        // of every anchor so per-clause credit checks validate each explicit credit independently!
        let visibleStream = '';
        const visibleCharMeta = [];
        const itemLinkSpans = [];
        let activeLinkSpanStart = 0;
        const handleRe = /(?:^|[^A-Za-z0-9._%+-])(@([A-Za-z0-9](?:[A-Za-z0-9-]{0,38})))(?![A-Za-z0-9-])/g;
        for (let ci = 0; ci < inlineTok.children.length; ci++) {
            const c = inlineTok.children[ci];
            if (c.type === 'link_open') {
                activeHref = c.attrGet('href') || '';
                activeLinkIdx = nextLinkIdx++;
                activeLinkSpanStart = visibleStream.length;
                activeText = '';
                activeHasProseText = false;
                activeHasAttributionCode = false;
            } else if (c.type === 'link_close') {
                if (activeHref !== null) {
                    const trimmedLabel = activeText.trim();
                    const pair = { text: trimmedLabel, href: activeHref };
                    links.push(pair);
                    itemLinks.push(pair);
                    itemLinkSpans.push({
                        text: trimmedLabel,
                        href: activeHref,
                        start: activeLinkSpanStart,
                        end: visibleStream.length,
                    });
                    const foundHandles = trimmedLabel.match(/@[A-Za-z0-9][A-Za-z0-9-]*/g) || [];
                    for (const h of foundHandles) handles.add(h);
                    if (activeHasProseText || looksLikeGitHubIssueOrPRUrl(activeHref)) {
                        for (const ref of extractIssueRefsFromText(trimmedLabel)) {
                            itemIssueRefs.push({
                                ...ref,
                                linkedHref: activeHref,
                            });
                        }
                    }
                }
                activeHref = null;
                activeLinkIdx = null;
                activeText = '';
                activeHasProseText = false;
                activeHasAttributionCode = false;
            } else if (c.type === 'softbreak' || c.type === 'hardbreak') {
                visibleStream += ' ';
                visibleCharMeta.push({ linkIdx: activeLinkIdx, href: activeHref, isCode: false, isAttrCode: false });
                plainText += ' ';
            } else if (c.type === 'text' || c.type === 'code_inline') {
                const isCode = (c.type === 'code_inline');
                const isAttrCode = isCode && isAttributionCodeSpan(inlineTok.children, ci);
                const chunk = String(c.content || '');
                for (let k = 0; k < chunk.length; k++) {
                    visibleStream += chunk[k];
                    visibleCharMeta.push({ linkIdx: activeLinkIdx, href: activeHref, isCode, isAttrCode });
                }
                if (activeHref !== null) {
                    activeText += chunk;
                    if (!isCode) {
                        activeHasProseText = true;
                        const rawAnchorMatch = chunk.match(/<\s*a\b[^>]*>/i);
                        if (rawAnchorMatch) {
                            rawHtmlAnchorSnippets.push(rawAnchorMatch[0]);
                        }
                    } else if (isAttrCode) {
                        activeHasAttributionCode = true;
                    }
                    plainText += ' ' + chunk;
                } else {
                    plainText += ' ' + chunk;
                    const found = chunk.match(/@[A-Za-z0-9][A-Za-z0-9-]*/g) || [];
                    for (const h of found) handles.add(h);
                    if (!isCode) {
                        const rawAnchorMatch = chunk.match(/<\s*a\b[^>]*>/i);
                        if (rawAnchorMatch) {
                            rawHtmlAnchorSnippets.push(rawAnchorMatch[0]);
                        }
                        for (const ref of extractIssueRefsFromText(chunk)) {
                            itemIssueRefs.push({
                                ...ref,
                                linkedHref: null,
                            });
                        }
                    }
                }
            }
        }
        // B12: Evaluate EVERY visible `@handle` across the full concatenated visible stream so
        // trailing characters outside the profile anchor (`[@ali](.../ali)ce`, `[@ali](.../ali)**ce**`)
        // are recognized as part of `@alice` and rejected for lacking a single spanning profile link!
        handleRe.lastIndex = 0;
        let hm;
        while ((hm = handleRe.exec(visibleStream)) !== null) {
            const fullHandle = hm[1];
            const username = hm[2].toLowerCase();
            const handleStart = hm.index + hm[0].length - fullHandle.length;
            const handleEnd = handleStart + fullHandle.length;
            const metas = visibleCharMeta.slice(handleStart, handleEnd);
            const allOrdinaryCode = metas.every(m => m.isCode && !m.isAttrCode && m.linkIdx === null);
            if (allOrdinaryCode) {
                continue;
            }
            handles.add(fullHandle);
            const firstLinkIdx = metas[0] ? metas[0].linkIdx : null;
            const singleSpanningLink =
                firstLinkIdx !== null && metas.every(m => m.linkIdx === firstLinkIdx);
            itemProseHandles.push({
                handle: fullHandle,
                username,
                linkedHref: singleSpanningLink ? metas[0].href : null,
            });
        }
        const renderedHtml = mdSafe.renderer.renderInline(inlineTok.children, mdSafe.options, {});
        if (targetScope) {
            const baseOffset = targetScope.visibleStream.length > 0 ? targetScope.visibleStream.length + 1 : 0;
            if (baseOffset > 0) targetScope.visibleStream += ' ';
            targetScope.visibleStream += visibleStream;
            for (const sp of itemLinkSpans) {
                targetScope.linkSpans.push({
                    ...sp,
                    start: sp.start + baseOffset,
                    end: sp.end + baseOffset,
                });
            }
            targetScope.renderedParts.push(renderedHtml);
            targetScope.plainParts.push(plainText);
            targetScope.handles.push(...itemProseHandles);
            targetScope.issueRefs.push(...itemIssueRefs);
            targetScope.links.push(...itemLinks);
        } else if (itemProseHandles.length > 0 || hasExplicitCreditRequirement(plainText, itemProseHandles, itemLinks)) {
            proseHandleAudits.push({
                renderedHtml,
                plainText: plainText.trim(),
                visibleStream,
                linkSpans: itemLinkSpans,
                handles: itemProseHandles,
                issueRefs: itemIssueRefs,
                links: itemLinks,
                requiresCompleteAttribution: hasExplicitCreditRequirement(plainText, itemProseHandles, itemLinks),
            });
            if (itemProseHandles.length > 0 && isStandaloneCreditOnlyItemText(plainText)) {
                creditOnlyItems.push(plainText.trim());
            }
        }
    }

    function renderInlinePreservingCodeWhitespace(children) {
        if (!Array.isArray(children) || children.length === 0) return '';
        let out = '';
        let proseChunk = [];
        const flushProse = () => {
            if (proseChunk.length === 0) return;
            const renderedProse = mdSafe.renderer.renderInline(proseChunk, mdSafe.options, {});
            out += renderedProse.replace(/\s+/g, ' ');
            proseChunk = [];
        };
        for (const child of children) {
            if (child.type === 'code_inline') {
                // B13-22: Preserve inline <code> content verbatim (including repeated spaces!).
                flushProse();
                out += mdSafe.renderer.renderInline([child], mdSafe.options, {});
            } else {
                proseChunk.push(child);
            }
        }
        flushProse();
        return out.trim();
    }

    // B14-08 & B31-10: Emit full structural token stream AND non-heading content units (inlines,
    // fences, code blocks, non-comment HTML blocks) so verifyReleaseNotesParity compares all
    // retained user-facing content independently, not only links and handles!
    const contentUnits = [];
    let insideHeading = false;
    for (let i = 0; i < tokens.length; i++) {
        const t = tokens[i];
        if (t.type === 'list_item_open') {
            // B34-31: Accumulate links, handles, and issue references across ALL paragraphs of
            // one enclosing list item while preserving nested list-item boundaries!
            listItemStack.push({
                renderedParts: [],
                plainParts: [],
                visibleStream: '',
                linkSpans: [],
                handles: [],
                issueRefs: [],
                links: [],
                hasNestedContent: false,
            });
            blocks.push(JSON.stringify([t.type, t.level, t.tag || '']));
        } else if (t.type === 'list_item_close') {
            const scope = listItemStack.pop();
            if (scope) {
                const combinedPlain = scope.plainParts.join(' ').trim();
                const requiresComplete = hasExplicitCreditRequirement(combinedPlain, scope.handles, scope.links);
                if (scope.handles.length > 0 || requiresComplete) {
                    proseHandleAudits.push({
                        renderedHtml: scope.renderedParts.join('\n'),
                        plainText: combinedPlain,
                        visibleStream: scope.visibleStream,
                        linkSpans: scope.linkSpans,
                        handles: scope.handles,
                        issueRefs: scope.issueRefs,
                        links: scope.links,
                        requiresCompleteAttribution: requiresComplete,
                    });
                    if ((scope.handles.length > 0 || requiresComplete) && !scope.hasNestedContent && isStandaloneCreditOnlyItemText(combinedPlain)) {
                        creditOnlyItems.push(combinedPlain);
                    }
                }
                if (listItemStack.length > 0 && combinedPlain) {
                    listItemStack[listItemStack.length - 1].hasNestedContent = true;
                }
            }
            blocks.push(JSON.stringify([t.type, t.level, t.tag || '']));
        } else if (t.type === 'heading_open') {
            insideHeading = true;
            blocks.push(JSON.stringify([t.type, t.level, t.tag]));
        } else if (t.type === 'heading_close') {
            insideHeading = false;
            blocks.push(JSON.stringify([t.type, t.level, t.tag]));
        } else if (t.type === 'inline') {
            if (insideHeading && isForbiddenCreditHeadingText(t.content)) {
                forbiddenCreditHeadings.push(t.content.trim());
            }
            const enclosingScope = (!insideHeading && listItemStack.length > 0)
                ? listItemStack[listItemStack.length - 1]
                : null;
            walkInline(t, enclosingScope);
            const normalized = renderInlinePreservingCodeWhitespace(t.children || []);
            items.push(normalized);
            blocks.push(JSON.stringify(['inline', t.level, normalized]));
            if (!insideHeading && normalized) {
                contentUnits.push(JSON.stringify(['inline', normalized]));
            }
        } else if (t.type === 'fence') {
            // Preserve fenced command/code blocks with unambiguous JSON-encoded fields so colons
            // can never collide across the language info / content boundary (B10-09, B15-14).
            const info = (t.info || '').trim();
            const content = String(t.content || '').replace(/\r\n/g, '\n').replace(/\n+$/, '');
            blocks.push(JSON.stringify(['fence', t.level, info, content]));
            contentUnits.push(JSON.stringify(['fence', info, content]));
        } else if (t.type === 'code_block') {
            const content = String(t.content || '').replace(/\r\n/g, '\n').replace(/\n+$/, '');
            blocks.push(JSON.stringify(['code_block', t.level, content]));
            contentUnits.push(JSON.stringify(['code_block', content]));
        } else if (t.type === 'html_block') {
            const trimmedHtml = String(t.content || '').trim();
            blocks.push(JSON.stringify(['html', t.level, trimmedHtml]));
            if (trimmedHtml && !isHtmlCommentOnlyText(trimmedHtml)) {
                contentUnits.push(JSON.stringify(['html', trimmedHtml]));
            }
        } else if (t.type === 'ordered_list_open') {
            const startAttr = t.attrGet('start') || '1';
            blocks.push(JSON.stringify(['ordered_list_open', t.level, startAttr]));
        } else if (t.type === 'th_open' || t.type === 'td_open') {
            const styleAttr = t.attrGet('style') || '';
            blocks.push(JSON.stringify([t.type, t.level, styleAttr]));
        } else {
            blocks.push(JSON.stringify([t.type, t.level, t.tag || '']));
        }
    }
    links.sort((a, b) => (a.href === b.href ? a.text.localeCompare(b.text) : a.href.localeCompare(b.href)));
    return {
        items,
        blocks,
        contentUnits,
        links,
        handles: [...handles].sort(),
        forbiddenCreditHeadings,
        creditOnlyItems,
        rawHtmlAnchorSnippets,
        proseHandleAudits,
        html: mdSafe.render(markdownText),
    };
}

function validateClickableCreditAnchors(semantics, sparkleHtml, version) {
    // B33-18 & B34-32: Reject standalone Acknowledgments / 致谢 headings AND credit-only bullets!
    if (semantics.forbiddenCreditHeadings && semantics.forbiddenCreditHeadings.length > 0) {
        throw new Error(
            `Forbidden standalone attribution heading '${semantics.forbiddenCreditHeadings[0]}' in release notes for v${version}; ` +
            'put reporter/contributor credits directly inside the corresponding feature or fix item.'
        );
    }
    if (semantics.creditOnlyItems && semantics.creditOnlyItems.length > 0) {
        throw new Error(
            `Standalone credit-only item (${JSON.stringify(semantics.creditOnlyItems[0])}) has no associated feature or fix description in v${version}; ` +
            'put reporter/contributor credits directly inside the corresponding change item.'
        );
    }
    function assertIssueLinkMatchesLabel(linkText, href) {
        if (looksLikeGitHubIssueOrPRUrl(href) && !parseGitHubIssueOrPRUrl(href)) {
            throw new Error(
                `Malformed or unsupported GitHub issue/PR URL ${href} in v${version}; ` +
                'use https://github.com/<owner>/<repo>/issues/<number> or /pull/<number> (optional #issuecomment-N fragment).'
            );
        }
        const parsedUrl = parseGitHubIssueOrPRUrl(href);
        if (!parsedUrl) return;
        const labelRefs = extractIssueRefsFromText(linkText);
        for (const ref of labelRefs) {
            if (ref.num !== parsedUrl.number) {
                throw new Error(
                    `Issue/PR link label ${JSON.stringify(linkText)} disagrees with destination #${parsedUrl.number} (${href}) in v${version}.`
                );
            }
            if (ref.owner && ref.repo) {
                if (ref.owner !== parsedUrl.owner || ref.repo !== parsedUrl.repo) {
                    throw new Error(
                        `Qualified issue/PR link label ${JSON.stringify(linkText)} disagrees with destination repository ${parsedUrl.owner}/${parsedUrl.repo} (${href}) in v${version}.`
                    );
                }
            } else if (!parsedUrl.isProjectRepo) {
                throw new Error(
                    `Unqualified issue/PR reference ${ref.refText} must point to ${PROJECT_GITHUB_OWNER}/${PROJECT_GITHUB_REPO}, not ${parsedUrl.owner}/${parsedUrl.repo} (${href}) in v${version}; ` +
                    `qualify foreign references explicitly as [${parsedUrl.owner}/${parsedUrl.repo}#${parsedUrl.number}](${href}).`
                );
            }
        }
    }

    // B34-31 & B08: Verify ALL numbered GitHub issue/PR links across the entire release note (not just
    // single-paragraph credited items) including repository ownership and strict URL path syntax!
    for (const link of (semantics.links || [])) {
        assertIssueLinkMatchesLabel(link.text, link.href);
    }
    // B32-11 & B33-19: Reject raw HTML anchor tags in prose (which mdSafe escapes to literal `&lt;a ...&gt;`),
    // require every prose `@handle` credit to render as a clickable GitHub profile anchor, AND verify
    // every explicit `#N` issue/PR reference in a credited item links to the exact matching issue/PR #N!
    if (semantics.rawHtmlAnchorSnippets.length > 0) {
        throw new Error(
            `Unsupported raw HTML anchor markup (${semantics.rawHtmlAnchorSnippets[0]}) in release notes for v${version}; ` +
            'use Markdown link syntax [@user](https://github.com/user) so Sparkle renders a clickable link.'
        );
    }
    const allAnchors = extractHtmlAnchors(sparkleHtml);
    for (const audit of semantics.proseHandleAudits) {
        const itemAnchors = extractHtmlAnchors(audit.renderedHtml);
        for (const entry of audit.handles) {
            const linkedUser = normalizeGitHubProfileUsername(entry.linkedHref);
            if (!linkedUser || linkedUser !== entry.username) {
                throw new Error(
                    `Attribution handle ${entry.handle} in v${version} is not a clickable Markdown GitHub profile link matching its full username; ` +
                    `use [${entry.handle}](https://github.com/${entry.handle.slice(1)}).`
                );
            }
            const hasClickableItemProfile = itemAnchors.some(
                a => normalizeGitHubProfileUsername(a.href) === entry.username && anchorTextContainsExactHandle(a.text, entry.handle)
            );
            const hasClickableSparkleProfile = allAnchors.some(
                a => normalizeGitHubProfileUsername(a.href) === entry.username && anchorTextContainsExactHandle(a.text, entry.handle)
            );
            if (!hasClickableItemProfile || !hasClickableSparkleProfile) {
                throw new Error(
                    `Attribution handle ${entry.handle} in v${version} did not render as a clickable GitHub profile anchor with full visible handle in Sparkle HTML.`
                );
            }
        }
        for (const ref of (audit.issueRefs || [])) {
            const parsedRefUrl = parseGitHubIssueOrPRUrl(ref.linkedHref);
            if (!parsedRefUrl) {
                throw new Error(
                    `Attributed issue/PR reference ${ref.refText} in v${version} is not linked to a valid GitHub issue/PR URL; ` +
                    `use [${ref.refText}](https://github.com/${PROJECT_GITHUB_OWNER}/${PROJECT_GITHUB_REPO}/issues/${ref.num}).`
                );
            }
            if (parsedRefUrl.number !== ref.num) {
                throw new Error(
                    `Attributed issue/PR reference ${ref.refText} in v${version} points to mismatched number #${parsedRefUrl.number} (${ref.linkedHref}).`
                );
            }
            if (ref.owner && ref.repo) {
                if (ref.owner !== parsedRefUrl.owner || ref.repo !== parsedRefUrl.repo) {
                    throw new Error(
                        `Attributed issue/PR reference ${ref.refText} in v${version} disagrees with destination repository ${parsedRefUrl.owner}/${parsedRefUrl.repo} (${ref.linkedHref}).`
                    );
                }
            } else if (!parsedRefUrl.isProjectRepo) {
                throw new Error(
                    `Unqualified attributed reference ${ref.refText} in v${version} points to foreign repository ${parsedRefUrl.owner}/${parsedRefUrl.repo} (${ref.linkedHref}); ` +
                    `bind bare #N to ${PROJECT_GITHUB_OWNER}/${PROJECT_GITHUB_REPO} or write [${parsedRefUrl.owner}/${parsedRefUrl.repo}#${parsedRefUrl.number}](${ref.linkedHref}).`
                );
            }
            const matchesRenderedIssueAnchor = (a) => {
                const p = parseGitHubIssueOrPRUrl(a.href);
                if (!p || p.number !== ref.num || p.owner !== parsedRefUrl.owner || p.repo !== parsedRefUrl.repo) return false;
                return a.text.includes(ref.refText);
            };
            const hasMatchingItemAnchor = itemAnchors.some(matchesRenderedIssueAnchor);
            const hasMatchingSparkleAnchor = allAnchors.some(matchesRenderedIssueAnchor);
            if (!hasMatchingItemAnchor || !hasMatchingSparkleAnchor) {
                throw new Error(
                    `Attributed issue/PR reference ${ref.refText} in v${version} did not render as a matching clickable anchor in Sparkle HTML.`
                );
            }
        }
        // B35-28, B07 & B11: Explicit reporter/contributor credits MUST validate EVERY profile
        // anchor and EVERY explicit human credit clause independently so one valid contributor
        // (`[@bob](.../bob)`) can never mask an invalid reporter (`[Alice](.../mallory)`) or omit
        // its associated issue/PR link!
        if (audit.requiresCompleteAttribution) {
            const matchesCompleteProfileAnchor = (a) => {
                const user = normalizeGitHubProfileUsername(a.href);
                if (!user) return false;
                return anchorTextContainsExactHandle(a.text, `@${user}`);
            };
            // B11-1: Every GitHub profile anchor inside an explicit-credit item MUST carry a complete matching @username!
            for (const anchor of itemAnchors) {
                const profileUser = normalizeGitHubProfileUsername(anchor.href);
                if (profileUser && !anchorTextContainsExactHandle(anchor.text, `@${profileUser}`)) {
                    throw new Error(
                        `Explicit reporter/contributor attribution in v${version} (${JSON.stringify(audit.plainText.slice(0, 120))}) ` +
                        `contains GitHub profile link ${anchor.href} whose visible text ${JSON.stringify(anchor.text)} lacks a complete matching @${profileUser} handle.`
                    );
                }
            }
            const hasItemProfileAnchor = itemAnchors.some(matchesCompleteProfileAnchor);
            const hasSparkleProfileAnchor = allAnchors.some(matchesCompleteProfileAnchor);
            if (!hasItemProfileAnchor || !hasSparkleProfileAnchor) {
                throw new Error(
                    `Explicit reporter/contributor attribution in v${version} (${JSON.stringify(audit.plainText.slice(0, 120))}) ` +
                    'is missing a clickable GitHub profile link with a complete matching @username; use [@user](https://github.com/user).'
                );
            }
            const hasItemIssueOrPRAnchor = itemAnchors.some(a => Boolean(parseGitHubIssueOrPRUrl(a.href)));
            const hasSparkleIssueOrPRAnchor = allAnchors.some(a => Boolean(parseGitHubIssueOrPRUrl(a.href)));
            if (!hasItemIssueOrPRAnchor || !hasSparkleIssueOrPRAnchor) {
                throw new Error(
                    `Explicit reporter/contributor attribution in v${version} (${JSON.stringify(audit.plainText.slice(0, 120))}) ` +
                    'is missing a clickable GitHub issue or PR link (e.g. [#42](https://github.com/xykong/flux-markdown/issues/42)).'
                );
            }
            // B11-2: Check EVERY explicit human credit clause independently (e.g. `reported by ...`,
            // `implemented by ...`, `contributed by ...`, `thanks to ...`)!
            const vStream = String(audit.visibleStream || '');
            const lSpans = Array.isArray(audit.linkSpans) ? audit.linkSpans : [];
            const creditClauseRe = /(?:\b(?:reported|filed|raised|contributed|authored|submitted|implemented|fixed|co-authored)\s+by\b|\b(?:special\s+|many\s+)?thanks?\s+to\b|\bthank\s+you\s+to\b|\bcredit(?:s|ed)?\s+to\b|\bshout[- ]?out\s+to\b|(?:感谢|致谢|鸣谢))/gi;
            const clauseStarts = [];
            let cm;
            while ((cm = creditClauseRe.exec(vStream)) !== null) {
                const afterCue = vStream.slice(cm.index + cm[0].length);
                if (SOFTWARE_AGENT_AFTER_CREDIT_RE.test(afterCue)) {
                    continue;
                }
                const cueLower = cm[0].toLowerCase();
                // Ignore non-human technical `fixed by <verb-ing>/clearing/...` unless followed by a handle or profile link in its span.
                clauseStarts.push({
                    start: cm.index,
                    cueEnd: cm.index + cm[0].length,
                    cue: cueLower,
                    isFixedBy: /^fixed\s+by$/.test(cueLower),
                    isReporterCue: /^(?:reported|filed|raised)\s+by$/.test(cueLower),
                    isImplCue: /^(?:implemented|contributed|authored|submitted|co-authored|fixed)\s+by$/.test(cueLower),
                });
            }
            const humanClauses = [];
            for (let k = 0; k < clauseStarts.length; k++) {
                const cur = clauseStarts[k];
                const end = (k + 1 < clauseStarts.length) ? clauseStarts[k + 1].start : vStream.length;
                const sliceSpans = lSpans.filter(s => s.start >= cur.start && s.end <= end);
                if (cur.isFixedBy) {
                    const sliceText = vStream.slice(cur.cueEnd, end);
                    const hasHandleOrProfile = /@[A-Za-z0-9]/.test(sliceText)
                        || sliceSpans.some(s => Boolean(normalizeGitHubProfileUsername(s.href)));
                    if (!hasHandleOrProfile) continue;
                }
                humanClauses.push({ ...cur, end, spans: sliceSpans });
            }
            if (humanClauses.length >= 2) {
                const firstClauseStart = humanClauses[0].start;
                const hasSharedLeadingIssueOrPR = lSpans.some(
                    s => s.end <= firstClauseStart && Boolean(parseGitHubIssueOrPRUrl(s.href))
                );
                for (const cl of humanClauses) {
                    const clauseHasValidProfile = cl.spans.some(s => {
                        const u = normalizeGitHubProfileUsername(s.href);
                        return Boolean(u) && anchorTextContainsExactHandle(s.text, `@${u}`);
                    });
                    if (!clauseHasValidProfile) {
                        throw new Error(
                            `Explicit credit clause ${JSON.stringify(vStream.slice(cl.start, cl.end).trim())} in v${version} ` +
                            'is missing its own clickable GitHub profile link with a complete matching @username.'
                        );
                    }
                    const clauseHasIssueOrPR = cl.spans.some(s => Boolean(parseGitHubIssueOrPRUrl(s.href)));
                    if (!clauseHasIssueOrPR && !hasSharedLeadingIssueOrPR) {
                        throw new Error(
                            `Explicit credit clause ${JSON.stringify(vStream.slice(cl.start, cl.end).trim())} in v${version} ` +
                            'is missing its own associated clickable GitHub issue or PR link.'
                        );
                    }
                }
            }
        }
        for (const link of audit.links) {
            if (link.href && !itemAnchors.some(a => a.href === link.href)) {
                throw new Error(
                    `Link destination ${link.href} missing from rendered change item in Sparkle HTML for v${version}.`
                );
            }
            assertIssueLinkMatchesLabel(link.text, link.href);
        }
    }
}

function verifyReleaseNotesParity(notesMarkdown, stagedChangelog, version) {
    const fromGitHub = collectNormalizedSemantics(notesMarkdown);
    const extracted = extractReleaseNotes(stagedChangelog, version);
    const fromSparkle = collectNormalizedSemantics(extracted.markdown);
    // B29-12, B30-23, B31-10 & B31-23: Verify extracted standalone links, handles, AND full
    // non-heading retained content units (inlines, fences, code blocks, HTML blocks) against BOTH
    // the resolved kept tokens AND the independent original-section pass!
    const fromOriginalSection = collectNormalizedSemantics(extracted.markdown, extracted.originalKeptTokens);
    const fromIndependentOriginal = collectNormalizedSemantics(extracted.markdown, extracted.independentTokens);
    if (fromGitHub.html !== fromSparkle.html) {
        throw new Error(
            `GitHub and Sparkle release notes diverged for v${version}:\n` +
            `GitHub links=${JSON.stringify(fromGitHub.links)} Sparkle links=${JSON.stringify(fromSparkle.links)}`
        );
    }
    if (JSON.stringify(fromGitHub.links) !== JSON.stringify(fromOriginalSection.links)) {
        throw new Error(
            `Extracted release notes lost or altered resolved changelog links for v${version}:\n` +
            `extracted=${JSON.stringify(fromGitHub.links)} original=${JSON.stringify(fromOriginalSection.links)}`
        );
    }
    if (JSON.stringify(fromGitHub.links) !== JSON.stringify(fromIndependentOriginal.links)) {
        throw new Error(
            `Extracted release notes omitted visible link(s) from original changelog section for v${version}:\n` +
            `extracted=${JSON.stringify(fromGitHub.links)} section=${JSON.stringify(fromIndependentOriginal.links)}`
        );
    }
    if (JSON.stringify(fromGitHub.handles) !== JSON.stringify(fromIndependentOriginal.handles)) {
        throw new Error(
            `Extracted release notes omitted visible attribution handle(s) from original changelog section for v${version}:\n` +
            `extracted=${JSON.stringify(fromGitHub.handles)} section=${JSON.stringify(fromIndependentOriginal.handles)}`
        );
    }
    if (JSON.stringify(fromGitHub.contentUnits) !== JSON.stringify(fromIndependentOriginal.contentUnits)) {
        throw new Error(
            `Extracted release notes diverged from retained user-facing source content for v${version}:\n` +
            `extracted=${JSON.stringify(fromGitHub.contentUnits)} section=${JSON.stringify(fromIndependentOriginal.contentUnits)}`
        );
    }
    const sparkleHtml = renderReleaseNotes(stagedChangelog, version);
    validateClickableCreditAnchors(fromGitHub, sparkleHtml, version);
    validateClickableCreditAnchors(fromSparkle, sparkleHtml, version);
    const renderedHrefs = extractHtmlLinkHrefs(sparkleHtml);
    for (const entry of fromOriginalSection.links) {
        if (entry.href && !renderedHrefs.has(entry.href)) {
            throw new Error(`Link destination ${entry.href} missing from rendered Sparkle HTML for v${version}`);
        }
    }
    const sparkleVisibleText = decodeHtmlEntities(sparkleHtml.replace(/<[^>]+>/g, ''));
    for (const handle of fromGitHub.handles) {
        if (!sparkleHtml.includes(handle) && !anchorTextContainsExactHandle(sparkleVisibleText, handle)) {
            throw new Error(`Attribution handle ${handle} missing from rendered Sparkle HTML for v${version}`);
        }
    }
    return { sparkleHtml, links: fromGitHub.links, handles: fromGitHub.handles };
}

/// Validates an already-published GitHub release body against the ENTIRE frozen release notes
/// (including any leading screenshot or illustration in the frozen notes): compares first against
/// the full remote body, then against remote suffixes obtained by stripping ONLY additional
/// allowed leading celebration artwork blocks (B9-16, B10-09, B12-21, B14-08, B16-09).
function verifyPublishedReleaseBody(publishedBody, frozenNotesMarkdown, version) {
    const rawPublished = String(publishedBody || '');
    if (!rawPublished.trim()) {
        throw new Error(`Published GitHub release body for v${version} is empty; refusing to mark GitHub channel complete.`);
    }
    const frozenNormalized = String(frozenNotesMarkdown || '').replace(/\r\n/g, '\n');
    const expected = collectNormalizedSemantics(frozenNormalized);
    // B28-17: Evaluate EVERY artwork-stripped candidate directly from the FULL document's parsed
    // token stream so reference definitions before the artwork still win identically to GitHub's render!
    const candidates = listAllowedArtworkCandidates(rawPublished);
    let lastError = null;
    for (const candidateObj of candidates) {
        const candidate = candidateObj.text;
        const actual = collectNormalizedSemantics(candidate, candidateObj.tokens);
        const actualHrefs = new Set(actual.links.map((l) => l.href));
        let errMsg = null;
        for (const entry of expected.links) {
            if (entry.href && !actualHrefs.has(entry.href)) {
                errMsg = `Published GitHub release body for v${version} is missing required link ${entry.href}; manual review required.`;
                break;
            }
        }
        if (!errMsg) {
            const actualHandles = new Set(actual.handles);
            for (const handle of expected.handles) {
                if (!actualHandles.has(handle) && !candidate.includes(handle)) {
                    errMsg = `Published GitHub release body for v${version} is missing required attribution ${handle}; manual review required.`;
                    break;
                }
            }
        }
        if (!errMsg && actual.blocks.length !== expected.blocks.length) {
            errMsg =
                `Published GitHub release body for v${version} has ${actual.blocks.length} structural token(s) instead of frozen ${expected.blocks.length}; manual review required.`;
        }
        if (!errMsg) {
            for (let idx = 0; idx < expected.blocks.length; idx++) {
                if (actual.blocks[idx] !== expected.blocks[idx]) {
                    errMsg =
                        `Published GitHub release body for v${version} diverged structurally at token #${idx + 1} ` +
                        `(expected ${expected.blocks[idx].slice(0, 80)}, got ${actual.blocks[idx].slice(0, 80)}); manual review required.`;
                    break;
                }
            }
        }
        if (!errMsg) {
            return true;
        }
        lastError = errMsg;
    }
    throw new Error(lastError || `Published GitHub release body for v${version} does not match frozen release notes; manual review required.`);
}

module.exports = {
    extractReleaseNotes,
    extractUnreleasedAndBump,
    renderReleaseNotes,
    verifyReleaseNotesParity,
    verifyPublishedReleaseBody,
};

if (require.main === module) {
    const args = process.argv.slice(2);
    try {
        if (args[0] === '--extract-unreleased') {
            const [, changelogPath, newVersion, dateStr, outChangelogPath] = args;
            if (!changelogPath || !newVersion || !dateStr || !outChangelogPath) {
                throw new Error('Usage: render-release-notes.cjs --extract-unreleased <CHANGELOG.md> <version> <YYYY-MM-DD> <outChangelog>');
            }
            const changelog = fs.readFileSync(changelogPath, 'utf8');
            const { notesMarkdown, updatedChangelog } = extractUnreleasedAndBump(changelog, newVersion, dateStr);
            fs.writeFileSync(outChangelogPath, updatedChangelog, 'utf8');
            process.stdout.write(notesMarkdown + '\n');
        } else if (args[0] === '--verify-parity') {
            const [, notesPath, stagedChangelogPath, version] = args;
            if (!notesPath || !stagedChangelogPath || !version) {
                throw new Error('Usage: render-release-notes.cjs --verify-parity <notes.md> <stagedChangelog.md> <version>');
            }
            const notesMarkdown = fs.readFileSync(notesPath, 'utf8');
            const stagedChangelog = fs.readFileSync(stagedChangelogPath, 'utf8');
            verifyReleaseNotesParity(notesMarkdown, stagedChangelog, version);
        } else if (args[0] === '--verify-published-body') {
            const [, publishedBodyPath, frozenNotesPath, version] = args;
            if (!publishedBodyPath || !frozenNotesPath || !version) {
                throw new Error('Usage: render-release-notes.cjs --verify-published-body <publishedBody.md> <frozenNotes.md> <version>');
            }
            const publishedBody = fs.readFileSync(publishedBodyPath, 'utf8');
            const frozenNotes = fs.readFileSync(frozenNotesPath, 'utf8');
            verifyPublishedReleaseBody(publishedBody, frozenNotes, version);
        } else {
            const [file, version] = args;
            process.stdout.write(renderReleaseNotes(fs.readFileSync(file, 'utf8'), version));
        }
    } catch (err) {
        console.error(`❌ Error: ${err && err.message ? err.message : String(err)}`);
        process.exit(1);
    }
}
