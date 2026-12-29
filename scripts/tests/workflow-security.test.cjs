const assert = require('node:assert/strict');
const { execFileSync } = require('node:child_process');
const fs = require('node:fs');
const path = require('node:path');
const test = require('node:test');

const root = path.resolve(__dirname, '../..');
const workflowDir = path.join(root, '.github/workflows');

// Zero-dependency YAML 1.2 subset parser covering all GitHub Actions workflow constructs
// (mappings, sequences, nested inline flow arrays/objects, quoted/unquoted scalars,
// block scalars | / > with chomping indicators, and comments) so CI and local tests
// never depend on PyYAML or external packages.
function stripYamlComment(line) {
  let inSingle = false;
  let inDouble = false;
  for (let i = 0; i < line.length; i++) {
    const ch = line[i];
    if (inSingle) {
      if (ch === "'") {
        if (line[i + 1] === "'") { i++; continue; }
        inSingle = false;
      }
      continue;
    }
    if (inDouble) {
      if (ch === '\\') { i++; continue; }
      if (ch === '"') inDouble = false;
      continue;
    }
    if (ch === "'") { inSingle = true; continue; }
    if (ch === '"') { inDouble = true; continue; }
    if (ch === '#' && (i === 0 || line[i - 1] === ' ' || line[i - 1] === '\t')) {
      return line.slice(0, i).trimEnd();
    }
  }
  return line.trimEnd();
}

function splitFlowItems(inner) {
  const items = [];
  let cur = '';
  let depth = 0;
  let inSingle = false;
  let inDouble = false;
  for (let i = 0; i < inner.length; i++) {
    const ch = inner[i];
    if (inSingle) {
      cur += ch;
      if (ch === "'") {
        if (inner[i + 1] === "'") { cur += inner[++i]; continue; }
        inSingle = false;
      }
      continue;
    }
    if (inDouble) {
      cur += ch;
      if (ch === '\\' && i + 1 < inner.length) { cur += inner[++i]; continue; }
      if (ch === '"') inDouble = false;
      continue;
    }
    if (ch === "'") { inSingle = true; cur += ch; continue; }
    if (ch === '"') { inDouble = true; cur += ch; continue; }
    if (ch === '[' || ch === '{') { depth++; cur += ch; continue; }
    if (ch === ']' || ch === '}') { depth--; cur += ch; continue; }
    if (ch === ',' && depth === 0) {
      items.push(cur.trim());
      cur = '';
      continue;
    }
    cur += ch;
  }
  if (cur.trim() !== '') items.push(cur.trim());
  return items;
}

function findUnquotedColon(str) {
  let inSingle = false;
  let inDouble = false;
  let depth = 0;
  for (let i = 0; i < str.length; i++) {
    const ch = str[i];
    if (inSingle) {
      if (ch === "'") {
        if (str[i + 1] === "'") { i++; continue; }
        inSingle = false;
      }
      continue;
    }
    if (inDouble) {
      if (ch === '\\') { i++; continue; }
      if (ch === '"') inDouble = false;
      continue;
    }
    if (ch === "'") { inSingle = true; continue; }
    if (ch === '"') { inDouble = true; continue; }
    if (ch === '[' || ch === '{') { depth++; continue; }
    if (ch === ']' || ch === '}') { depth--; continue; }
    if (ch === ':' && depth === 0 && (i + 1 === str.length || str[i + 1] === ' ' || str[i + 1] === '\t')) {
      return i;
    }
  }
  return -1;
}

function parseScalar(raw) {
  const s = raw.trim();
  if (s === '' || s === 'null' || s === '~') return null;
  if (s === 'true') return true;
  if (s === 'false') return false;
  if (/^-?\d+$/.test(s)) return Number.parseInt(s, 10);
  if (/^-?\d+\.\d+$/.test(s)) return Number.parseFloat(s);
  if (s.startsWith("'") && s.endsWith("'") && s.length >= 2) {
    return s.slice(1, -1).replace(/''/g, "'");
  }
  if (s.startsWith('"') && s.endsWith('"') && s.length >= 2) {
    return JSON.parse(s);
  }
  if (s.startsWith('[') && s.endsWith(']')) {
    const inner = s.slice(1, -1).trim();
    return inner === '' ? [] : splitFlowItems(inner).map(parseScalar);
  }
  if (s.startsWith('{') && s.endsWith('}')) {
    const inner = s.slice(1, -1).trim();
    const obj = {};
    if (inner === '') return obj;
    for (const part of splitFlowItems(inner)) {
      const idx = findUnquotedColon(part);
      if (idx === -1) throw new Error(`Invalid flow mapping entry: ${part}`);
      const k = String(parseScalar(part.slice(0, idx)));
      const v = parseScalar(part.slice(idx + 1));
      obj[k] = v;
    }
    return obj;
  }
  // B27-03: YAML 1.1/1.2 forbids unquoted ': ' (colon + space/tab) or trailing ':' inside plain
  // scalars because they introduce a nested mapping in strict YAML parsers (including GitHub Actions).
  if (/(?::[ \t]|:$)/.test(s)) {
    throw new Error(`Invalid unquoted YAML plain scalar containing ': ' or trailing ':': ${s}`);
  }
  return s;
}

function parseYamlDocument(text) {
  const rawLines = text.replace(/\r\n/g, '\n').split('\n');
  const n = rawLines.length;

  function nextNonEmpty(start) {
    let i = start;
    while (i < n) {
      const stripped = stripYamlComment(rawLines[i]);
      if (stripped.trim() !== '') return i;
      i++;
    }
    return n;
  }

  function indentOf(line) {
    let c = 0;
    while (c < line.length && line[c] === ' ') c++;
    return c;
  }

  function parseBlockScalar(header, parentIndent, startIdx) {
    const folded = header.startsWith('>');
    const chomp = header.includes('-') ? 'strip' : header.includes('+') ? 'keep' : 'clip';
    const collected = [];
    let blockIndent = null;
    let i = startIdx;
    while (i < n) {
      const raw = rawLines[i];
      if (raw.trim() === '') {
        collected.push('');
        i++;
        continue;
      }
      const ind = indentOf(raw);
      if (blockIndent === null) {
        if (ind <= parentIndent) break;
        blockIndent = ind;
      } else if (ind < blockIndent) {
        break;
      }
      collected.push(raw.slice(blockIndent));
      i++;
    }
    let trailingEmpty = 0;
    while (collected.length > 0 && collected[collected.length - 1] === '') {
      collected.pop();
      trailingEmpty++;
    }
    let out = folded ? collected.join(' ') : collected.join('\n');
    if (chomp === 'clip' && (collected.length > 0 || trailingEmpty > 0)) out += '\n';
    if (chomp === 'keep') out += '\n'.repeat(trailingEmpty + (collected.length > 0 ? 1 : 0));
    return { value: out, next: i };
  }

  function parseNode(startIdx, minIndent) {
    const idx = nextNonEmpty(startIdx);
    if (idx >= n) return { value: null, next: n };
    const line = stripYamlComment(rawLines[idx]);
    const ind = indentOf(line);
    if (ind < minIndent) return { value: null, next: idx };
    const trimmed = line.slice(ind);
    if (trimmed === '-' || trimmed.startsWith('- ')) {
      return parseSequence(idx, ind);
    }
    if (findUnquotedColon(trimmed) !== -1) {
      return parseMapping(idx, ind);
    }
    return { value: parseScalar(trimmed), next: idx + 1 };
  }

  function parseSequence(startIdx, seqIndent) {
    const arr = [];
    let i = startIdx;
    while (i < n) {
      i = nextNonEmpty(i);
      if (i >= n) break;
      const line = stripYamlComment(rawLines[i]);
      const ind = indentOf(line);
      if (ind < seqIndent) break;
      if (ind > seqIndent) throw new Error(`Unexpected sequence indent at line ${i + 1}: ${rawLines[i]}`);
      const trimmed = line.slice(ind);
      if (trimmed !== '-' && !trimmed.startsWith('- ')) break;
      const rest = trimmed.length > 1 ? trimmed.slice(2).trimStart() : '';
      if (rest === '') {
        const child = parseNode(i + 1, seqIndent + 1);
        arr.push(child.value);
        i = child.next;
        continue;
      }
      const colonIdx = findUnquotedColon(rest);
      if (colonIdx !== -1) {
        const itemIndent = ind + 2;
        const obj = {};
        const key = String(parseScalar(rest.slice(0, colonIdx)));
        const valRaw = rest.slice(colonIdx + 1).trim();
        if (valRaw === '|' || valRaw === '|-' || valRaw === '|+' || valRaw === '>' || valRaw === '>-' || valRaw === '>+') {
          const blk = parseBlockScalar(valRaw, itemIndent, i + 1);
          obj[key] = blk.value;
          i = blk.next;
        } else if (valRaw === '') {
          const nxt = nextNonEmpty(i + 1);
          if (nxt < n && indentOf(stripYamlComment(rawLines[nxt])) > itemIndent) {
            const child = parseNode(nxt, itemIndent + 1);
            obj[key] = child.value;
            i = child.next;
          } else {
            obj[key] = null;
            i = i + 1;
          }
        } else {
          obj[key] = parseScalar(valRaw);
          i = i + 1;
        }
        // Parse any sibling mapping entries belonging to the same sequence element
        const nextIdx = nextNonEmpty(i);
        if (nextIdx < n && indentOf(stripYamlComment(rawLines[nextIdx])) === itemIndent) {
          const more = parseMapping(nextIdx, itemIndent);
          Object.assign(obj, more.value);
          i = more.next;
        }
        arr.push(obj);
      } else if (rest === '|' || rest === '|-' || rest === '|+' || rest === '>' || rest === '>-' || rest === '>+') {
        const blk = parseBlockScalar(rest, seqIndent, i + 1);
        arr.push(blk.value);
        i = blk.next;
      } else {
        arr.push(parseScalar(rest));
        i++;
      }
    }
    return { value: arr, next: i };
  }

  function parseMapping(startIdx, mapIndent) {
    const obj = {};
    let i = startIdx;
    while (i < n) {
      i = nextNonEmpty(i);
      if (i >= n) break;
      const line = stripYamlComment(rawLines[i]);
      const ind = indentOf(line);
      if (ind < mapIndent) break;
      if (ind > mapIndent) throw new Error(`Unexpected mapping indent at line ${i + 1}: ${rawLines[i]}`);
      const trimmed = line.slice(ind);
      if (trimmed === '-' || trimmed.startsWith('- ')) break;
      const colonIdx = findUnquotedColon(trimmed);
      if (colonIdx === -1) throw new Error(`Expected key: value at line ${i + 1}: ${rawLines[i]}`);
      const rawKey = trimmed.slice(0, colonIdx).trim();
      const key = rawKey === 'on' ? 'on' : String(parseScalar(rawKey));
      const valRaw = trimmed.slice(colonIdx + 1).trim();
      if (valRaw === '|' || valRaw === '|-' || valRaw === '|+' || valRaw === '>' || valRaw === '>-' || valRaw === '>+') {
        const blk = parseBlockScalar(valRaw, mapIndent, i + 1);
        obj[key] = blk.value;
        i = blk.next;
      } else if (valRaw === '') {
        const nxt = nextNonEmpty(i + 1);
        if (nxt < n) {
          const nxtLine = stripYamlComment(rawLines[nxt]);
          const nxtInd = indentOf(nxtLine);
          const nxtTrim = nxtLine.slice(nxtInd);
          if (nxtInd > mapIndent || (nxtInd === mapIndent && (nxtTrim === '-' || nxtTrim.startsWith('- ')))) {
            const child = parseNode(nxt, nxtInd);
            obj[key] = child.value;
            i = child.next;
            continue;
          }
        }
        obj[key] = null;
        i++;
      } else {
        obj[key] = parseScalar(valRaw);
        i++;
      }
    }
    return { value: obj, next: i };
  }

  return parseNode(0, 0).value;
}

