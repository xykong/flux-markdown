const { buildMessage, sendMessage } = require('./feishu-notify.cjs');
const fs = require('node:fs');
const path = require('node:path');

const clean = value => String(value || '').replace(/</g, '＜').replace(/>/g, '＞');
const metadata = issue => JSON.stringify([issue.title, issue.state, issue.state_reason, issue.labels.map(l => l.name).sort()]);

function writeFileAtomic(file, content) {
  const dir = path.dirname(file);
  fs.mkdirSync(dir, { recursive: true });
  const tmp = `${file}.tmp.${process.pid}.${Date.now()}`;
  fs.writeFileSync(tmp, content, { mode: 0o600 });
  fs.renameSync(tmp, file);
}

/**
 * Resolve an existing pending record explicitly via operator action ('delivered' or 'retry'),
 * or fail closed if an unresolved pending delivery exists from an interrupted prior run.
 */
function resolvePendingIfRequested(state, save, resolvePending) {
  if (!state.pending) return false;
  const action = String(resolvePending || '').trim().toLowerCase();
  if (!action || action === 'none') {
    const target = typeof state.pending === 'string' ? state.pending : state.pending.url;
    throw new Error(`Delivery pending manual verification: ${target}`);
  }
  if (action === 'delivered') {
    if (typeof state.pending === 'object' && state.pending.nextState) {
      if (state.pending.nextState.metadata !== undefined) state.metadata = state.pending.nextState.metadata;
      if (state.pending.nextState.commentId !== undefined) {
        state.comments[state.pending.nextState.commentId] = state.pending.nextState.updatedAt;
      }
    }
    delete state.pending;
    save();
    return true;
  }
  if (action === 'retry') {
    delete state.pending;
    save();
    return true;
  }
  throw new Error(`Unsupported resolve_pending action: ${action}`);
}

/**
 * Phase 1 (Prepare): Inspect upstream state and queue at most ONE pending delivery into `state.pending`
 * WITHOUT sending any network notification. The workflow commits this state to remote durable cache
 * BEFORE Phase 2 (`deliverPending`) sends the webhook, so runner loss after webhook acceptance
 * still restores `state.pending` on the next run and never double-sends.
 */
function prepareNextDelivery(state, issue, comments, save, options = {}) {
  const allowBaselineInit = options.allowBaselineInit !== undefined ? Boolean(options.allowBaselineInit) : true;
  resolvePendingIfRequested(state, save, options.resolvePending);

  if (!state.version) {
    if (!allowBaselineInit) {
      throw new Error('Upstream watch state missing (possible cache eviction); refusing silent baseline reset. Re-run with initialize_baseline=true after manual verification.');
    }
    Object.assign(state, {
      version: 1,
      metadata: metadata(issue),
      comments: Object.fromEntries(comments.map(c => [c.id, c.updated_at])),
    });
    save();
    return { status: 'baseline-initialized', hasPending: false };
  }
  if (state.version !== 1) throw new Error('Unsupported cursor version');

  const currentMeta = metadata(issue);
  if (state.metadata !== currentMeta) {
    state.pending = {
      url: issue.html_url,
      text: clean(`Parameter Foundry 上游申请有更新\n${issue.title}\n状态：${issue.state}\n标签：${issue.labels.map(l => l.name).join(', ')}\n${issue.html_url}`),
      issueTitle: issue.title,
      nextState: { metadata: currentMeta },
    };
    save();
    return { status: 'pending-prepared', hasPending: true, url: issue.html_url };
  }

  for (const c of comments) {
    if (state.comments[c.id] === c.updated_at) continue;
    state.pending = {
      url: c.html_url,
      text: clean(`Parameter Foundry 上游申请 · ${state.comments[c.id] ? '评论已编辑' : '新评论'}\n${c.user?.login || 'GitHub'}\n${String(c.body || '').slice(0, 700)}\n${c.html_url}`),
      issueTitle: issue.title,
      nextState: { commentId: String(c.id), updatedAt: c.updated_at },
    };
    save();
    return { status: 'pending-prepared', hasPending: true, url: c.html_url };
  }

  return { status: 'up-to-date', hasPending: false };
}

/**
 * Phase 2 (Deliver): Send the already remotely-checkpointed `state.pending` item and advance the cursor.
 */
