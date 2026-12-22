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

function isUserFacingInline(inlineToken) {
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
        } else if (t.type === 'paragraph_open' && t.map) {
            const para = secLines.slice(t.map[0], t.map[1]).join('\n').trim();
            if (para && !PLACEHOLDERS.has(para)) {
                flushSubheading();
                keptBlocks.push(para);
            }
        }
    }

    const rawJoined = keptBlocks.join('\n\n').replace(/\n{3,}/g, '\n\n').trim();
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

function collectNormalizedSemantics(markdownText) {
    const tokens = mdSafe.parse(markdownText, {});
    const items = [];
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
                    links.push(`${activeText.trim()}|${activeHref}`);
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

    for (let i = 0; i < tokens.length; i++) {
        const t = tokens[i];
        if (t.type === 'inline') {
            walkInline(t);
            const rendered = mdSafe.renderer.renderInline(t.children || [], mdSafe.options, {});
            items.push(rendered.replace(/\s+/g, ' ').trim());
        }
    }
    return {
        items,
        links: links.sort(),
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
    for (const entry of fromGitHub.links) {
        const sep = entry.indexOf('|');
        const href = entry.slice(sep + 1);
        if (href && !sparkleHtml.includes(href)) {
            throw new Error(`Link destination ${href} missing from rendered Sparkle HTML for v${version}`);
        }
    }
    for (const handle of fromGitHub.handles) {
        if (!sparkleHtml.includes(handle)) {
            throw new Error(`Attribution handle ${handle} missing from rendered Sparkle HTML for v${version}`);
        }
    }
    return { sparkleHtml, links: fromGitHub.links, handles: fromGitHub.handles };
}

module.exports = {
    extractReleaseNotes,
    extractUnreleasedAndBump,
    renderReleaseNotes,
    verifyReleaseNotesParity,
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
        } else {
            const [file, version] = args;
            process.stdout.write(renderReleaseNotes(fs.readFileSync(file, 'utf8'), version));
        }
    } catch (err) {
        console.error(`❌ Error: ${err && err.message ? err.message : String(err)}`);
        process.exit(1);
    }
}