function parseWorkflowYaml(name) {
  const filePath = path.join(workflowDir, name);
  return parseYamlDocument(fs.readFileSync(filePath, 'utf8'));
}

function getTriggerNames(doc) {
  const on = doc.on;
  if (typeof on === 'string') return [on];
  if (Array.isArray(on)) return on.map(String);
  if (on && typeof on === 'object') return Object.keys(on);
  return [];
}

function collectUses(node, out = []) {
  if (!node || typeof node !== 'object') return out;
  if (Array.isArray(node)) {
    for (const item of node) collectUses(item, out);
    return out;
  }
  if (typeof node.uses === 'string') out.push(node.uses);
  for (const value of Object.values(node)) collectUses(value, out);
  return out;
}

function containsSecretRef(node) {
  if (typeof node === 'string') return /\bsecrets\.[A-Za-z0-9_]+/.test(node);
  if (Array.isArray(node)) return node.some(containsSecretRef);
  if (node && typeof node === 'object') return Object.values(node).some(containsSecretRef);
  return false;
}

test('fork PR CI is read-only and does not consume secrets (structural YAML)', () => {
  const ci = parseWorkflowYaml('ci.yml');
  const triggers = getTriggerNames(ci);
  assert.ok(triggers.includes('pull_request'));
  assert.ok(!triggers.includes('pull_request_target'));
  assert.deepEqual(ci.permissions, { contents: 'read' });
  assert.equal(containsSecretRef(ci), false);
});

test('secret-backed issue classification is isolated from PR workflows and serialized per issue', () => {
  const classifier = parseWorkflowYaml('classify-issues.yml');
  const triggers = getTriggerNames(classifier);
  assert.deepEqual(triggers, ['issues']);
  assert.equal(containsSecretRef(classifier), true);
  assert.ok(classifier.concurrency?.group?.includes('github.event.issue.number'));
  assert.equal(classifier.concurrency?.['cancel-in-progress'], false);
});

test('merged PR labeling uses trusted base workflow without secrets, checkout, or run steps', () => {
  const labeling = parseWorkflowYaml('label-merged-pr.yml');
  assert.deepEqual(getTriggerNames(labeling), ['pull_request_target']);
  // B13-47: Assert complete minimal permission map (no unused pull-requests: read).
  assert.deepEqual(labeling.permissions, { issues: 'write' });
  assert.equal(containsSecretRef(labeling), false);
  const steps = Object.values(labeling.jobs).flatMap((j) => j.steps || []);
  for (const step of steps) {
    assert.equal(step.run, undefined, 'label-merged-pr must not run shell steps');
    assert.ok(!String(step.uses || '').startsWith('actions/checkout@'), 'label-merged-pr must not checkout untrusted PR code');
  }
  const job = labeling.jobs['mark-pending-release-on-merge'];
  assert.match(String(job.if || ''), /base\.ref\s*==\s*github\.event\.repository\.default_branch/);
});

test('no workflow structurally mixes pull_request trigger with secret references', () => {
  for (const name of fs.readdirSync(workflowDir).filter((f) => f.endsWith('.yml') || f.endsWith('.yaml'))) {
    const doc = parseWorkflowYaml(name);
    const triggers = getTriggerNames(doc);
    const hasPR = triggers.includes('pull_request');
    const hasSecrets = containsSecretRef(doc);
    assert.equal(hasPR && hasSecrets, false, `${name} mixes pull_request trigger and secrets`);
  }
});

test('secret-backed notifications only check out trusted default branch', () => {
  for (const name of ['feishu-notify.yml', 'feishu-upstream-watch.yml']) {
    const doc = parseWorkflowYaml(name);
    const checkoutSteps = Object.values(doc.jobs)
      .flatMap((j) => j.steps || [])
      .filter((s) => String(s.uses || '').startsWith('actions/checkout@'));
    assert.ok(checkoutSteps.length > 0, `${name} should check out trusted default branch`);
    for (const step of checkoutSteps) {
      assert.equal(step.with?.ref, '${{ github.event.repository.default_branch }}');
      assert.equal(step.with?.['persist-credentials'], false);
    }
  }
});

test('all GitHub Actions workflow uses fields (including inline maps) are pinned to 40-hex SHAs', () => {
  for (const name of fs.readdirSync(workflowDir).filter((f) => f.endsWith('.yml') || f.endsWith('.yaml'))) {
    const doc = parseWorkflowYaml(name);
    const usesList = collectUses(doc);
    assert.ok(usesList.length > 0, `${name} expected at least one uses entry`);
    for (const ref of usesList) {
      assert.match(ref, /@[0-9a-f]{40}$/, `${name} has unpinned action reference: ${ref}`);
    }
  }
});

test('merged PR labeler behavior: restricts release branch, strips code/comments/quotes, rejects negations', async () => {
  const labeling = parseWorkflowYaml('label-merged-pr.yml');
  const script = labeling.jobs['mark-pending-release-on-merge'].steps[0].with.script;
  const AsyncFunction = Object.getPrototypeOf(async function () {}).constructor;
  const runScript = new AsyncFunction('github', 'context', 'core', script);

  const runWithBody = async (body, { merged = true, baseRef = 'master', defaultBranch = 'master' } = {}) => {
    const labeled = [];
    const failed = [];
    const github = {
      rest: {
        issues: {
          get: async ({ issue_number }) => ({ data: { number: issue_number, labels: [] } }),
          addLabels: async ({ issue_number, labels }) => { labeled.push([issue_number, labels]); },
        },
      },
    };
    const context = {
      repo: { owner: 'xykong', repo: 'flux-markdown' },
      payload: {
        repository: { default_branch: defaultBranch },
        pull_request: { number: 500, merged, base: { ref: baseRef }, body },
      },
    };
    const core = { setFailed: (msg) => failed.push(msg) };
    await runScript(github, context, core);
    return { labeled, failed };
  };

  // Positive cases + code/comment/blockquote/negation exclusions
  const body = [
    'Fix #12, Fixed #13, Closed #14, Resolved #15, Refs #16, Fix #12',
    'This text prefixes #99 and suffixes #100',
    'Does not fix #81 and will not close #82 and cannot resolve #83',
    "Doesn't fix #84; won't close #85",
    '```md\nFix #77\n```',
    '~~~text\nCloses #76\n~~~',
    '<!-- Resolves #78 -->',
    'Inline example `Fix #79` should not trigger.',
    '> Quoted Fix #80 should not trigger.',
  ].join('\n');

  const res = await runWithBody(body);
  assert.deepEqual(res.failed, []);
  assert.deepEqual(res.labeled.map(([n]) => n), [12, 13, 14, 15, 16]);

  // Merge into non-release branch must label nothing
  const nonRelease = await runWithBody('Fix #12', { baseRef: 'feature/experimental', defaultBranch: 'master' });
  assert.deepEqual(nonRelease.labeled, []);

  // P3-16: CRLF fenced code blocks (~~~ and longer closing fences) must NOT swallow real issue refs after the fence!
  const crlfRes = await runWithBody('~~~js\r\nFix #123\r\n~~~\r\nFix #456\r\n```md\r\nCloses #789\r\n````\r\nResolves #457\r\n');
  assert.deepEqual(crlfRes.failed, []);
  assert.deepEqual(crlfRes.labeled.map(([n]) => n), [456, 457]);
});

