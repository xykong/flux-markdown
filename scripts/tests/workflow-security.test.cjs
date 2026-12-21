const assert = require('node:assert/strict');
const { execFileSync } = require('node:child_process');
const fs = require('node:fs');
const path = require('node:path');
const test = require('node:test');

const root = path.resolve(__dirname, '../..');
const workflowDir = path.join(root, '.github/workflows');

function parseWorkflowYaml(name) {
  const filePath = path.join(workflowDir, name);
  const raw = execFileSync(
    'python3',
    [
      '-c',
      `
import json, sys, yaml
with open(sys.argv[1], 'r', encoding='utf-8') as f:
    doc = yaml.safe_load(f)
def normalize(obj):
    if isinstance(obj, dict):
        return {('on' if k is True else str(k)): normalize(v) for k, v in obj.items()}
    if isinstance(obj, list):
        return [normalize(x) for x in obj]
    return obj
print(json.dumps(normalize(doc)))
`,
      filePath,
    ],
    { encoding: 'utf8' }
  );
  return JSON.parse(raw);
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
  github.rest.issues.get = async () => ({ data: { labels: [] } });
  const fakeFetchDone = async () => ({
    ok: true,
    json: async () => ({
      output: [{ content: [{ text: JSON.stringify({ type: 'done', components: ['pending-release'], platforms: [] }) }] }],
    }),
  });
  await runScript(github, context, {}, fakeFetchDone, fakeProcess);
  assert.equal(addedLabels, null, 'lifecycle labels must never be added');
});
