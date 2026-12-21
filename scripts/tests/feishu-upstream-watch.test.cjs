const { test } = require('node:test');
const assert = require('node:assert/strict');
const { prepareNextDelivery, deliverPending, reconcile } = require('../feishu-upstream-watch.cjs');

const issue = {
  number: 5412,
  title: 'Hosting request',
  state: 'open',
  labels: [{ name: 'hosting-request' }],
  html_url: 'https://github.com/jenkins-infra/repository-permissions-updater/issues/5412',
};
const comment = {
  id: 1,
  body: 'Review complete <at user_id="all">',
  updated_at: '2026-11-12T00:00:00Z',
  user: { login: 'reviewer' },
  html_url: issue.html_url + '#issuecomment-1',
};

test('baseline skips history; new comments notify once and preserve links', async () => {
  const state = {};
  const sent = [];
  await reconcile(state, issue, [], async m => sent.push(m), () => {});
  assert.equal(sent.length, 0);
  await reconcile(state, issue, [comment], async m => sent.push(m), () => {});
  assert.equal(sent.length, 1);
  assert.match(sent[0], /#issuecomment-1/);
  assert.doesNotMatch(sent[0], /<at/);
  await reconcile(state, issue, [comment], async m => sent.push(m), () => {});
  assert.equal(sent.length, 1);
});

test('status, labels and edited comments trigger updates', async () => {
  const state = {};
  const sent = [];
  const send = async m => sent.push(m);
  await reconcile(state, issue, [comment], send, () => {});
  await reconcile(
    state,
    { ...issue, state: 'closed', labels: [] },
    [{ ...comment, updated_at: 'later', body: 'edited' }],
    send,
    () => {}
  );
  assert.equal(sent.length, 2);
  assert.match(sent[0], /closed/);
  assert.match(sent[1], /edited/);
});

test('unknown delivery persists pending and blocks automatic resend', async () => {
  const state = {};
  let saved;
  await reconcile(state, issue, [], async () => {}, () => {});
  await assert.rejects(
    reconcile(
      state,
      issue,
      [comment],
      async () => { throw new Error('unknown'); },
      () => { saved = structuredClone(state); }
    ),
    /unknown/
  );
  assert.equal(saved.pending.url, comment.html_url);
  await assert.rejects(
    reconcile(state, issue, [comment], async () => assert.fail('resent'), () => {}),
    /pending/
  );
});

test('simulated runner loss right after Feishu acceptance restores remote pending and blocks duplicate resend', async () => {
  // Remote cache stores snapshots saved outside the runner (like actions/cache/save steps).
  let remoteCacheSnapshot = null;
  const saveRemote = (snapshot) => { remoteCacheSnapshot = structuredClone(snapshot); };

  // Run 1: baseline initialized & committed remotely.
  const runner1 = {};
  prepareNextDelivery(runner1, issue, [], () => {}, { allowBaselineInit: true });
  saveRemote(runner1);

  // Run 2: new comment detected -> prepare -> durable remote pending checkpoint -> webhook accepted -> RUNNER DIES before post-send cache save!
  const runner2 = structuredClone(remoteCacheSnapshot);
  const prep = prepareNextDelivery(runner2, issue, [comment], () => {}, { allowBaselineInit: false });
  assert.equal(prep.hasPending, true);
  // Step 3 persists pending record remotely BEFORE Step 4 sends webhook.
  saveRemote(runner2);

  const deliveredPayloads = [];
  await deliverPending(runner2, async (text) => { deliveredPayloads.push(text); }, () => {});
  assert.equal(deliveredPayloads.length, 1);
  // Simulate runner crash: runner2 local state is LOST; Step 5 committed cache save never runs!

  // Run 3: fresh runner restores ONLY the last remotely committed snapshot (the pre-send pending checkpoint).
  const runner3 = structuredClone(remoteCacheSnapshot);
  assert.throws(
    () => prepareNextDelivery(runner3, issue, [comment], () => {}, { allowBaselineInit: false }),
    /Delivery pending manual verification/
  );
  assert.equal(deliveredPayloads.length, 1, 'must NEVER double-send after runner loss');

  // Operator verifies Feishu received the notification and runs resolve_pending=delivered.
  const resolved = prepareNextDelivery(runner3, issue, [comment], () => {}, {
    allowBaselineInit: false,
    resolvePending: 'delivered',
  });
  assert.equal(resolved.hasPending, false);
  assert.equal(resolved.status, 'up-to-date');
  saveRemote(runner3);

  // Run 4: normal scheduled run sees up-to-date cursor and sends nothing.
  const runner4 = structuredClone(remoteCacheSnapshot);
  const next = prepareNextDelivery(runner4, issue, [comment], () => {}, { allowBaselineInit: false });
  assert.equal(next.hasPending, false);
  assert.equal(deliveredPayloads.length, 1);
});

test('cache eviction without allowBaselineInit fails instead of silently skipping comments', async () => {
  const state = {};
  await assert.rejects(
    reconcile(state, issue, [comment], async () => assert.fail('must not send'), () => {}, { allowBaselineInit: false }),
    /cache eviction|missing/i
  );
});

test('resolve_pending=retry replays exact saved pending payload even if comment was deleted or edited', async () => {
  // 1. Deleted upstream comment: retry must still replay saved Version A verbatim and advance its saved cursor.
  const stateDeleted = {};
  prepareNextDelivery(stateDeleted, issue, [], () => {}, { allowBaselineInit: true });
  const cV1 = { ...comment, body: 'Version A', updated_at: '2026-11-12T01:00:00Z' };
  const prep1 = prepareNextDelivery(stateDeleted, issue, [cV1], () => {}, { allowBaselineInit: false });
  assert.equal(prep1.hasPending, true);
  assert.match(stateDeleted.pending.text, /Version A/);

  const retryDeleted = prepareNextDelivery(stateDeleted, issue, [], () => {}, {
    allowBaselineInit: false,
    resolvePending: 'retry',
  });
  assert.equal(retryDeleted.status, 'pending-retrying');
  assert.equal(retryDeleted.hasPending, true);
  const replayedDeleted = [];
  await deliverPending(stateDeleted, async (text) => { replayedDeleted.push(text); }, () => {});
  assert.equal(replayedDeleted.length, 1);
  assert.match(replayedDeleted[0], /Version A/);
  assert.equal(stateDeleted.comments['1'], '2026-11-12T01:00:00Z');
  assert.equal(stateDeleted.pending, undefined);

  // 2. Edited upstream comment (Version A -> Version B): retry replays Version A first, then next cycle prepares Version B.
  const stateEdited = {};
  prepareNextDelivery(stateEdited, issue, [], () => {}, { allowBaselineInit: true });
  prepareNextDelivery(stateEdited, issue, [cV1], () => {}, { allowBaselineInit: false });
  const cV2 = { ...comment, body: 'Version B', updated_at: '2026-11-12T02:00:00Z' };

  const retryEdited = prepareNextDelivery(stateEdited, issue, [cV2], () => {}, {
    allowBaselineInit: false,
    resolvePending: 'retry',
  });
  assert.equal(retryEdited.status, 'pending-retrying');
  assert.equal(retryEdited.hasPending, true);
  const sentOrder = [];
  await deliverPending(stateEdited, async (text) => { sentOrder.push(text); }, () => {});
  assert.match(sentOrder[0], /Version A/);
  assert.equal(stateEdited.comments['1'], '2026-11-12T01:00:00Z');

  // Next cycle picks up intervening Version B edit separately!
  const nextPrep = prepareNextDelivery(stateEdited, issue, [cV2], () => {}, { allowBaselineInit: false });
  assert.equal(nextPrep.hasPending, true);
  await deliverPending(stateEdited, async (text) => { sentOrder.push(text); }, () => {});
  assert.match(sentOrder[1], /Version B/);
  assert.equal(stateEdited.comments['1'], '2026-11-12T02:00:00Z');
});

test('v1 state migration preserves cursor for new comments, checkpoints clean v1 state, and requires deliberate disposition for legacy URL-only pending', () => {
  // Clean v1 state + no new comments -> returns migrated-v1 so workflow saves a v2 committed checkpoint.
  const v1Clean = {
    version: 1,
    metadata: JSON.stringify([issue.title, issue.state, issue.state_reason, ['hosting-request']]),
    comments: {},
  };
  const migClean = prepareNextDelivery(v1Clean, issue, [], () => {}, {
    allowBaselineInit: false,
    restoredFromV1: true,
  });
  assert.equal(migClean.status, 'migrated-v1');
  assert.equal(migClean.hasPending, false);

  // Clean v1 state + new comment added since last v1 run -> prepares notification cleanly (never drops comment).
  const v1WithNew = structuredClone(v1Clean);
  const migNew = prepareNextDelivery(v1WithNew, issue, [comment], () => {}, {
    allowBaselineInit: false,
    restoredFromV1: true,
  });
  assert.equal(migNew.status, 'pending-prepared');
  assert.equal(migNew.hasPending, true);
  assert.equal(migNew.url, comment.html_url);

  // Legacy v1 string-only pending record rejects retry (no saved payload) and allows explicit reprepare.
  const v1LegacyPending = { ...structuredClone(v1Clean), pending: comment.html_url };
  assert.throws(
    () => prepareNextDelivery(v1LegacyPending, issue, [comment], () => {}, { allowBaselineInit: false, resolvePending: 'retry' }),
    /no saved message payload/i
  );
  const reprepared = prepareNextDelivery(v1LegacyPending, issue, [comment], () => {}, {
    allowBaselineInit: false,
    resolvePending: 'reprepare',
  });
  assert.equal(reprepared.hasPending, true);
  assert.equal(reprepared.url, comment.html_url);
});