test('issue classifier behavior: re-reads live labels, paginates repo labels, and blocks lifecycle labels in all fields', async () => {
  const classifier = parseWorkflowYaml('classify-issues.yml');
  const script = classifier.jobs['classify-issue'].steps[0].with.script;
  const AsyncFunction = Object.getPrototypeOf(async function () {}).constructor;
  const runScript = new AsyncFunction('github', 'context', 'core', 'fetch', 'process', script);

  // Case 1: Intervening maintainer added 'enhancement' while AI was responding; AI suggests type='bug',
  // component='renderer', and forbidden lifecycle labels ('done', 'pending-release') in every field.
  // Repo has >100 labels requiring pagination.
  let addedLabels = null;
  let paginated = false;
  const github = {
    rest: {
      issues: {
        get: async () => ({
          data: { labels: [{ name: 'enhancement' }] }, // live label added after event fired
        }),
        listLabelsForRepo: () => {},
        addLabels: async ({ labels }) => { addedLabels = labels; },
      },
    },
    paginate: async () => {
      paginated = true;
      return [
        ...Array.from({ length: 105 }, (_, i) => ({ name: `other-${i}` })),
        { name: 'bug' },
        { name: 'enhancement' },
        { name: 'renderer' },
        { name: 'done' },
        { name: 'pending-release' },
        { name: 'platform: macOS Tahoe' },
      ];
    },
  };
  const context = {
    repo: { owner: 'xykong', repo: 'flux-markdown' },
    payload: { issue: { number: 42, labels: [] } }, // stale event snapshot had no labels!
  };
  const fakeFetch = async () => ({
    ok: true,
    json: async () => ({
      output: [{
        content: [{
          text: JSON.stringify({
            type: 'bug',
            components: ['renderer', 'done', 'pending-release'],
            platforms: ['platform: macOS Tahoe', 'done'],
          }),
        }],
      }],
    }),
  });
  const fakeProcess = {
    env: {
      AZURE_OPENAI_ENDPOINT: 'https://example.invalid/responses',
      AZURE_OPENAI_API_KEY: 'test-key',
      ISSUE_TITLE: 'Renderer issue on Tahoe',
      ISSUE_BODY: 'macOS 26',
    },
  };

  await runScript(github, context, {}, fakeFetch, fakeProcess);
  assert.equal(paginated, true, 'classifier must paginate all repository labels');
  assert.deepEqual(addedLabels, ['renderer', 'platform: macOS Tahoe'], 'must skip conflicting type and forbid lifecycle labels');

  // Case 2: AI tries to set type='done' when no type exists -> blocked
  addedLabels = null;
  github.rest.issues.get = async () => ({
    data: { title: 'Renderer issue on Tahoe', body: 'macOS 26', labels: [] },
  });
  const fakeFetchDone = async () => ({
    ok: true,
    json: async () => ({
      output: [{ content: [{ text: JSON.stringify({ type: 'done', components: ['pending-release'], platforms: [] }) }] }],
    }),
  });
  await runScript(github, context, {}, fakeFetchDone, fakeProcess);
  assert.equal(addedLabels, null, 'lifecycle labels must never be added');

  // Case 3 (P2-10): Slow 'opened' event classifies stale pre-edit content as 'bug' after user rewrote issue
  // as a feature request; stale event must skip applying 'bug' so the subsequent 'edited' event applies 'feature-request'.
  const liveIssueState = {
    title: 'Add Mermaid zoom button',
    body: 'Please add a zoom toolbar button for diagrams.',
    labels: [],
  };
  const liveGithub = {
    rest: {
      issues: {
        get: async () => ({ data: structuredClone(liveIssueState) }),
        listLabelsForRepo: () => {},
        addLabels: async ({ labels }) => {
          for (const l of labels) liveIssueState.labels.push({ name: l });
        },
      },
    },
    paginate: async () => [
      { name: 'bug' },
      { name: 'feature-request' },
      { name: 'renderer' },
    ],
  };

  // Event 1 (stale pre-edit 'opened' snapshot) yields 'bug', but live issue has already been edited!
  const staleOpenedProcess = {
    env: {
      AZURE_OPENAI_ENDPOINT: 'https://example.invalid/responses',
      AZURE_OPENAI_API_KEY: 'test-key',
      ISSUE_TITLE: 'Broken diagram crash',
      ISSUE_BODY: 'It crashes on open.',
    },
  };
  const fakeFetchBug = async () => ({
    ok: true,
    json: async () => ({
      output: [{ content: [{ text: JSON.stringify({ type: 'bug', components: ['renderer'], platforms: [] }) }] }],
    }),
  });
  await runScript(liveGithub, context, {}, fakeFetchBug, staleOpenedProcess);
  assert.deepEqual(
    liveIssueState.labels.map(l => l.name),
    [],
    'Superseded pre-edit opened classification must NOT apply stale bug label'
  );

  // Event 2 (matching 'edited' snapshot) yields 'feature-request' and applies cleanly!
  const editedProcess = {
    env: {
      AZURE_OPENAI_ENDPOINT: 'https://example.invalid/responses',
      AZURE_OPENAI_API_KEY: 'test-key',
      ISSUE_TITLE: 'Add Mermaid zoom button',
      ISSUE_BODY: 'Please add a zoom toolbar button for diagrams.',
    },
  };
  const fakeFetchFeature = async () => ({
    ok: true,
    json: async () => ({
      output: [{ content: [{ text: JSON.stringify({ type: 'feature-request', components: ['renderer'], platforms: [] }) }] }],
    }),
  });
  await runScript(liveGithub, context, {}, fakeFetchFeature, editedProcess);
  assert.deepEqual(
    liveIssueState.labels.map(l => l.name),
    ['feature-request', 'renderer'],
    'Edited event matching live content must apply feature-request cleanly'
  );

  // Case 4 (P2-15): Real Responses API payload starting with a `reasoning` item (no `content`) followed by
  // a completed `message` item with `output_text` MUST be parsed and applied cleanly, while refusal/incomplete fail closed!
  const reasoningState = { title: 'Crash on math', body: 'Repro', labels: [] };
  const reasoningGithub = {
    rest: {
      issues: {
        get: async () => ({ data: structuredClone(reasoningState) }),
        listLabelsForRepo: () => {},
        addLabels: async ({ labels }) => {
          for (const l of labels) reasoningState.labels.push({ name: l });
        },
      },
    },
    paginate: async () => [{ name: 'bug' }, { name: 'renderer' }],
  };
  const reasoningProcess = {
    env: {
      AZURE_OPENAI_ENDPOINT: 'https://example.invalid/responses',
      AZURE_OPENAI_API_KEY: 'test-key',
      ISSUE_TITLE: 'Crash on math',
      ISSUE_BODY: 'Repro',
    },
  };
  const fakeFetchReasoning = async () => ({
    ok: true,
    json: async () => ({
      status: 'completed',
      output: [
        { id: 'rs_1', type: 'reasoning', summary: [{ type: 'summary_text', text: 'Analyzing crash' }] },
        {
          id: 'msg_1',
          type: 'message',
          role: 'assistant',
          status: 'completed',
          content: [{ type: 'output_text', text: JSON.stringify({ type: 'bug', components: ['renderer'], platforms: [] }) }],
        },
      ],
    }),
  });
  await runScript(reasoningGithub, context, {}, fakeFetchReasoning, reasoningProcess);
  assert.deepEqual(reasoningState.labels.map(l => l.name), ['bug', 'renderer'], 'Leading reasoning item must not break Responses parsing');

  // Case 5 (P3-15): Issue edited DURING repository label pagination MUST be caught by the final live-issue check!
  const raceState = {
    title: 'Crash on open',
    body: 'App crashes',
    labels: [],
  };
  const raceGithub = {
    rest: {
      issues: {
        get: async () => ({ data: structuredClone(raceState) }),
        listLabelsForRepo: () => {},
        addLabels: async ({ labels }) => {
          for (const l of labels) raceState.labels.push({ name: l });
        },
      },
    },
    paginate: async () => {
      // Simulate user editing the issue from bug -> feature request while labels are paginating!
      raceState.title = 'Feature: add dark theme toggle';
      raceState.body = 'Please add a dark theme toggle.';
      return [{ name: 'bug' }, { name: 'feature-request' }, { name: 'renderer' }];
    },
  };
  const raceProcess = {
    env: {
      AZURE_OPENAI_ENDPOINT: 'https://example.invalid/responses',
      AZURE_OPENAI_API_KEY: 'test-key',
      ISSUE_TITLE: 'Crash on open',
      ISSUE_BODY: 'App crashes',
    },
  };
  await runScript(raceGithub, context, {}, fakeFetchBug, raceProcess);
  assert.deepEqual(
    raceState.labels.map(l => l.name),
    [],
    'Issue edit occurring during label pagination must prevent stale bug label from being applied'
  );
});

