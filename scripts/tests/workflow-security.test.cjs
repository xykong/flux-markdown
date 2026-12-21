const assert = require('node:assert/strict');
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
  assert.equal(labeling.permissions?.issues, 'write');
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
});
