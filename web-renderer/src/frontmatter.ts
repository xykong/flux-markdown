import * as jsyaml from 'js-yaml';

const MAX_YAML_DEPTH = 16;
const MAX_YAML_NODES = 2000;
const MAX_YAML_HTML_CHARS = 256 * 1024;
const MAX_FALLBACK_YAML_CHARS = 64 * 1024;
export const MAX_EXPORT_FRONTMATTER_YAML_CHARS = 4 * 1024 * 1024;

export interface FrontMatterRenderResult {
    html: string;
    truncated: boolean;
}

export function escapeHtml(text: string): string {
    const map: Record<string, string> = {
        '&': '&amp;',
        '<': '&lt;',
        '>': '&gt;',
        '"': '&quot;',
        "'": '&#039;',
    };
    return text.replace(/[&<>"']/g, (char) => map[char]);
}

/**
 * Extracts YAML frontmatter delimited by exact standalone `---` lines (with optional trailing
 * horizontal whitespace and `\r\n`, `\r`, or `\n`). Never splits thematic breaks (`----`),
 * trailing text (`---foo`), or indented markers (W15-24).
 */
export function extractFrontMatter(text: string): { yaml: string | null; body: string; closingLine?: number } {
    const openMatch = /^---[ \t]*(?:\r\n|\r|\n)/.exec(text);
    if (!openMatch) {
        return { yaml: null, body: text };
    }
    let pos = openMatch[0].length;
    const len = text.length;
    let lineNumber = 1; // Line 1 is the opening `---`.
    while (pos < len) {
        lineNumber++;
        let lineEnd = pos;
        while (lineEnd < len && text[lineEnd] !== '\n' && text[lineEnd] !== '\r') {
            lineEnd++;
        }
        let nextPos = lineEnd;
        if (lineEnd < len) {
            nextPos = (text[lineEnd] === '\r' && text[lineEnd + 1] === '\n') ? lineEnd + 2 : lineEnd + 1;
        }
        const rawLine = text.slice(pos, lineEnd);
        if (/^---[ \t]*$/.test(rawLine)) {
            const rawYaml = text.slice(openMatch[0].length, pos).replace(/(?:\r\n|\r|\n)$/, '');
            const yaml = /\S/.test(rawYaml) ? rawYaml : '';
            const body = text.slice(nextPos).replace(/^(?:[ \t]*(?:\r\n|\r|\n))+/, '');
            return { yaml, body, closingLine: lineNumber };
        }
        pos = nextPos;
    }
    return { yaml: null, body: text };
}

class YamlRenderBudgetExceeded extends Error {}

interface RenderBudget {
    nodes: number;
    chars: number;
    ancestors: Set<object>;
}

function yamlValueToHtml(value: unknown, depth: number, budget: RenderBudget): string {
    budget.nodes++;
    if (budget.nodes > MAX_YAML_NODES || depth > MAX_YAML_DEPTH) {
        throw new YamlRenderBudgetExceeded();
    }
    if (value === null || value === undefined) return '';
    if (value instanceof Date) {
        const text = escapeHtml(value.toISOString().slice(0, 10));
        budget.chars += text.length;
        if (budget.chars > MAX_YAML_HTML_CHARS) throw new YamlRenderBudgetExceeded();
        return text;
    }
    if (typeof value === 'object') {
        const obj = value as object;
        if (budget.ancestors.has(obj)) {
            throw new YamlRenderBudgetExceeded();
        }
        budget.ancestors.add(obj);
        try {
            if (Array.isArray(value)) {
                budget.chars += 9; // <ul></ul>
                if (budget.chars > MAX_YAML_HTML_CHARS) throw new YamlRenderBudgetExceeded();
                const parts: string[] = [];
                for (let i = 0; i < value.length; i++) {
                    budget.chars += 9; // <li></li>
                    if (budget.chars > MAX_YAML_HTML_CHARS) throw new YamlRenderBudgetExceeded();
                    parts.push(`<li>${yamlValueToHtml(value[i], depth + 1, budget)}</li>`);
                }
                return `<ul>${parts.join('')}</ul>`;
            }
            return yamlObjectToTable(value as Record<string, unknown>, depth + 1, budget);
        } finally {
            budget.ancestors.delete(obj);
        }
    }
    const escaped = escapeHtml(String(value));
    budget.chars += escaped.length;
    if (budget.chars > MAX_YAML_HTML_CHARS) throw new YamlRenderBudgetExceeded();
    return escaped;
}

function yamlObjectToTable(obj: Record<string, unknown>, depth: number, budget: RenderBudget): string {
    budget.chars += 53; // <table class="yaml-frontmatter"><tbody></tbody></table>
    if (budget.chars > MAX_YAML_HTML_CHARS) throw new YamlRenderBudgetExceeded();
    const parts: string[] = [];
    for (const [k, v] of Object.entries(obj)) {
        const keyHtml = escapeHtml(k);
        budget.chars += keyHtml.length + 28;
        if (budget.chars > MAX_YAML_HTML_CHARS) throw new YamlRenderBudgetExceeded();
        const valHtml = yamlValueToHtml(v, depth, budget);
        parts.push(`<tr><th>${keyHtml}</th><td>${valHtml}</td></tr>`);
    }
    return `<table class="yaml-frontmatter"><tbody>${parts.join('')}</tbody></table>`;
}

function boundedYamlFallback(yamlStr: string): FrontMatterRenderResult {
    const truncated = yamlStr.length > MAX_FALLBACK_YAML_CHARS;
    let cut = MAX_FALLBACK_YAML_CHARS;
    // F-13: Never split a UTF-16 surrogate pair at the preview truncation boundary.
    if (truncated && cut > 0 && cut < yamlStr.length) {
        const hi = yamlStr.charCodeAt(cut - 1);
        const lo = yamlStr.charCodeAt(cut);
        if (hi >= 0xd800 && hi <= 0xdbff && lo >= 0xdc00 && lo <= 0xdfff) {
            cut -= 1;
        }
    }
    const previewYaml = truncated
        ? yamlStr.slice(0, cut) + '\n…'
        : yamlStr;
    const preAttrs = truncated ? 'class="hljs" data-frontmatter-truncated="true"' : 'class="hljs"';
    return {
        html: `<pre ${preAttrs}><code class="language-yaml">${escapeHtml(previewYaml)}</code></pre>`,
        truncated,
    };
}

interface RuntimeYamlType {
    tag?: string;
    resolve: (data: string) => boolean;
    construct: (data: string) => unknown;
}

const DISPLAY_JSON_SCHEMA = (() => {
    const schemaAny = jsyaml.JSON_SCHEMA as unknown as {
        compiledImplicit?: RuntimeYamlType[];
        compiledExplicit?: jsyaml.Type[];
    };
    const implicit = schemaAny.compiledImplicit;
    const baseInt = implicit?.find(t => t.tag === 'tag:yaml.org,2002:int');
    const baseFloat = implicit?.find(t => t.tag === 'tag:yaml.org,2002:float');
    if (!implicit || !baseInt) {
        return jsyaml.JSON_SCHEMA;
    }
    // Preserve exact decimal digits for integers outside JS IEEE-754 safe integer precision
    // so long order/tracking IDs are never silently rounded in preview or HTML export (W17-01).
    const preserveUnsafeInt = new jsyaml.Type('tag:yaml.org,2002:int', {
        kind: 'scalar',
        resolve: (data: string) => baseInt.resolve(data),
        construct: (data: string) => {
            const num = baseInt.construct(data);
            return typeof num === 'number' && Number.isSafeInteger(num) ? num : data;
        },
    });
    // Preserve exact YAML float lexemes so high-precision decimals, financial amounts, and
    // subnormal/extreme exponents never silently round, overflow, or underflow to 0 (W29-09).
    const preserveExactFloat = baseFloat
        ? new jsyaml.Type('tag:yaml.org,2002:float', {
            kind: 'scalar',
            resolve: (data: string) => baseFloat.resolve(data),
            construct: (data: string) => data,
        })
        : null;
    const replacedImplicit = implicit.map(t => {
        if (t.tag === 'tag:yaml.org,2002:int') return preserveUnsafeInt;
        if (preserveExactFloat && t.tag === 'tag:yaml.org,2002:float') return preserveExactFloat;
        return t as unknown as jsyaml.Type;
    });
    return new jsyaml.Schema({
        implicit: replacedImplicit,
        explicit: schemaAny.compiledExplicit ?? [],
    });
})();

export function renderFrontMatterHtmlDetailed(yamlStr: string): FrontMatterRenderResult {
    try {
        // Normalize CR-only and CRLF line breaks to LF for js-yaml parsing while keeping original
        // body slices untouched for source offsets (W15-24).
        const normalizedYaml = yamlStr.replace(/\r\n|\r/g, '\n');
        // Use DISPLAY_JSON_SCHEMA (JSON_SCHEMA with unsafe-integer lexeme preservation) so ISO
        // timestamps keep their exact calendar day/offset AND long numeric IDs never round (W17-01).
        const parsed = jsyaml.load(normalizedYaml, { schema: DISPLAY_JSON_SCHEMA });
        if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) {
            return boundedYamlFallback(yamlStr);
        }
        const budget: RenderBudget = { nodes: 0, chars: 0, ancestors: new Set<object>([parsed as object]) };
        return {
            html: yamlObjectToTable(parsed as Record<string, unknown>, 0, budget),
            truncated: false,
        };
    } catch {
        return boundedYamlFallback(yamlStr);
    }
}

export function renderFrontMatterHtml(yamlStr: string): string {
    return renderFrontMatterHtmlDetailed(yamlStr).html;
}