test('feishu-upstream-watch workflow verifies exact-key pending & committed cache readback with no restore-keys (P2-12)', () => {
  const wf = parseWorkflowYaml('feishu-upstream-watch.yml');
  const steps = wf.jobs.watch.steps;
  const verifyPending = steps.find(s => s.id === 'verify-pending-save');
  const confirmPending = steps.find(s => s.id === 'confirm-pending-save');
  const deliver = steps.find(s => s.id === 'deliver');
  const verifyCommitted = steps.find(s => s.id === 'verify-committed-save');

  assert.ok(verifyPending, 'must have exact-key verify-pending-save restore step');
  assert.equal(verifyPending.with['restore-keys'], undefined, 'verify-pending-save must NOT use restore-keys');
  assert.match(String(verifyPending.with.key), /-pending$/);
  assert.ok(confirmPending, 'must have confirm-pending-save step');
  assert.match(String(deliver.if || ''), /steps\.confirm-pending-save\.outcome\s*==\s*'success'/);
  assert.ok(verifyCommitted, 'must have exact-key verify-committed-save restore step');
  assert.equal(verifyCommitted.with['restore-keys'], undefined, 'verify-committed-save must NOT use restore-keys');
  assert.match(String(verifyCommitted.with.key), /-committed$/);
});

test('B5-20: label-merged-pr ignores 4-space indented code and fences inside HTML comments', async () => {
  const wf = parseWorkflowYaml('label-merged-pr.yml');
  const step = wf.jobs['mark-pending-release-on-merge'].steps[0];
  const script = step.with.script;
  const AsyncFunction = Object.getPrototypeOf(async function () {}).constructor;
  const runScript = new AsyncFunction('github', 'context', 'core', script);

  const labeled = [];
  const github = {
    rest: {
      issues: {
        get: async ({ issue_number }) => ({ data: { number: issue_number, labels: [] } }),
        addLabels: async ({ issue_number, labels }) => { labeled.push({ issue_number, labels }); },
      },
    },
  };
  const context = {
    repo: { owner: 'xykong', repo: 'flux-markdown' },
    payload: {
      repository: { default_branch: 'master' },
      pull_request: {
        number: 200,
        merged: true,
        base: { ref: 'master' },
        body: '    Fixes #51\r\n\r\n<!--\r\n~~~\r\n-->\r\nFixes #52\r\n',
      },
    },
  };
  await runScript(github, context, { setFailed: (m) => { throw new Error(m); } });
  assert.deepEqual(labeled, [{ issue_number: 52, labels: ['pending-release'] }]);
});

test('B5-21: classify-issues joins split output_text parts without newlines and fails closed on mixed refusal', async () => {
  const wf = parseWorkflowYaml('classify-issues.yml');
  const step = wf.jobs['classify-issue'].steps[0];
  const script = step.with.script;
  const AsyncFunction = Object.getPrototypeOf(async function () {}).constructor;
  const runScript = new AsyncFunction('github', 'context', 'core', 'fetch', 'process', script);

  const makeEnv = (title, body) => ({
    env: {
      AZURE_OPENAI_ENDPOINT: 'https://example.invalid/responses',
      AZURE_OPENAI_API_KEY: 'key',
      ISSUE_TITLE: title,
      ISSUE_BODY: body,
    },
  });
  const context = { repo: { owner: 'xykong', repo: 'flux-markdown' }, payload: { issue: { number: 301 } } };

  // 1. Split JSON token ("bu" + "g") across output_text parts joins cleanly without inserting \n!
  const splitLabels = [];
  const splitGithub = {
    rest: {
      issues: {
        get: async () => ({ data: { title: 'Crash', body: 'Repro', labels: [] } }),
        listLabelsForRepo: () => {},
        addLabels: async ({ labels }) => { splitLabels.push(...labels); },
      },
    },
    paginate: async () => [{ name: 'bug' }, { name: 'renderer' }],
  };
  const splitFetch = async () => ({
    ok: true,
    json: async () => ({
      status: 'completed',
      output: [{
        type: 'message',
        role: 'assistant',
        status: 'completed',
        content: [
          { type: 'output_text', text: '{"type":"bu' },
          { type: 'output_text', text: 'g","components":["renderer"],"platforms":[]}' },
        ],
      }],
    }),
  });
  await runScript(splitGithub, context, {}, splitFetch, makeEnv('Crash', 'Repro'));
  assert.deepEqual(splitLabels, ['bug', 'renderer']);

  // 2. Mixed refusal + output_text fails closed and applies ZERO labels!
  const refusalLabels = [];
  const refusalGithub = {
    rest: {
      issues: {
        get: async () => ({ data: { title: 'Crash', body: 'Repro', labels: [] } }),
        listLabelsForRepo: () => {},
        addLabels: async ({ labels }) => { refusalLabels.push(...labels); },
      },
    },
    paginate: async () => [{ name: 'bug' }],
  };
  const refusalFetch = async () => ({
    ok: true,
    json: async () => ({
      status: 'completed',
      output: [{
        type: 'message',
        role: 'assistant',
        status: 'completed',
        content: [
          { type: 'refusal', refusal: 'policy refusal' },
          { type: 'output_text', text: '{"type":"bug","components":[],"platforms":[]}' },
        ],
      }],
    }),
  });
  await runScript(refusalGithub, context, {}, refusalFetch, makeEnv('Crash', 'Repro'));
  assert.deepEqual(refusalLabels, [], 'Mixed refusal + output_text must fail closed with zero labels');
});

