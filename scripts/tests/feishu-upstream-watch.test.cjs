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