async function deliverPending(state, send, save) {
  if (!state.pending || typeof state.pending !== 'object' || !state.pending.text) {
    throw new Error('No prepared pending delivery found');
  }
  const pending = state.pending;
  await send(pending.text, pending);
  if (pending.nextState) {
    if (pending.nextState.metadata !== undefined) state.metadata = pending.nextState.metadata;
    if (pending.nextState.commentId !== undefined) {
      state.comments[pending.nextState.commentId] = pending.nextState.updatedAt;
    }
  }
  delete state.pending;
  save();
  return { delivered: true, url: pending.url };
}

/**
 * Combined helper for tests and callers providing a remote checkpoint hook `options.checkpointRemote`.
 * Loops until all pending changes are prepared -> remotely checkpointed -> delivered -> committed.
 */
async function reconcile(state, issue, comments, send, save, options = {}) {
  const checkpointRemote = options.checkpointRemote || (() => {});
  let didInitial = false;
  while (true) {
    const res = prepareNextDelivery(state, issue, comments, save, didInitial ? { ...options, resolvePending: 'none' } : options);
    didInitial = true;
    if (!res.hasPending) {
      await checkpointRemote(structuredClone(state));
      return res;
    }
    // Durable remote checkpoint MUST succeed BEFORE calling send().
    await checkpointRemote(structuredClone(state));
    await deliverPending(state, send, save);
    await checkpointRemote(structuredClone(state));
  }
}

function makeSender(issueTitle) {
  return async (text) => sendMessage(buildMessage('issue_comment', {
    repository: { full_name: 'xykong/flux-markdown · Parameter Foundry upstream' },
    issue: { number: 5412, title: issueTitle },
    action: 'created',
    sender: { login: 'upstream-watch' },
    comment: { body: text, html_url: text.split('\n').at(-1) },
  }, process.env.FEISHU_MENTION_OPEN_ID), {
    url: process.env.FEISHU_WEBHOOK_URL,
    secret: process.env.FEISHU_WEBHOOK_SECRET,
  });
}

async function runPrepare({ github, context, core }) {
  const target = { owner: 'jenkins-infra', repo: 'repository-permissions-updater', issue_number: 5412 };
  const issue = (await github.rest.issues.get(target)).data;
  const comments = await github.paginate(github.rest.issues.listComments, { ...target, per_page: 100 });
  const file = '.upstream-watch/state.json';
  const exists = fs.existsSync(file);
  const state = exists ? JSON.parse(fs.readFileSync(file, 'utf8')) : {};
  const allowBaselineInit = context.payload.inputs?.initialize_baseline === 'true' || process.env.UPSTREAM_ALLOW_BASELINE_INIT === 'true';
  const resolvePending = context.payload.inputs?.resolve_pending || process.env.UPSTREAM_RESOLVE_PENDING || 'none';
  const save = () => writeFileAtomic(file, JSON.stringify(state));

  if (context.payload.inputs?.test_connection === 'true') {
    const send = makeSender(issue.title);
    await send(`Parameter Foundry 上游通知连接测试：仅监控 #5412，新评论和状态变化将转发到本群。\n${issue.html_url}`);
  }

  const result = prepareNextDelivery(state, issue, comments, save, { allowBaselineInit, resolvePending });
  core.setOutput('has_pending', result.hasPending ? 'true' : 'false');
  core.setOutput('state_status', result.status);
  core.info(`Upstream watch prepare completed: ${result.status}`);
  return result;
}

async function runDeliver({ core }) {
  const file = '.upstream-watch/state.json';
  const state = JSON.parse(fs.readFileSync(file, 'utf8'));
  const save = () => writeFileAtomic(file, JSON.stringify(state));
  const send = makeSender(state.pending?.issueTitle || 'Parameter Foundry #5412');
  const result = await deliverPending(state, send, save);
  core.info(`Upstream watch delivery accepted and cursor advanced: ${result.url}`);
  return result;
}

async function run(ctx) {
  const res = await runPrepare(ctx);
  if (res.hasPending) {
    await runDeliver(ctx);
  }
}

module.exports = {
  prepareNextDelivery,
  deliverPending,
  reconcile,
  runPrepare,
  runDeliver,
  run,
  writeFileAtomic,
};