test('B7-22: label-merged-pr excludes lazy blockquotes, >=5-space list code, HTML blocks/attrs, link titles, ref-defs, and cross-paragraph matches', async () => {
  const wf = parseWorkflowYaml('label-merged-pr.yml');
  const script = wf.jobs['mark-pending-release-on-merge'].steps[0].with.script;
  const AsyncFunction = Object.getPrototypeOf(async function () {}).constructor;
  const runScript = new AsyncFunction('github', 'context', 'core', script);

  const runBody = async (body) => {
    const labeled = [];
    const github = {
      rest: {
        issues: {
          get: async ({ issue_number }) => ({ data: { number: issue_number, labels: [] } }),
          addLabels: async ({ issue_number, labels }) => { labeled.push([issue_number, labels]); },
        },
      },
    };
    const context = {
      repo: { owner: 'xykong', repo: 'flux-markdown' },
      payload: {
        repository: { default_branch: 'master' },
        pull_request: { number: 600, merged: true, base: { ref: 'master' }, body },
      },
    };
    await runScript(github, context, { setFailed: (m) => { throw new Error(m); } });
    return labeled.map(([n]) => n);
  };

  // Lazy blockquote continuation (#53 excluded, #54 included)
  assert.deepEqual(await runBody('> Example\nFixes #53\n\nFixes #54'), [54]);
  // List marker with >=5 spaces -> indented code block inside list item (#63 excluded)
  assert.deepEqual(await runBody('-     Fixes #63\n-   Fixes #64'), [64]);
  // HTML blocks (<pre>, <details>, <div>) excluded
  assert.deepEqual(await runBody('<pre>\nFixes #51\n</pre>\n\n<div>\nFixes #52\n</div>\n\nFixes #55'), [55]);
  // Link titles (double/single/paren quotes), reference definitions, images, and inline HTML attrs excluded
  assert.deepEqual(
    await runBody(
      '[manual](guide.md "Fixes #58")\n' +
      "[manual](guide.md 'Fixes #59')\n" +
      '[manual](guide.md (Fixes #60))\n' +
      '![Fixes #61](img.png "Fixes #62")\n' +
      '<a title="Fixes #65">doc</a>\n\n' +
      '[ref]: guide.md "Fixes #66"\n\n' +
      'Fixes\n\n#67\n\n' +
      'Fixes [#70](https://github.com/xykong/flux-markdown/issues/70) and Fixes <https://github.com/xykong/flux-markdown/issues/71>'
    ),
    [70, 71]
  );

  // B8-18: Emphasis / strikethrough around negation, keywords, or issue numbers must not flip labeling!
  assert.deepEqual(await runBody('Does **not** fix #42'), []);
  assert.deepEqual(await runBody('Does not fix #48'), []);
  assert.deepEqual(await runBody('**Fixes** #44'), [44]);
  assert.deepEqual(await runBody('Fixes **#43**'), [43]);
  assert.deepEqual(await runBody('Does __not__ fix #49\n\n_Closes_ #50 and Resolves __#51__ and foo_bar fixes #52'), [50, 51, 52]);

  // B9-33: Lazy paragraph continuation inside a list item preserves negation across lines,
  // while a blank line or sibling list item still starts a separate block.
  assert.deepEqual(await runBody('- Does not\nfix #42'), []);
  assert.deepEqual(await runBody('- Does not\n\nfix #42'), [42]);
  assert.deepEqual(await runBody('- Does not\n- fix #42'), [42]);
  assert.deepEqual(await runBody('- Regular item\nfixes #73'), [73]);

  // B9-34 & B29-14: Shortcut reference image alt text is stripped when its reference definition
  // exists, while a visible shortcut reference link labels local issue #14 ONLY when its destination
  // points to this repository's issue #14 (external URLs like example.org are excluded!).
  assert.deepEqual(await runBody('![Fixes #12]\n\n[Fixes #12]: image.png'), []);
  assert.deepEqual(await runBody('![Fixes #13][]\n\n[fixes #13]: image.png'), []);
  assert.deepEqual(await runBody('[Fixes #14]\n\n[fixes #14]: https://github.com/xykong/flux-markdown/issues/14'), [14]);
  assert.deepEqual(await runBody('[Fixes #14]\n\n[fixes #14]: https://example.org'), []);

  // B12-22: Multiline double-quoted, single-quoted, and parenthesized reference titles are metadata
  // and must NOT emit prose, while a real positive reference in the same PR body IS labeled.
  assert.deepEqual(
    await runBody(
      '[g1]: manual.md "Example\nFixes #42\ncontinued"\n\n' +
      "[g2]: manual.md 'Example\nFixes #43\ncontinued'\n\n" +
      '[g3]: manual.md (Example\nFixes #44\ncontinued)\n\n' +
      'Fixes #91'
    ),
    [91]
  );

  // B12-23: Clause-local negation with common intervening adverbs ("does not currently fix #42")
  // skips #42 while still labeling a later affirmative reference in the same sentence!
  assert.deepEqual(
    await runBody('This does not currently fix #42, but it resolves #92.'),
    [92]
  );
  assert.deepEqual(
    await runBody('Does not properly fix #45; still tracks #93.'),
    [93]
  );

  // B12-38: Undefined full/collapsed reference labels keep literal visible text (so #94 IS labeled),
  // whereas defined full reference labels suppress image/ref metadata.
  assert.deepEqual(await runBody('[context][Fixes #94]'), [94]);
  assert.deepEqual(await runBody('![alt][Fixes #95]'), [95]);
  assert.deepEqual(await runBody('![alt][defined-img]\n\n[defined-img]: img.png'), []);

  // B10-21: Defined shortcut reference links strip their brackets through visible-label extraction
  // so `Does [not] fix #42` preserves negation and `Fixes [#42]` extracts `#42`.
  assert.deepEqual(await runBody('Does [not] fix #42\n\n[not]: guide.md'), []);
  assert.deepEqual(await runBody('Fixes [#42]\n\n[#42]: https://github.com/xykong/flux-markdown/issues/42'), [42]);

  // B11-22: Intervening qualifiers (`not yet`, `not fully`, `no longer`) and inline `<code>...</code>`
  // elements must be suppressed while a subsequent independent affirmative clause still matches!
  assert.deepEqual(await runBody('This does not yet fix #42, but it fixes #44'), [44]);
  assert.deepEqual(await runBody('This does not fully resolve #45; however it fixes #46'), [46]);
  assert.deepEqual(await runBody('This no longer closes #47 and fixes #48'), [48]);
  assert.deepEqual(await runBody('For example, <code>Fixes #43</code>. Actually fixes #44.'), [44]);
  assert.deepEqual(await runBody('Example <CODE class="x">Closes #49</CODE> and resolves #50'), [50]);

  // B13-24: Inline HTML comment containing `]` inside link/image labels must NOT prematurely close
  // the label and expose hidden link titles or image alt text!
  assert.deepEqual(await runBody('See [guide<!-- ] -->](doc.md "Fixes #42") and Fixes #96.'), [96]);
  assert.deepEqual(await runBody('See ![Fixes #42<!-- ] -->](img.png "Closes #43") and resolves #97.'), [97]);

  // B13-25: Negated intent constructions ("not intended to", "does not aim to", "not meant to")
  // skip the negated reference while affirmative intent and later clauses still label!
  assert.deepEqual(await runBody('This change is not intended to fix #42, but it resolves #43.'), [43]);
  assert.deepEqual(await runBody('This patch does not aim to close #42; it fixes #98.'), [98]);
  assert.deepEqual(await runBody('This change is intended to fix #99.'), [99]);

  // B14-23: Carry negation across coordinated clauses (`neither ... nor`, `does not ... or fix`)
  // while still labeling a subsequent independent positive clause!
  assert.deepEqual(await runBody('This will neither fix #10 nor resolve #11.'), []);
  assert.deepEqual(await runBody('Does not fully address or fix #10.'), []);
  assert.deepEqual(await runBody('This will neither fix #10 nor resolve #11. Fixes #12.'), [12]);
  assert.deepEqual(await runBody('Does not address #10 or fix #11, but resolves #13.'), [13]);

  // B15-35: Full GitHub issue URL dot (`github.com`) must NOT break coordinated negation, while a
  // real sentence period after the full URL MUST still start a new affirmative clause!
  assert.deepEqual(await runBody('Does not fix #20 or resolve #30'), []);
  assert.deepEqual(await runBody('Does not fix https://github.com/xykong/flux-markdown/issues/20 or resolve #30'), []);
  assert.deepEqual(await runBody('Neither fixes https://github.com/xykong/flux-markdown/issues/20 nor resolves https://github.com/xykong/flux-markdown/issues/30'), []);
  assert.deepEqual(await runBody('Does not fix https://github.com/xykong/flux-markdown/issues/20. Fixes #30.'), [30]);

  // B15-50: Quoted ATX heading or closed fenced code block has NO open paragraph to lazily continue,
  // whereas an ordinary quoted paragraph still swallows lazy continuation and a blank line still ends it!
  assert.deepEqual(await runBody('> # Note\nFixes #32'), [32]);
  assert.deepEqual(await runBody('> ```\n> code\n> ```\nFixes #31'), [31]);
  assert.deepEqual(await runBody('> quoted paragraph line\nFixes #33'), []);
  assert.deepEqual(await runBody('> quoted paragraph line\n\nFixes #34'), [34]);

  // B17-22: Coordinated negated intent clauses with a repeated infinitive marker (`or to resolve`,
  // `nor to close`) must NOT label the negated reference, while a next-sentence affirmative still labels!
  assert.deepEqual(await runBody('This change is not meant to fix #10 or to resolve #11.'), []);
  assert.deepEqual(await runBody('This change is not meant to fix #10 or resolve #11.'), []);
  assert.deepEqual(await runBody('This patch does not intend to fix #10 or to fully resolve #11. Fixes #12.'), [12]);

  // B18-20: Carry negation across comma-separated parallel negative closing verbs while preserving
  // comma-separated affirmative clauses (`Does not fix #99, closes #46`), contrast conjunctions,
  // non-issue clauses, and sentence boundaries!
  assert.deepEqual(await runBody('This does not fix #10, resolve #11, or close #12.'), []);
  assert.deepEqual(await runBody('This neither fixes #10, resolves #11, nor closes #12.'), []);
  assert.deepEqual(await runBody('This does not fix #10, resolve #11, or close #12. Fixes #13.'), [13]);
  assert.deepEqual(await runBody('This does not fix #10, resolve #11, or close #12, but it fixes #14.'), [14]);
  assert.deepEqual(await runBody('This does not fix #10, yet resolves #15.'), [15]);
  assert.deepEqual(await runBody('This is not a bug, fixes #16.'), [16]);
  assert.deepEqual(await runBody('Does not fix #99, closes #46'), [46]);

  // B19-27: Coordinated negative lists WITHOUT an Oxford comma before final `or`/`nor` must
  // ALSO keep medial references negated while affirmative follow-up clauses remain labeled!
  assert.deepEqual(await runBody('This does not fix #10, resolve #11 or close #12.'), []);
  assert.deepEqual(await runBody('This neither fixes #10, resolves #11 nor closes #12.'), []);
  assert.deepEqual(await runBody('This does not fix #10, resolve #11, close #12 or track #13.'), []);
  assert.deepEqual(await runBody('This does not fix #10, resolve #11 or close #12. Fixes #14.'), [14]);
  assert.deepEqual(await runBody('This neither fixes #10, resolves #11 nor closes #12, but it fixes #15.'), [15]);

  // B20-25: Contracted modal/auxiliary negatives with curly & straight apostrophes plus expanded
  // forms (`couldn’t`, `couldn't`, `could not`, `wouldn’t`, `hasn't`) must suppress negated refs!
  assert.deepEqual(await runBody('This patch couldn’t fix #42. It fixes #43.'), [43]);
  assert.deepEqual(await runBody("This patch couldn't fix #42. It fixes #43."), [43]);
  assert.deepEqual(await runBody('This patch could not fix #42. It resolves #43.'), [43]);
  assert.deepEqual(await runBody('This change wouldn’t close #42; it fixes #43.'), [43]);
  assert.deepEqual(await runBody("This PR hasn't resolved #42, but it closes #43."), [43]);

  // B21-18: Affirmative paired additive clauses ("not only fixes #12 but also resolves #13") must
  // label BOTH issues, while genuine negatives and sentence-separated clauses stay distinct!
  assert.deepEqual(await runBody('This not only fixes #12 but also resolves #13.'), [12, 13]);
  assert.deepEqual(await runBody('This PR not only closes #12, it also fixes #13.'), [12, 13]);
  assert.deepEqual(await runBody('This does not fix #12. It also resolves #13.'), [13]);
  assert.deepEqual(await runBody('This does not only fix #12, wait no: does not fix #14 or resolve #15.'), []);
  assert.deepEqual(await runBody('Not only does this fix #21 but it also resolves #22.'), [21, 22]);

  // B23-51: Negated `plan`/`plans`/`planned`/`planning` clauses suppress the negated reference
  // while preserving sentence boundaries and affirmative plans!
  assert.deepEqual(await runBody('We do not plan to fix #42. This fixes #43.'), [43]);
  assert.deepEqual(await runBody('This PR does not plan to resolve #42 and is not planning to close #44. Fixes #45.'), [45]);
  assert.deepEqual(await runBody('This change was not planned to fix #42; it resolves #46.'), [46]);
  assert.deepEqual(await runBody('We plan to fix #47.'), [47]);
});

