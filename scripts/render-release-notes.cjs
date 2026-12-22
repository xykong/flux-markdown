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

function isUserFacingInline(inlineToken) {
    // Reject empty/whitespace-only list items that have no visible user-facing content (B9-13).
    if (!hasVisibleInlineContent(inlineToken)) return false;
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
            const safeLabel = label.replace(/([\\\]])/g, '\\$1');
            const safeHref = '<' + String(def.href || '').replace(/[\r\n<>]/g, (c) => encodeURIComponent(c)) + '>';
            if (def.title) {
                const safeTitle = String(def.title).replace(/\\/g, '\\\\').replace(/"/g, '\\"');
                return `[${safeLabel}]: ${safeHref} "${safeTitle}"`;
            }
            return `[${safeLabel}]: ${safeHref}`;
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
    let pendingSubheading = null;
    let userItemCount = 0;

    function flushSubheading() {
        if (pendingSubheading !== null) {
            keptBlocks.push(pendingSubheading);
            pendingSubheading = null;
        }
    }

    for (let i = 0; i < secTokens.length; i++) {
        const t = secTokens[i];
        if (t.level !== 0) continue;
        if (t.type === 'html_block') {
            const rawBlock = t.content.trim();
            if (/^<!--[\s\S]*-->$/.test(rawBlock)) continue;
            flushSubheading();
            keptBlocks.push(rawBlock);
            continue;
        }
        if (t.type === 'bullet_list_open' || t.type === 'ordered_list_open') {
            let depth = 0;
            let j = i;
            const listItems = [];
            while (j < secTokens.length) {
                const cur = secTokens[j];
                if (cur.type === 'bullet_list_open' || cur.type === 'ordered_list_open') depth++;
                if (cur.type === 'bullet_list_close' || cur.type === 'ordered_list_close') {
                    depth--;
                    if (depth === 0) break;
                }
                if (cur.type === 'list_item_open' && depth === 1 && cur.map) {
                    // Locate the first inline token directly belonging to this list item (before nested lists/close).
                    let firstInline = null;
                    for (let k = j + 1; k < secTokens.length; k++) {
                        const probe = secTokens[k];
                        if (probe.type === 'list_item_close' && probe.level === cur.level) break;
                        if (probe.type === 'bullet_list_open' || probe.type === 'ordered_list_open') break;
                        if (probe.type === 'inline') {
                            firstInline = probe;
                            break;
                        }
                    }
                    if (isUserFacingInline(firstInline)) {
                        userItemCount++;
                        listItems.push(secLines.slice(cur.map[0], cur.map[1]).join('\n').trimEnd());
                    }
                }
                j++;
            }
            if (listItems.length > 0) {
                flushSubheading();
                keptBlocks.push(listItems.join('\n'));
            }
            i = j;
            continue;
        }
        if (t.type === 'heading_open' && t.map) {
            pendingSubheading = secLines.slice(t.map[0], t.map[1]).join('\n').trimEnd();
        } else if ((t.type === 'fence' || t.type === 'code_block') && t.map) {
            const codeBlock = secLines.slice(t.map[0], t.map[1]).join('\n').trimEnd();
            if (codeBlock) {
                flushSubheading();
                keptBlocks.push(codeBlock);
            }
        } else if (t.type === 'paragraph_open' && t.map) {
            const para = secLines.slice(t.map[0], t.map[1]).join('\n').trim();
            if (para && !PLACEHOLDERS.has(para)) {
                flushSubheading();
                keptBlocks.push(para);
            }
        }
    }

    // B12-36: Join extracted blocks with a single blank line without running a global newline collapse
    // that would corrupt interior blank lines inside fenced or indented code blocks.
    const rawJoined = keptBlocks
        .map((blk) => blk.replace(/^\n+/, '').replace(/\n+$/, ''))
        .filter(Boolean)
        .join('\n\n')
        .trim();
    const markdown = rawJoined ? appendReferencedDefinitions(rawJoined, mergedReferences) : '';
    return { markdown, userItemCount };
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
    return String(raw || '')
        .replace(/&amp;/g, '&')
        .replace(/&quot;/g, '"')
        .replace(/&#39;|&apos;/g, "'")
        .replace(/&lt;/g, '<')
        .replace(/&gt;/g, '>');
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
        } else if (c.type === 'softbreak' || c.type === 'hardbreak') {
            continue;
        } else if (c.type === 'text' && !(c.content || '').trim()) {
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
    if (/^<!--[\s\S]*-->$/.test(trimmed)) return true;
    if (/^(?:<\s*(?:p|div|figure|center)\b[^>]*>\s*)?<\s*img\b[^>]*>(?:\s*<\/\s*(?:p|div|figure|center)\s*>)?$/i.test(trimmed)) {
        return true;
    }
    return false;
}

function collectNormalizedSemantics(markdownText) {
    const tokens = mdSafe.parse(markdownText, {});
    const items = [];
    const blocks = [];
    const links = [];
    const handles = new Set();

    function walkInline(inlineTok) {
        if (!inlineTok || !Array.isArray(inlineTok.children)) return;
        let activeHref = null;
        let activeText = '';
        for (const c of inlineTok.children) {
            if (c.type === 'link_open') {
                activeHref = c.attrGet('href') || '';
                activeText = '';
            } else if (c.type === 'link_close') {
                if (activeHref !== null) {
                    // Store structured { text, href } pairs so `|` in link text or `&` in query
                    // parameters never corrupt link verification (B9-14).
                    links.push({ text: activeText.trim(), href: activeHref });
                }
                activeHref = null;
                activeText = '';
            } else if (c.type === 'text' || c.type === 'code_inline') {
                if (activeHref !== null) activeText += c.content;
                const found = c.content.match(/@[A-Za-z0-9][A-Za-z0-9-]*/g) || [];
                for (const h of found) handles.add(h);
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

    for (let i = 0; i < tokens.length; i++) {
        const t = tokens[i];
        if (t.type === 'inline') {
            walkInline(t);
            const normalized = renderInlinePreservingCodeWhitespace(t.children || []);
            items.push(normalized);
            if (!isPureArtworkInline(t) && normalized) {
                blocks.push(`inline:${normalized}`);
            }
        } else if (t.type === 'fence') {
            // Preserve fenced command/code blocks with language info & exact content (B10-09).
            const info = (t.info || '').trim();
            const content = String(t.content || '').replace(/\r\n/g, '\n').replace(/\n+$/, '');
            blocks.push(`fence:${info}:${content}`);
        } else if (t.type === 'code_block') {
            const content = String(t.content || '').replace(/\r\n/g, '\n').replace(/\n+$/, '');
            blocks.push(`code_block:${content}`);
        } else if (t.type === 'html_block') {
            if (!isPureArtworkHtmlBlock(t.content)) {
                blocks.push(`html:${String(t.content || '').trim()}`);
            }
        }
    }
    links.sort((a, b) => (a.href === b.href ? a.text.localeCompare(b.text) : a.href.localeCompare(b.href)));
    return {
        items,
        blocks,
        links,
        handles: [...handles].sort(),
        html: mdSafe.render(markdownText),
    };
}

function verifyReleaseNotesParity(notesMarkdown, stagedChangelog, version) {
    const fromGitHub = collectNormalizedSemantics(notesMarkdown);
    const extracted = extractReleaseNotes(stagedChangelog, version);
    const fromSparkle = collectNormalizedSemantics(extracted.markdown);
    if (fromGitHub.html !== fromSparkle.html) {
        throw new Error(
            `GitHub and Sparkle release notes diverged for v${version}:\n` +
            `GitHub links=${JSON.stringify(fromGitHub.links)} Sparkle links=${JSON.stringify(fromSparkle.links)}`
        );
    }
    const sparkleHtml = renderReleaseNotes(stagedChangelog, version);
    const renderedHrefs = extractHtmlLinkHrefs(sparkleHtml);
    for (const entry of fromGitHub.links) {
        if (entry.href && !renderedHrefs.has(entry.href)) {
            throw new Error(`Link destination ${entry.href} missing from rendered Sparkle HTML for v${version}`);
        }
    }
    for (const handle of fromGitHub.handles) {
        if (!sparkleHtml.includes(handle)) {
            throw new Error(`Attribution handle ${handle} missing from rendered Sparkle HTML for v${version}`);
        }
    }
    return { sparkleHtml, links: fromGitHub.links, handles: fromGitHub.handles };
}

/// Validates an already-published GitHub release body against frozen notes: allows approved
/// celebration artwork while comparing ordered rendered blocks including fenced/indented code
/// blocks and exact multiplicity (B9-16, B10-09).
function verifyPublishedReleaseBody(publishedBody, frozenNotesMarkdown, version) {
    const trimmed = String(publishedBody || '').trim();
    if (!trimmed) {
        throw new Error(`Published GitHub release body for v${version} is empty; refusing to mark GitHub channel complete.`);
    }
    const expected = collectNormalizedSemantics(frozenNotesMarkdown);
    const actual = collectNormalizedSemantics(trimmed);
    const actualHrefs = new Set(actual.links.map((l) => l.href));
    for (const entry of expected.links) {
        if (entry.href && !actualHrefs.has(entry.href)) {
            throw new Error(`Published GitHub release body for v${version} is missing required link ${entry.href}; manual review required.`);
        }
    }
    const actualHandles = new Set(actual.handles);
    for (const handle of expected.handles) {
        if (!actualHandles.has(handle) && !trimmed.includes(handle)) {
            throw new Error(`Published GitHub release body for v${version} is missing required attribution ${handle}; manual review required.`);
        }
    }
    // B12-21: After stripping ONLY pure artwork blocks (already excluded by collectNormalizedSemantics),
    // require the complete remaining ordered block sequence — including exact multiplicity — to match
    // the frozen release notes so duplicate bullets or extra ordinary prose are always rejected!
    if (actual.blocks.length !== expected.blocks.length) {
        throw new Error(
            `Published GitHub release body for v${version} has ${actual.blocks.length} non-artwork block(s) instead of frozen ${expected.blocks.length}; manual review required.`
        );
    }
    for (let idx = 0; idx < expected.blocks.length; idx++) {
        if (actual.blocks[idx] !== expected.blocks[idx]) {
            throw new Error(
                `Published GitHub release body for v${version} diverged at non-artwork block #${idx + 1} ` +
                `(expected ${expected.blocks[idx].slice(0, 80)}, got ${actual.blocks[idx].slice(0, 80)}); manual review required.`
            );
        }
    }
    return true;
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