test('feishu-upstream-watch workflow records authoritative generation artifacts outside evictable cache (B10-22)', () => {
  const wf = parseWorkflowYaml('feishu-upstream-watch.yml');
  assert.equal(wf.permissions?.actions, 'read');
  const steps = wf.jobs.watch.steps;
  const recPending = steps.find(s => s.id === 'record-pending-generation');
  const deliver = steps.find(s => s.id === 'deliver');
  const recCommitted = steps.find(s => s.id === 'record-committed-generation');
  assert.ok(recPending, 'must record pending generation artifact before webhook delivery');
  assert.match(String(recPending.uses), /^actions\/upload-artifact@[0-9a-f]{40}$/);
  assert.match(String(deliver.if || ''), /steps\.record-pending-generation\.outcome\s*==\s*'success'/);
  assert.ok(recCommitted, 'must record committed generation artifact after committed cache verification');
  assert.match(String(recCommitted.uses), /^actions\/upload-artifact@[0-9a-f]{40}$/);
});

test('B27-03: every workflow YAML parses cleanly under strict YAML validation and unquoted ": " plain scalars are rejected', () => {
  // 1. Parser regression: unquoted `none: exact` fails; quoted counterpart passes!
  const invalidYaml = [
    'on:',
    '  workflow_dispatch:',
    '    inputs:',
    '      pending_id:',
    '        description: Required when resolve_pending != none: exact pending transition identifier',
    '        type: string',
  ].join('\n');
  assert.throws(
    () => parseYamlDocument(invalidYaml),
    /unquoted YAML plain scalar/i,
    'Custom YAML parser must reject unquoted plain scalar containing ": "'
  );
  const validYaml = invalidYaml.replace(
    'description: Required when resolve_pending != none: exact pending transition identifier',
    'description: "Required when resolve_pending != none: exact pending transition identifier"'
  );
  const parsedValid = parseYamlDocument(validYaml);
  assert.equal(
    parsedValid.on.workflow_dispatch.inputs.pending_id.description,
    'Required when resolve_pending != none: exact pending transition identifier'
  );

  // 2. Validate ALL shipping workflow files under BOTH our strict parser AND PyYAML (when available).
  const workflowFiles = fs.readdirSync(workflowDir).filter(f => f.endsWith('.yml') || f.endsWith('.yaml')).sort();
  assert.ok(workflowFiles.length >= 6, 'expected shipping workflow files');
  for (const name of workflowFiles) {
    const doc = parseWorkflowYaml(name);
    assert.ok(doc && typeof doc === 'object', `workflow ${name} must parse to an object`);
  }
  const pyCheck = execFileSync(
    '/usr/bin/python3',
    [
      '-B', '-c',
      [
        'import pathlib, sys',
        'try:',
        '    import yaml',
        'except ImportError:',
        '    print("NO_PYYAML")',
        '    raise SystemExit(0)',
        'for p in sorted(pathlib.Path(sys.argv[1]).glob("*.yml")):',
        '    doc = yaml.load(p.read_text(encoding="utf-8"), Loader=yaml.BaseLoader)',
        '    assert isinstance(doc, dict) and "jobs" in doc, f"invalid workflow {p.name}"',
        'print("PYYAML_OK")',
      ].join('\n'),
      workflowDir,
    ],
    { encoding: 'utf8', env: { ...process.env, PYTHONDONTWRITEBYTECODE: '1' } }
  ).trim();
  assert.ok(pyCheck === 'PYYAML_OK' || pyCheck === 'NO_PYYAML', `unexpected PyYAML probe result: ${pyCheck}`);
});

test('B27-25: label-merged-pr excludes matched GFM strikethrough spans while preserving unmatched literal tildes', async () => {
  const wf = parseWorkflowYaml('label-merged-pr.yml');
  const step = wf.jobs['mark-pending-release-on-merge'].steps[0];
  const AsyncFunction = Object.getPrototypeOf(async function () {}).constructor;
  const runScript = new AsyncFunction('github', 'context', 'core', step.with.script);

  const runBody = async (body) => {
    const labeled = [];
    const github = {
      rest: {
        issues: {
          get: async ({ issue_number }) => ({ data: { number: issue_number, labels: [] } }),
          addLabels: async ({ issue_number }) => { labeled.push(issue_number); },
        },
      },
    };
    const context = {
      repo: { owner: 'xykong', repo: 'flux-markdown' },
      payload: {
        repository: { default_branch: 'master' },
        pull_request: { number: 300, merged: true, base: { ref: 'master' }, body },
      },
    };
    await runScript(github, context, { info: () => {} });
    return labeled;
  };

  assert.deepEqual(await runBody('~~Fixes #27~~ Actually fixes #28.'), [28]);
  assert.deepEqual(await runBody('~Closes #29~ Resolves #30.'), [30]);
  assert.deepEqual(await runBody('~~Fixes #31 with `~~` inside~~ Fixes #32.'), [32]);
  assert.deepEqual(await runBody('Latency ~10ms. Fixes #33.'), [33]);
  assert.deepEqual(await runBody('~~unmatched prefix Fixes #34.'), [34]);
});

test('B28-25: classify-issues preserves manual removals and detects existing type case-insensitively', async () => {
  const wf = parseWorkflowYaml('classify-issues.yml');
  const script = wf.jobs['classify-issue'].steps[0].with.script;
  const AsyncFunction = Object.getPrototypeOf(async function () {}).constructor;
  const runScript = new AsyncFunction('github', 'context', 'core', 'fetch', 'process', script);

  const repoLabels = [
    { name: 'Bug' },
    { name: 'question' },
    { name: 'renderer' },
    { name: 'quicklook' },
  ];
  const makeFetch = (payload) => async () => ({
    ok: true,
    json: async () => ({
      status: 'completed',
      output: [{ type: 'message', role: 'assistant', status: 'completed', content: [{ type: 'output_text', text: JSON.stringify(payload) }] }],
    }),
  });
  const makeProc = (title, body) => ({
    env: {
      AZURE_OPENAI_API_KEY: 'test',
      AZURE_OPENAI_ENDPOINT: 'https://example.invalid/responses',
      ISSUE_TITLE: title,
      ISSUE_BODY: body,
    },
  });

  // 1. Maintainer removed `renderer` while model ran -> must NOT re-add `renderer`!
  const added1 = [];
  const gh1 = {
    paginate: async () => repoLabels,
    rest: {
      issues: {
        listLabelsForRepo: () => {},
        get: async () => ({ data: { title: 'T', body: 'B', labels: [{ name: 'question' }] } }),
        addLabels: async ({ labels }) => { added1.push(...labels); },
      },
    },
  };
  await runScript(
    gh1,
    { repo: { owner: 'xykong', repo: 'flux-markdown' }, payload: { issue: { number: 1, labels: [{ name: 'question' }, { name: 'renderer' }] } } },
    {},
    makeFetch({ type: 'question', components: ['renderer', 'quicklook'], platforms: [] }),
    makeProc('T', 'B')
  );
  assert.deepEqual(added1, ['quicklook'], 'Manually removed renderer must not be re-added while new component quicklook is added');

  // 2. Existing manual `Bug` label (capitalized) prevents adding `question` as a second type!
  const added2 = [];
  const gh2 = {
    paginate: async () => repoLabels,
    rest: {
      issues: {
        listLabelsForRepo: () => {},
        get: async () => ({ data: { title: 'T', body: 'B', labels: [{ name: 'Bug' }] } }),
        addLabels: async ({ labels }) => { added2.push(...labels); },
      },
    },
  };
  await runScript(
    gh2,
    { repo: { owner: 'xykong', repo: 'flux-markdown' }, payload: { issue: { number: 2, labels: [{ name: 'Bug' }] } } },
    {},
    makeFetch({ type: 'question', components: [], platforms: [] }),
    makeProc('T', 'B')
  );
  assert.deepEqual(added2, [], 'Existing capitalized Bug label must prevent adding a second type label');
});

test('B28-26: label-merged-pr excludes <del>/<s> spans and bare refs in negated series while keeping affirmative sentences', async () => {
  const wf = parseWorkflowYaml('label-merged-pr.yml');
  const script = wf.jobs['mark-pending-release-on-merge'].steps[0].with.script;
  const AsyncFunction = Object.getPrototypeOf(async function () {}).constructor;
  const runScript = new AsyncFunction('github', 'context', 'core', script);

  const runBody = async (body) => {
    const labeled = [];
    const github = {
      rest: {
        issues: {
          get: async ({ issue_number }) => ({ data: { number: issue_number, labels: [] } }),
          addLabels: async ({ issue_number }) => { labeled.push(issue_number); },
        },
      },
    };
    const context = {
      repo: { owner: 'xykong', repo: 'flux-markdown' },
      payload: {
        repository: { default_branch: 'master' },
        pull_request: { number: 301, merged: true, base: { ref: 'master' }, body },
      },
    };
    await runScript(github, context, { info: () => {} });
    return labeled;
  };

  assert.deepEqual(await runBody('Still open <del>Fixes #11</del> and <s>Closes #12</s>.'), []);
  assert.deepEqual(await runBody('Does not fix #25, #26 or resolve #27.'), []);
  assert.deepEqual(await runBody('Still open <del>Fixes #11</del>. Does not fix #25, #26 or resolve #27. Fixes #28.'), [28]);
});

test('B28-27 & B28-28: go/check.cjs rejects directory script URLs and case-folded HTML entities while keeping valid controls', () => {
  const fs = require('node:fs');
  const os = require('node:os');
  const path = require('node:path');
  const repoRoot = path.resolve(__dirname, '../..');
  const checkSrc = fs.readFileSync(path.join(repoRoot, 'go/check.cjs'), 'utf8');
  const redirectJs = fs.readFileSync(path.join(repoRoot, 'go/redirect.js'), 'utf8');
  const mod = { exports: {} };
  // Load check.cjs functions into an isolated module helper by appending exports
  const fn = new Function('require', 'module', 'exports', '__dirname', '__filename', checkSrc + '\nmodule.exports = { verifyRedirectPage, extractActiveLocalScripts, decodeHtmlAttributeEntities };');
  fn(require, mod, mod.exports, path.join(repoRoot, 'go'), path.join(repoRoot, 'go/check.cjs'));

  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'flux-b28-go-'));
  try {
    fs.writeFileSync(path.join(tmpDir, 'redirect.js'), redirectJs);
    const runHtml = (srcAttr) => {
      const p = path.join(tmpDir, 'index.html');
      fs.writeFileSync(p, `<!doctype html><script src="${srcAttr}"></script>\n`);
      return mod.exports.verifyRedirectPage(p);
    };

    // B28-27: Reject directory URLs `redirect.js/` and `redirect.js/.`, accept query `redirect.js?rev=2`!
    assert.throws(() => runHtml('redirect.js/'), /Directory|non-file/i);
    assert.throws(() => runHtml('redirect.js/.'), /Directory|non-file/i);
    assert.equal(runHtml('redirect.js?rev=2').length, 1);

    // B28-28: Case-sensitive HTML named entities (`&period;` works, `&PERIOD;` rejected; numeric works, double-encoded rejected)!
    assert.equal(runHtml('redirect&period;js').length, 1);
    assert.throws(() => runHtml('redirect&PERIOD;js'), /does not exist/i);
    assert.equal(runHtml('redirect&#46;js').length, 1);
    assert.throws(() => runHtml('redirect&amp;period;js'), /does not exist/i);

    // B29-16: Nonbreaking spaces (`&nbsp;` and literal U+00A0) are NOT stripped as URL whitespace!
    assert.throws(() => runHtml('&nbsp;redirect.js'), /does not exist/i);
    assert.throws(() => runHtml('\u00a0redirect.js'), /does not exist/i);
    assert.throws(() => runHtml('redirect.js&nbsp;'), /does not exist/i);
    assert.equal(runHtml('  redirect.js  ').length, 1);
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
});

test('B29-14 & B29-24: label-merged-pr ignores external/mismatched linked issue numbers and compares Done/pending labels case-insensitively', async () => {
  const wf = parseWorkflowYaml('label-merged-pr.yml');
  const scriptStep = wf.jobs['mark-pending-release-on-merge'].steps.find(s => s.with && s.with.script);
  assert.ok(scriptStep, 'label-merged-pr script step must exist');
  const AsyncFunction = Object.getPrototypeOf(async function () {}).constructor;
  const runScript = new AsyncFunction('github', 'context', 'core', scriptStep.with.script);

  async function runCase(body, issueLabelsByNum = {}) {
    const added = [];
    const failed = [];
    const github = {
      rest: {
        pulls: {
          get: async () => ({
            data: { number: 300, merged: true, state: 'closed', body },
          }),
        },
        issues: {
          get: async ({ issue_number }) => ({
            data: {
              number: issue_number,
              labels: (issueLabelsByNum[issue_number] || []).map(name => ({ name })),
            },
          }),
          addLabels: async ({ issue_number, labels }) => {
            added.push({ issue_number, labels });
          },
        },
      },
    };
    const context = {
      eventName: 'pull_request_target',
      repo: { owner: 'xykong', repo: 'flux-markdown' },
      payload: {
        repository: { default_branch: 'master' },
        pull_request: { number: 300, merged: true, base: { ref: 'master' }, body },
      },
    };
    const core = { setFailed: msg => failed.push(msg) };
    await runScript(github, context, core);
    assert.deepEqual(failed, [], `Unexpected failure: ${failed.join('; ')}`);
    return added;
  }

  // B29-14: External inline link, external reference link, external shortcut link, and mismatched local link must NOT label local issues!
  assert.deepEqual(
    await runCase('Fixes [#67](https://github.com/other/project/issues/67)'),
    [],
    'External inline link [#67] must not label local issue #67'
  );
  assert.deepEqual(
    await runCase('Fixes [#67][ext]\n\n[ext]: https://github.com/other/project/issues/67'),
    [],
    'External reference link [#67][ext] must not label local issue #67'
  );
  assert.deepEqual(
    await runCase('Fixes [#67]\n\n[#67]: https://github.com/other/project/issues/67'),
    [],
    'External shortcut link [#67] must not label local issue #67'
  );
  assert.deepEqual(
    await runCase('Fixes [#67](https://github.com/xykong/flux-markdown/issues/99)'),
    [],
    'Mismatched local link label #67 pointing to #99 must not label #67'
  );
  // Valid local inline, reference, and shortcut links MUST still label local issues!
  assert.deepEqual(
    (await runCase('Fixes [#67](https://github.com/xykong/flux-markdown/issues/67) and Closes [#68][loc]\n\n[loc]: https://github.com/xykong/flux-markdown/issues/68')).map(x => x.issue_number).sort((a, b) => a - b),
    [67, 68],
    'Verified local inline and reference links must still label their local issues'
  );

  // B29-24: Case-insensitive comparison for Done / pending-release labels!
  assert.deepEqual(
    await runCase('Fixes #12 and Fixes #13 and Fixes #14', {
      12: ['Done'],
      13: ['PENDING-RELEASE'],
      14: ['bug'],
    }),
    [{ issue_number: 14, labels: ['pending-release'] }],
    'Issues already carrying Done or PENDING-RELEASE (any case) must be skipped while #14 is labeled'
  );
});

test('B31-24: go/check.cjs rejects lookalike <script.disabled> elements', () => {
  const os = require('node:os');
  const repoRoot = path.resolve(__dirname, '../..');
  const checkSrc = fs.readFileSync(path.join(repoRoot, 'go/check.cjs'), 'utf8');
  const redirectJs = fs.readFileSync(path.join(repoRoot, 'go/redirect.js'), 'utf8');
  const mod = { exports: {} };
  const fn = new Function('require', 'module', 'exports', '__dirname', '__filename', checkSrc + '\nmodule.exports = { verifyRedirectPage };');
  fn(require, mod, mod.exports, path.join(repoRoot, 'go'), path.join(repoRoot, 'go/check.cjs'));

  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'flux-b31-go-'));
  try {
    fs.writeFileSync(path.join(tmpDir, 'redirect.js'), redirectJs);
    const badPath = path.join(tmpDir, 'bad.html');
    fs.writeFileSync(badPath, '<!doctype html><script.disabled defer src="redirect.js"></script.disabled>\n');
    assert.throws(() => mod.exports.verifyRedirectPage(badPath), /No active executable local <script/i);

    const okPath = path.join(tmpDir, 'ok.html');
    fs.writeFileSync(okPath, '<!doctype html><script defer src="redirect.js"></script>\n');
    assert.equal(mod.exports.verifyRedirectPage(okPath).length, 1);
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
});

test('B31-26: label-merged-pr skips parenthetical and comma-delimited qualifiers in negated clauses while preserving positive controls', async () => {
  const wf = parseWorkflowYaml('label-merged-pr.yml');
  const script = wf.jobs['mark-pending-release-on-merge'].steps[0].with.script;
  const AsyncFunction = Object.getPrototypeOf(async function () {}).constructor;
  const runScript = new AsyncFunction('github', 'context', 'core', script);

  const runBody = async (body) => {
    const labeled = [];
    const github = {
      rest: {
        issues: {
          get: async ({ issue_number }) => ({ data: { number: issue_number, labels: [] } }),
          addLabels: async ({ issue_number }) => { labeled.push(issue_number); },
        },
      },
    };
    const context = {
      repo: { owner: 'xykong', repo: 'flux-markdown' },
      payload: {
        repository: { default_branch: 'master' },
        pull_request: { number: 310, merged: true, base: { ref: 'master' }, body },
      },
    };
    await runScript(github, context, { info: () => {} });
    return labeled;
  };

  assert.deepEqual(await runBody('Does not (yet) fix #42.'), []);
  assert.deepEqual(await runBody('This PR does not, by itself, fix #49.'), []);
  assert.deepEqual(await runBody('Does not (currently) resolve #50 and does not, on its own, close #51.'), []);
  assert.deepEqual(await runBody('Does not fix #54, but does fix #55.'), [55]);
  assert.deepEqual(await runBody('Does not (yet) fix #56, but does fix #57.'), [57]);
  assert.deepEqual(await runBody('This PR does not, by itself, fix #58, but resolves #59.'), [59]);
});

test('B-17: label-merged-pr suppresses doubted or conditional subordinate clauses with inflected verbs', async () => {
  const wf = parseWorkflowYaml('label-merged-pr.yml');
  const step = wf.jobs['mark-pending-release-on-merge'].steps[0];
  const AsyncFunction = Object.getPrototypeOf(async function () {}).constructor;
  const runScript = new AsyncFunction('github', 'context', 'core', step.with.script);

  const runBody = async (body) => {
    const labeled = [];
    const github = {
      rest: {
        issues: {
          get: async ({ issue_number }) => ({ data: { number: issue_number, labels: [] } }),
          addLabels: async ({ issue_number }) => { labeled.push(issue_number); },
        },
      },
    };
    const context = {
      repo: { owner: 'xykong', repo: 'flux-markdown' },
      payload: {
        repository: { default_branch: 'master' },
        pull_request: { number: 311, merged: true, base: { ref: 'master' }, body },
      },
    };
    await runScript(github, context, { info: () => {} });
    return labeled;
  };

  assert.deepEqual(await runBody('I do not think this fixes #17.'), []);
  assert.deepEqual(await runBody('This PR does not claim that it fixes #18.'), []);
  assert.deepEqual(await runBody('If this fixes #31, we can ship.'), []);
  assert.deepEqual(await runBody('This PR fixes #22. It does not fix #23.'), [22]);
  assert.deepEqual(await runBody('I do not think this fixes #17, but this fixes #24.'), [24]);
});

test('F-13: label-merged-pr protects filename and abbreviation dots without breaking real sentence boundaries', async () => {
  const wf = parseWorkflowYaml('label-merged-pr.yml');
  const step = wf.jobs['mark-pending-release-on-merge'].steps[0];
  const AsyncFunction = Object.getPrototypeOf(async function () {}).constructor;
  const runScript = new AsyncFunction('github', 'context', 'core', step.with.script);

  const runBody = async (body) => {
    const labeled = [];
    const github = {
      rest: {
        issues: {
          get: async ({ issue_number }) => ({ data: { number: issue_number, labels: [] } }),
          addLabels: async ({ issue_number }) => { labeled.push(issue_number); },
        },
      },
    };
    const context = {
      repo: { owner: 'xykong', repo: 'flux-markdown' },
      payload: {
        repository: { default_branch: 'master' },
        pull_request: { number: 390, merged: true, base: { ref: 'master' }, body },
      },
    };
    await runScript(github, context, { setFailed: (m) => { throw new Error(m); } });
    return labeled;
  };

  assert.deepEqual(await runBody('Fixes #42 in README.md?'), []);
  assert.deepEqual(await runBody('This does not, e.g., fix #42.'), []);
  assert.deepEqual(await runBody('This does not, e.g. fix #42.'), []);
  assert.deepEqual(await runBody('This does not, i.e., resolve #43.'), []);
  assert.deepEqual(await runBody('Fixes #42 in the CLI?'), []);
  assert.deepEqual(await runBody('Fixes #44 in .github/workflows/ci.yml?'), []);
  assert.deepEqual(await runBody('This does not touch foo, etc., or fix #45.'), []);
  assert.deepEqual(await runBody('This updates README.md. Fixes #42.'), [42]);
  assert.deepEqual(await runBody('This does not touch README.md. Fixes #46.'), [46]);
  assert.deepEqual(await runBody('Does not touch foo, bar, etc. Fixes #47.'), [47]);
});

test('R40 F-08: label-merged-pr checks uncertainty qualifiers on both sides before stripping parentheticals within the same clause', async () => {
  const wf = parseWorkflowYaml('label-merged-pr.yml');
  const step = wf.jobs['mark-pending-release-on-merge'].steps[0];
  const AsyncFunction = Object.getPrototypeOf(async function () {}).constructor;
  const runScript = new AsyncFunction('github', 'context', 'core', step.with.script);

  const runBody = async (body) => {
    const labeled = [];
    const github = {
      rest: {
        issues: {
          get: async ({ issue_number }) => ({ data: { number: issue_number, labels: [] } }),
          addLabels: async ({ issue_number }) => { labeled.push(issue_number); },
        },
      },
    };
    const context = {
      repo: { owner: 'xykong', repo: 'flux-markdown' },
      payload: {
        repository: { default_branch: 'master' },
        pull_request: { number: 400, merged: true, base: { ref: 'master' }, body },
      },
    };
    await runScript(github, context, { setFailed: (m) => { throw new Error(m); } });
    return labeled;
  };

  assert.deepEqual(await runBody('Maybe this fixes #27.'), []);
  assert.deepEqual(await runBody('This (maybe) fixes #27.'), []);
  assert.deepEqual(await runBody('This fixes #27 (maybe).'), []);
  assert.deepEqual(await runBody('This fixes #27, probably.'), []);
  assert.deepEqual(await runBody('This fixes #27 (probably, unconfirmed).'), []);
  assert.deepEqual(await runBody('This fixes #27, hopefully.'), []);
  assert.deepEqual(await runBody('Fixes #27, but does this fix #28?'), [27]);
  assert.deepEqual(await runBody('Fixes #27, but maybe fixes #28.'), [27]);
  assert.deepEqual(await runBody('Fixes #27, and maybe fixes #28.'), [27]);
  assert.deepEqual(await runBody('Fixes #27 (on macOS 11.0).'), [27]);
  assert.deepEqual(await runBody('Fixes #27 where scrolling could lag.'), [27]);
  assert.deepEqual(await runBody('Fixes #27. Maybe refactor tests later.'), [27]);

  // R41 F-19: Explicit future/follow-up/TODO deferral clauses must NOT label deferred issues,
  // while an adjacent affirmative clause still labels only the actually fixed issue!
  assert.deepEqual(await runBody('TODO: fix #9'), []);
  assert.deepEqual(await runBody('We need a follow-up PR to fix #17.'), []);
  assert.deepEqual(await runBody('A future PR will fix #55.'), []);
  assert.deepEqual(await runBody('We need a follow-up PR to fix #17. Fixes #27.'), [27]);
  assert.deepEqual(await runBody('TODO: fix #9; Fixes #27.'), [27]);
  assert.deepEqual(await runBody('A future PR will fix #55, but this PR fixes #27.'), [27]);

  // R59 B-F11: Outstanding obligations (`still need to`, `have yet to`) and trailing conditions
  // (`only if`, `provided that`, `assuming that`) must NOT mark unfinished/conditional issues as
  // pending release while keeping adjacent affirmative closing sentences eligible!
  assert.deepEqual(await runBody('Fixes #22. We still need to fix #23.'), [22]);
  assert.deepEqual(await runBody('This PR fixes #31 only if the next patch lands. Fixes #32.'), [32]);
  assert.deepEqual(await runBody('We have yet to resolve #40. Closes #41.'), [41]);
  assert.deepEqual(await runBody('Resolves #50 provided that the follow-up merges. Fixes #51.'), [51]);

  // R60 B-F10: Question marks inside URL query strings (autolink or separate URL in same clause)
  // must NOT suppress affirmative issue references, while genuine questions remain unlabelled!
  assert.deepEqual(await runBody('Fixes <https://github.com/xykong/flux-markdown/issues/42?foo=bar>'), [42]);
  assert.deepEqual(await runBody('Fixes https://github.com/xykong/flux-markdown/issues/42?foo=bar.'), [42]);
  assert.deepEqual(await runBody('Fixes #42, see https://example.com/a?b=c.'), [42]);
  assert.deepEqual(await runBody('Fixes #42?'), []);
  assert.deepEqual(await runBody('Fixes <https://github.com/xykong/flux-markdown/issues/42?foo=bar>?'), []);

  // R60 B-F11: Passive revert predicates in the same clause withdraw the modified fix while
  // preserving independent subsequent fixes and positive controls where an unrelated change was reverted!
  assert.deepEqual(await runBody('The change that fixes #42 has been reverted. Fixes #43.'), [43]);
  assert.deepEqual(await runBody('The change that fixes #42 was rolled back in this PR.'), []);
  assert.deepEqual(await runBody('The commit fixing #42 was reverted.'), []);
  assert.deepEqual(await runBody('The unrelated change was reverted; this PR fixes #42.'), [42]);
  assert.deepEqual(await runBody('Fixes #42 after the broken change was reverted.'), [42]);

  // R61 B-F14: Ordinary leading and trailing conditional clauses (plain `if`, `unless`, arbitrary
  // leading condition subjects) must NOT mark conditional issues pending release while adjacent
  // affirmative sentences remain labeled!
  assert.deepEqual(await runBody('This PR fixes #41 if #99 lands first. Fixes #42.'), [42]);
  assert.deepEqual(await runBody('If the tests pass, this fixes #41. Fixes #42.'), [42]);
  assert.deepEqual(await runBody('This PR fixes #41 only if #99 lands first. Fixes #42.'), [42]);
  assert.deepEqual(await runBody('Unless CI rejects it, this fixes #41. Fixes #42.'), [42]);
});
