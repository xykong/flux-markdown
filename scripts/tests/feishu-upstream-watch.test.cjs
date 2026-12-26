const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { prepareNextDelivery, deliverPending, computePendingTransitionId, commentContentDigest, verifyRemoteCheckpoint, reconcile, buildUpstreamMessage, makeSender } = require('../feishu-upstream-watch.cjs');

const pendingTarget = (state) => ({
  expectedPendingGeneration: String(Number.isInteger(state.generation) ? state.generation : 0),
  expectedPendingId: (typeof state.pending === 'object' && state.pending && state.pending.pendingId)
    ? state.pending.pendingId
    : computePendingTransitionId(state.pending),
});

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
    [{ ...comment, updated_at: '2026-11-12T00:05:00Z', body: 'edited' }],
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
    ...pendingTarget(runner3),
  });
  assert.equal(resolved.hasPending, false);
  assert.equal(resolved.status, 'pending-resolved');
  assert.equal(resolved.persisted, true);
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
    ...pendingTarget(stateDeleted),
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
    ...pendingTarget(stateEdited),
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

  // Legacy v1 string-only pending record rejects retry (no saved payload) without falsely advising bare delivered,
  // refuses bare delivered (never clears + auto-resends), and handles all 4 explicit cursor scenarios (P2-13).
  const v1LegacyPending = { ...structuredClone(v1Clean), pending: comment.html_url };
  assert.throws(
    () => prepareNextDelivery(v1LegacyPending, issue, [comment], () => {}, { allowBaselineInit: false, resolvePending: 'retry', ...pendingTarget(v1LegacyPending) }),
    /legacy_cursor/i
  );
  // Bare delivered on legacy URL-only comment MUST fail closed and NOT clear/resend!
  assert.throws(
    () => prepareNextDelivery(v1LegacyPending, issue, [comment], () => {}, { allowBaselineInit: false, resolvePending: 'delivered', ...pendingTarget(v1LegacyPending) }),
    /refusing to clear and re-prepare/i
  );
  assert.equal(v1LegacyPending.pending, comment.html_url, 'legacy pending must stay intact when bare delivered is rejected');

  // 1) Legacy delivered with exact cursor + digest (unchanged comment) -> advances cursor, returns up-to-date, NO resend!
  //    Omitting digest when live comment shares the identical timestamp MUST request content confirmation (B28-24)!
  const v1DeliveredNoDigest = structuredClone(v1LegacyPending);
  assert.throws(
    () => prepareNextDelivery(v1DeliveredNoDigest, issue, [comment], () => {}, {
      allowBaselineInit: false,
      resolvePending: 'delivered',
      ...pendingTarget(v1DeliveredNoDigest),
      legacyCursor: `comment:${comment.id}:${comment.updated_at}`,
    }),
    /without a content digest/i
  );
  const v1DeliveredUnchanged = structuredClone(v1LegacyPending);
  const resUnchanged = prepareNextDelivery(v1DeliveredUnchanged, issue, [comment], () => {}, {
    allowBaselineInit: false,
    resolvePending: 'delivered',
    ...pendingTarget(v1DeliveredUnchanged),
    legacyCursor: `comment:${comment.id}:${comment.updated_at}:${commentContentDigest(comment)}`,
  });
  assert.equal(resUnchanged.status, 'pending-resolved');
  assert.equal(resUnchanged.persisted, true);
  assert.equal(resUnchanged.hasPending, false);
  assert.equal(v1DeliveredUnchanged.comments[String(comment.id)], comment.updated_at);

  // 2) Legacy delivered at v1 timestamp, then comment subsequently edited to v2 -> advances cursor to v1 and prepares ONLY the v2 edit!
  const v1DeliveredEdited = structuredClone(v1LegacyPending);
  const editedComment = { ...comment, body: 'Edited body v2', updated_at: '2026-11-12T05:00:00Z' };
  const resEdited = prepareNextDelivery(v1DeliveredEdited, issue, [editedComment], () => {}, {
    allowBaselineInit: false,
    resolvePending: 'delivered',
    ...pendingTarget(v1DeliveredEdited),
    legacyCursor: `comment:${comment.id}:${comment.updated_at}`,
  });
  assert.equal(resEdited.status, 'pending-prepared');
  assert.equal(resEdited.hasPending, true);
  assert.match(v1DeliveredEdited.pending.text, /评论已编辑/);
  assert.match(v1DeliveredEdited.pending.text, /Edited body v2/);

  // 3) Legacy delivered, comment deleted upstream -> rejects deleted:<id> if still exists, accepts when absent!
  assert.throws(
    () => prepareNextDelivery(structuredClone(v1LegacyPending), issue, [comment], () => {}, {
      allowBaselineInit: false,
      resolvePending: 'delivered',
      ...pendingTarget(v1LegacyPending),
      legacyCursor: `deleted:${comment.id}`,
    }),
    /still exists upstream/i
  );
  const v1DeliveredDeleted = structuredClone(v1LegacyPending);
  const resDeleted = prepareNextDelivery(v1DeliveredDeleted, issue, [], () => {}, {
    allowBaselineInit: false,
    resolvePending: 'delivered',
    ...pendingTarget(v1DeliveredDeleted),
    legacyCursor: `deleted:${comment.id}`,
  });
  assert.equal(resDeleted.status, 'pending-resolved');
  assert.equal(resDeleted.persisted, true);
  assert.equal(resDeleted.hasPending, false);
  assert.equal(v1DeliveredDeleted.pending, undefined);

  // 4) Legacy metadata URL-only pending -> bare delivered rejected, explicit metadata:<json> advances cursor without resending!
  const updatedIssue = { ...issue, state: 'closed', labels: [] };
  const v1LegacyMeta = { ...structuredClone(v1Clean), pending: issue.html_url };
  assert.throws(
    () => prepareNextDelivery(v1LegacyMeta, updatedIssue, [], () => {}, { allowBaselineInit: false, resolvePending: 'delivered', ...pendingTarget(v1LegacyMeta) }),
    /refusing to clear and re-prepare/i
  );
  const targetMetaJson = JSON.stringify([updatedIssue.title, updatedIssue.state, updatedIssue.state_reason, []]);
  const resMeta = prepareNextDelivery(v1LegacyMeta, updatedIssue, [], () => {}, {
    allowBaselineInit: false,
    resolvePending: 'delivered',
    ...pendingTarget(v1LegacyMeta),
    legacyCursor: `metadata:${targetMetaJson}`,
  });
  assert.equal(resMeta.status, 'pending-resolved');
  assert.equal(resMeta.persisted, true);
  assert.equal(resMeta.hasPending, false);
  assert.equal(v1LegacyMeta.metadata, targetMetaJson);

  // Explicit reprepare still clears legacy pending and prepares fresh structured delivery.
  const reprepared = prepareNextDelivery(v1LegacyPending, issue, [comment], () => {}, {
    allowBaselineInit: false,
    resolvePending: 'reprepare',
    ...pendingTarget(v1LegacyPending),
  });
  assert.equal(reprepared.hasPending, true);
  assert.equal(reprepared.url, comment.html_url);

  // B9-35: Pending object with `{url, text}` but NO valid `nextState` cursor transition MUST be
  // rejected on BOTH `resolvePending: 'retry'` AND `deliverPending` (preserving pending intact so
  // it can never clear without advancing the cursor and re-queue the same notification on the next run).
  const cursorlessPending = {
    version: 1,
    metadata: JSON.stringify({ state: 'open', labels: ['triage'], title: 'Add flux-markdown' }),
    comments: {},
    pending: { url: comment.html_url, text: 'Some cached text without cursor' },
  };
  assert.throws(
    () => prepareNextDelivery(cursorlessPending, issue, [comment], () => {}, {
      allowBaselineInit: false,
      resolvePending: 'retry',
      ...pendingTarget(cursorlessPending),
    }),
    /cursor transition \(nextState\)/i
  );
  assert.ok(cursorlessPending.pending, 'Failed retry on cursorless pending must preserve pending record');
});

test('deliverPending refuses cursorless pending record without sending or clearing (B9-35)', async () => {
  const cursorless = {
    version: 1,
    metadata: JSON.stringify({ state: 'open', labels: ['triage'], title: 'Add flux-markdown' }),
    comments: {},
    pending: { url: comment.html_url, text: 'Cursorless payload' },
  };
  let sentCount = 0;
  let savedCount = 0;
  await assert.rejects(
    () => deliverPending(cursorless, async () => { sentCount++; }, () => { savedCount++; }),
    /cursor transition \(nextState\)/i
  );
  assert.equal(sentCount, 0, 'Must never send webhook for cursorless pending');
  assert.equal(savedCount, 0, 'Must never save/clear cursorless pending');
  assert.ok(cursorless.pending, 'Pending record must remain preserved for explicit operator recovery');
});

test('verifyRemoteCheckpoint refuses unconfirmed pending/committed cache save or byte mismatch (P2-12)', () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'flux-watch-ckpt-'));
  try {
    const exp = path.join(dir, 'expected.json');
    const res = path.join(dir, 'restored.json');
    const payload = JSON.stringify({ version: 1, pending: { url: comment.html_url, text: 'hi' } });

    // 1. Exact hit + identical bytes passes!
    fs.writeFileSync(exp, payload);
    fs.writeFileSync(res, payload);
    const ok = verifyRemoteCheckpoint({
      phase: 'pending',
      expectedFile: exp,
      restoredFile: res,
      cacheHit: 'true',
      matchedKey: 'upstream-5412-v2-10-1-pending',
      expectedKey: 'upstream-5412-v2-10-1-pending',
    });
    assert.equal(ok.verified, true);
    assert.equal(fs.existsSync(exp), false, 'temporary expected snapshot should be cleaned up');

    // 2. Silent actions/cache/save failure (cache-hit=false) MUST fail and refuse webhook send!
    const failedMessages = [];
    fs.writeFileSync(exp, payload);
    assert.throws(
      () => verifyRemoteCheckpoint({
        phase: 'pending',
        expectedFile: exp,
        restoredFile: res,
        cacheHit: 'false',
        matchedKey: '',
        expectedKey: 'upstream-5412-v2-10-1-pending',
        core: { setFailed: (m) => failedMessages.push(m) },
      }),
      /refusing to send Feishu webhook/i
    );
    assert.equal(failedMessages.length, 1);

    // 3. Committed cursor save unconfirmed MUST report manual verification required!
    fs.writeFileSync(exp, payload);
    assert.throws(
      () => verifyRemoteCheckpoint({
        phase: 'committed',
        expectedFile: exp,
        restoredFile: res,
        cacheHit: 'false',
        matchedKey: '',
        expectedKey: 'upstream-5412-v2-10-1-committed',
      }),
      /manual verification required/i
    );

    // 4. Restored content mismatch MUST fail!
    fs.writeFileSync(exp, payload);
    fs.writeFileSync(res, JSON.stringify({ version: 1, stale: true }));
    assert.throws(
      () => verifyRemoteCheckpoint({
        phase: 'pending',
        expectedFile: exp,
        restoredFile: res,
        cacheHit: 'true',
        matchedKey: 'upstream-5412-v2-10-1-pending',
        expectedKey: 'upstream-5412-v2-10-1-pending',
      }),
      /content mismatch/i
    );
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('B5-19: legacy delivered cursor canonicalizes metadata JSON and rejects invalid comment timestamps without clearing pending', () => {
  const issue = {
    title: 'Request',
    state: 'open',
    state_reason: null,
    labels: [{ name: 'zeta' }, { name: 'alpha' }],
    html_url: 'https://github.com/jenkins-infra/repository-permissions-updater/issues/5412',
  };
  const comments = [
    { id: 5, updated_at: '2026-12-22T01:00:00Z', body: 'hi', user: { login: 'u' }, html_url: `${issue.html_url}#issuecomment-5` },
  ];

  // 1. Pretty-printed metadata JSON with unsorted labels is canonicalized so it does NOT immediately re-queue!
  const stateMeta = {
    version: 1,
    metadata: JSON.stringify(['Old', 'open', null, []]),
    comments: { '5': '2026-12-22T01:00:00Z' },
    pending: issue.html_url,
  };
  const prettyCursor = 'metadata:\n' + JSON.stringify(['Request', 'open', null, ['zeta', 'alpha']], null, 2);
  const resMeta = prepareNextDelivery(stateMeta, issue, comments, () => {}, {
    resolvePending: 'delivered',
    ...pendingTarget(stateMeta),
    legacyCursor: prettyCursor,
  });
  assert.equal(resMeta.hasPending, false, 'Canonicalized metadata cursor must match current metadata without re-queueing');
  assert.equal(resMeta.status, 'pending-resolved');
  assert.equal(resMeta.persisted, true);

  // 2. Malformed metadata schema is rejected and leaves pending intact.
  const stateBadMeta = { version: 1, metadata: JSON.stringify(['Old', 'open', null, []]), comments: {}, pending: issue.html_url };
  assert.throws(
    () => prepareNextDelivery(stateBadMeta, issue, comments, () => {}, {
      resolvePending: 'delivered',
      ...pendingTarget(stateBadMeta),
      legacyCursor: 'metadata:{"not":"an-array"}',
    }),
    /schema/i
  );
  assert.equal(stateBadMeta.pending, issue.html_url);

  // 3. Malformed comment timestamp (`comment:5:typo`) is rejected while preserving pending!
  const stateBadTs = { version: 1, metadata: stateMeta.metadata, comments: {}, pending: `${issue.html_url}#issuecomment-5` };
  assert.throws(
    () => prepareNextDelivery(stateBadTs, issue, comments, () => {}, {
      resolvePending: 'delivered',
      ...pendingTarget(stateBadTs),
      legacyCursor: 'comment:5:typo',
    }),
    /ISO-8601/i
  );
  assert.equal(stateBadTs.pending, `${issue.html_url}#issuecomment-5`);

  // 4. Valid older ISO-8601 timestamp IS accepted and queues the newer edit!
  const resOldTs = prepareNextDelivery(stateBadTs, issue, comments, () => {}, {
    resolvePending: 'delivered',
    ...pendingTarget(stateBadTs),
    legacyCursor: 'comment:5:2026-12-21T00:00:00Z',
  });
  assert.equal(resOldTs.hasPending, true);
  assert.equal(resOldTs.status, 'pending-prepared');
});

test('B8-24: upstream status changes, comment edits, new comments, retries, and connection tests emit accurate headings with single URL', async () => {
  const formatted = [];
  const recordingSender = makeSender(issue.title, async (message) => {
    formatted.push(message.content.text);
  });

  // 1. Baseline + status/label change (empty comments) -> heading MUST NOT say 新评论 and URL appears once!
  const state = {};
  prepareNextDelivery(state, issue, [], () => {}, { allowBaselineInit: true });
  const closedIssue = { ...issue, state: 'closed', labels: [] };
  prepareNextDelivery(state, closedIssue, [], () => {}, { allowBaselineInit: false });
  assert.equal(state.pending.eventKind, 'issue_updated');
  await deliverPending(state, recordingSender, () => {});
  assert.match(formatted[0], /Issue #5412 · 已关闭/);
  assert.doesNotMatch(formatted[0], /新评论/);
  assert.equal(formatted[0].split(issue.html_url).length - 1, 1, 'Issue URL must appear exactly once');

  // 2. New comment -> heading says 新评论 and URL appears once!
  prepareNextDelivery(state, closedIssue, [comment], () => {}, { allowBaselineInit: false });
  assert.equal(state.pending.eventKind, 'comment_created');
  await deliverPending(state, recordingSender, () => {});
  assert.match(formatted[1], /Issue #5412 · 新评论/);
  assert.equal(formatted[1].split(comment.html_url).length - 1, 1, 'Comment URL must appear exactly once');

  // 3. Edited comment -> heading says 评论（已修改） (never 新评论) and URL appears once!
  const edited = { ...comment, updated_at: '2026-11-12T05:00:00Z', body: 'Updated content' };
  prepareNextDelivery(state, closedIssue, [edited], () => {}, { allowBaselineInit: false });
  assert.equal(state.pending.eventKind, 'comment_edited');
  // Also verify retry preserves exact eventKind and heading!
  prepareNextDelivery(state, closedIssue, [edited], () => {}, { allowBaselineInit: false, resolvePending: 'retry', ...pendingTarget(state) });
  await deliverPending(state, recordingSender, () => {});
  assert.match(formatted[2], /Issue #5412 · 评论（已修改）/);
  assert.doesNotMatch(formatted[2], /Issue #5412 · 新评论/);
  assert.equal(formatted[2].split(edited.html_url).length - 1, 1, 'Edited comment URL must appear exactly once');

  // 4. Connection test -> heading says 通知连接测试 and URL appears once!
  const connMsg = buildUpstreamMessage('连接测试\n' + issue.html_url, {
    eventKind: 'connection_test',
    url: issue.html_url,
    body: '连接测试',
    issueTitle: issue.title,
  }, issue.title);
  assert.match(connMsg.content.text, /通知连接测试/);
  assert.doesNotMatch(connMsg.content.text, /新评论/);
  assert.equal(connMsg.content.text.split(issue.html_url).length - 1, 1);
});

test('stale prefix-cache restore behind authoritative generation blocks replay until explicit baseline init (B10-22)', async () => {
  // Run 1: baseline (gen 1) -> Run 2: comment prepared (gen 2) & delivered (gen 3).
  const stateGen1 = {};
  prepareNextDelivery(stateGen1, issue, [], () => {}, { allowBaselineInit: true });
  assert.equal(stateGen1.generation, 1);

  const staleRestoredSnapshot = structuredClone(stateGen1);
  const stateGen2 = structuredClone(stateGen1);
  prepareNextDelivery(stateGen2, issue, [comment], () => {}, { allowBaselineInit: false });
  assert.equal(stateGen2.generation, 2);
  await deliverPending(stateGen2, async () => {}, () => {});
  assert.equal(stateGen2.generation, 3);

  // Prefix restore returns older generation 1 snapshot while authoritative artifact store reports generation 3:
  // MUST fail closed instead of replaying comment #1!
  assert.throws(
    () => prepareNextDelivery(structuredClone(staleRestoredSnapshot), issue, [comment], () => {}, {
      allowBaselineInit: false,
      authoritativeGeneration: { known: true, maxGeneration: 3 },
    }),
    /behind authoritative latest generation \(3\)/i
  );

  // Unknown authoritative generation (API outage) also fails closed when allowBaselineInit is false!
  assert.throws(
    () => prepareNextDelivery(structuredClone(staleRestoredSnapshot), issue, [comment], () => {}, {
      allowBaselineInit: false,
      authoritativeGeneration: { known: false, maxGeneration: 0, reason: 'api-timeout' },
    }),
    /Cannot establish authoritative latest cursor generation/i
  );

  // Explicit operator reconciliation (initialize_baseline=true) resets cursor above maxGeneration without resending!
  const reconciled = structuredClone(staleRestoredSnapshot);
  const res = prepareNextDelivery(reconciled, issue, [comment], () => {}, {
    allowBaselineInit: true,
    authoritativeGeneration: { known: true, maxGeneration: 3 },
  });
  assert.equal(res.status, 'baseline-initialized');
  assert.equal(res.hasPending, false);
  assert.equal(reconciled.generation, 4);
  assert.equal(reconciled.comments['1'], comment.updated_at);

  // B11-21: Outage (known=false) + stale non-empty cursor + initialize_baseline=true MUST fail closed
  // and NEVER queue a duplicate pending webhook!
  const outageRetry = structuredClone(staleRestoredSnapshot);
  assert.throws(
    () => prepareNextDelivery(outageRetry, issue, [comment], () => {}, {
      allowBaselineInit: true,
      authoritativeGeneration: { known: false, maxGeneration: 0, reason: 'api-503' },
    }),
    /refusing delivery or recovery on restored cursor/i
  );
  assert.equal(outageRetry.pending, undefined, 'Outage + stale cursor + initialize_baseline must never queue a pending webhook');
});

test('B12-24: established watcher rejects empty or all-expired authoritative generation inventory until explicit reconciliation', async () => {
  const { queryAuthoritativeMaxGeneration } = require('../feishu-upstream-watch.cjs');
  // 1. All-expired inventory query distinguishes expiredCount > 0 from fresh bootstrap.
  const expiredAuth = await queryAuthoritativeMaxGeneration({
    github: {
      rest: {
        actions: {
          listArtifactsForRepo: async () => ({
            data: {
              artifacts: [
                { name: 'upstream-5412-gen-2-pending-1-1', expired: true },
                { name: 'upstream-5412-gen-3-committed-1-1', expired: true },
              ],
            },
          }),
        },
      },
    },
    context: { repo: { owner: 'xykong', repo: 'flux-markdown' } },
  });
  assert.equal(expiredAuth.known, true);
  assert.equal(expiredAuth.maxGeneration, 0);
  assert.equal(expiredAuth.expiredCount, 2);
  assert.equal(expiredAuth.expiredMaxGeneration, 3);

  // 2. Established watcher with restored generation 1 and EMPTY generation inventory MUST fail closed!
  const staleState = { version: 1, generation: 1, metadata: JSON.stringify({ state: 'open', labels: ['hosting-request'], title: 'Hosting request' }), comments: {} };
  assert.throws(
    () => prepareNextDelivery(structuredClone(staleState), issue, [comment], () => {}, {
      allowBaselineInit: false,
      authoritativeGeneration: { known: true, maxGeneration: 0, activeCount: 0, expiredCount: 0, expiredMaxGeneration: 0 },
    }),
    /empty or all-expired/i
  );

  // 3. Established watcher with all-expired artifacts also fails closed!
  assert.throws(
    () => prepareNextDelivery(structuredClone(staleState), issue, [comment], () => {}, {
      allowBaselineInit: false,
      authoritativeGeneration: expiredAuth,
    }),
    /empty or all-expired/i
  );

  // 4. Explicit initialize_baseline=true reconciles above expiredMaxGeneration without re-queuing!
  const reconciled = structuredClone(staleState);
  const res = prepareNextDelivery(reconciled, issue, [comment], () => {}, {
    allowBaselineInit: true,
    authoritativeGeneration: expiredAuth,
  });
  assert.equal(res.status, 'baseline-initialized');
  assert.equal(res.hasPending, false);
  assert.equal(reconciled.generation, 4);
  assert.equal(reconciled.comments['1'], comment.updated_at);
});

test('B12-39: malformed structured pending updatedAt is rejected without clearing pending or advancing cursor', async () => {
  const malformedState = {
    version: 1,
    generation: 2,
    metadata: JSON.stringify({ state: 'open', labels: ['hosting-request'], title: 'Hosting request' }),
    comments: {},
    pending: {
      url: comment.html_url,
      text: 'Comment pending',
      nextState: { commentId: '1', updatedAt: 'unknown' },
    },
  };
  assert.throws(
    () => prepareNextDelivery(malformedState, issue, [comment], () => {}, { resolvePending: 'delivered', ...pendingTarget(malformedState) }),
    /malformed cursor transition/i
  );
  assert.ok(malformedState.pending, 'Malformed structured pending must be retained for recovery');
  assert.equal(malformedState.comments['1'], undefined);

  await assert.rejects(
    deliverPending(malformedState, async () => { throw new Error('must not send'); }, () => {}),
    /lacks a valid cursor transition/i
  );
  assert.ok(malformedState.pending);

  // Valid non-Z ISO timestamp is canonicalized to UTC Z on delivered clear!
  const tzState = {};
  prepareNextDelivery(tzState, issue, [], () => {}, { allowBaselineInit: true });
  tzState.pending = {
    url: comment.html_url,
    text: 'Comment pending',
    nextState: { commentId: '1', updatedAt: '2026-11-12T08:00:00+08:00', contentSha256: commentContentDigest(comment) },
  };
  const res = prepareNextDelivery(tzState, issue, [comment], () => {}, { resolvePending: 'delivered', ...pendingTarget(tzState) });
  assert.equal(res.status, 'pending-resolved');
  assert.equal(res.persisted, true);
  assert.equal(tzState.pending, undefined);
  assert.equal(tzState.comments['1'], '2026-11-12T00:00:00Z');
});

test('B13-26: structured pending rejects mismatched commentId/URL anchor, leading zeros, and wrong eventKind', async () => {
  const baseState = {
    version: 1,
    generation: 2,
    metadata: JSON.stringify({ state: 'open', labels: ['hosting-request'], title: 'Hosting request' }),
    comments: {},
  };

  // 1. Mismatched commentId (43) vs URL anchor (#issuecomment-42) MUST fail closed on retry, delivered, and deliverPending!
  const mismatch = structuredClone(baseState);
  mismatch.pending = {
    eventKind: 'comment_created',
    url: 'https://github.com/xykong/flux-markdown/issues/5412#issuecomment-42',
    text: 'About comment 42',
    nextState: { commentId: '43', updatedAt: '2026-11-12T00:00:00Z' },
  };
  assert.throws(() => prepareNextDelivery(mismatch, issue, [comment], () => {}, { resolvePending: 'retry' }));
  assert.throws(() => prepareNextDelivery(mismatch, issue, [comment], () => {}, { resolvePending: 'delivered' }));
  await assert.rejects(deliverPending(mismatch, async () => { throw new Error('must not send'); }, () => {}));
  assert.ok(mismatch.pending, 'Mismatched pending record must be preserved for recovery');

  // 2. Leading-zero commentId ("042") rejected!
  const leadingZero = structuredClone(baseState);
  leadingZero.pending = {
    eventKind: 'comment_created',
    url: 'https://github.com/xykong/flux-markdown/issues/5412#issuecomment-42',
    text: 'About comment 42',
    nextState: { commentId: '042', updatedAt: '2026-11-12T00:00:00Z' },
  };
  assert.throws(() => prepareNextDelivery(leadingZero, issue, [comment], () => {}, { resolvePending: 'retry' }));
  await assert.rejects(deliverPending(leadingZero, async () => { throw new Error('must not send'); }, () => {}));

  // 3. Wrong eventKind (issue_updated on a comment transition) rejected!
  const wrongKind = structuredClone(baseState);
  wrongKind.pending = {
    eventKind: 'issue_updated',
    url: 'https://github.com/xykong/flux-markdown/issues/5412#issuecomment-1',
    text: 'About comment 1',
    nextState: { commentId: '1', updatedAt: '2026-11-12T00:00:00Z' },
  };
  assert.throws(() => prepareNextDelivery(wrongKind, issue, [comment], () => {}, { resolvePending: 'retry' }));
});

test('B13-27: mixed active + higher expired generation inventory enforces max observed floor on stale check, baseline init, and advance', async () => {
  const mixedAuth = {
    known: true,
    maxGeneration: 3,
    expiredMaxGeneration: 5,
    activeCount: 1,
    expiredCount: 1,
    latestArtifact: 'upstream-5412-gen-3-committed-1-1',
  };
  const restoredBehind = {
    version: 1,
    generation: 3,
    metadata: JSON.stringify({ state: 'open', labels: ['hosting-request'], title: 'Hosting request' }),
    comments: {},
  };

  // 1. Restored generation 3 trails expired generation 5 -> MUST block automatic delivery!
  assert.throws(
    () => prepareNextDelivery(structuredClone(restoredBehind), issue, [comment], () => {}, {
      allowBaselineInit: false,
      authoritativeGeneration: mixedAuth,
    }),
    /behind authoritative latest generation \(5\)/i
  );

  // 2. Explicit initialize_baseline=true reconciles above max(3, 5)=5 -> generation 6!
  const baselineRec = structuredClone(restoredBehind);
  const resBase = prepareNextDelivery(baselineRec, issue, [comment], () => {}, {
    allowBaselineInit: true,
    authoritativeGeneration: mixedAuth,
  });
  assert.equal(resBase.status, 'baseline-initialized');
  assert.equal(baselineRec.generation, 6);

  // 3. Even a state already at generation 5 advances above effectiveFloor(5) -> generation 6 on new event!
  const atFloor = structuredClone(restoredBehind);
  atFloor.generation = 5;
  const resEvent = prepareNextDelivery(atFloor, issue, [comment], () => {}, {
    allowBaselineInit: false,
    authoritativeGeneration: mixedAuth,
  });
  assert.equal(resEvent.status, 'pending-prepared');
  assert.equal(atFloor.generation, 6);
});

test('B14-06: initialize_baseline=true combined with resolve_pending=retry on stale state is rejected without promoting obsolete cursor', async () => {
  const issue = {
    title: 'Hosting request',
    state: 'open',
    labels: [{ name: 'hosting-request' }],
    html_url: 'https://github.com/jenkins-infra/repository-permissions-updater/issues/5412',
  };
  const c1 = { id: 1, user: { login: 'u1' }, body: 'first', updated_at: '2026-04-12T01:00:00Z', html_url: 'https://github.com/jenkins-infra/repository-permissions-updater/issues/5412#issuecomment-1' };
  const c2 = { id: 2, user: { login: 'u2' }, body: 'second', updated_at: '2026-04-12T02:00:00Z', html_url: 'https://github.com/jenkins-infra/repository-permissions-updater/issues/5412#issuecomment-2' };
  const sent = [];

  // Stale generation 2 restored with comment 1 pending, while authoritative floor is 5 (both c1 and c2 already delivered).
  const staleState = {
    version: 1,
    generation: 2,
    metadata: JSON.stringify({ state: 'open', labels: ['hosting-request'], title: 'Hosting request' }),
    comments: {},
    pending: {
      eventKind: 'comment_created',
      action: 'created',
      url: c1.html_url,
      body: 'first',
      text: 'first\n' + c1.html_url,
      nextState: { commentId: '1', updatedAt: c1.updated_at },
    },
  };

  assert.throws(
    () => prepareNextDelivery(structuredClone(staleState), issue, [c1, c2], () => {}, {
      allowBaselineInit: true,
      resolvePending: 'retry',
      authoritativeGeneration: { known: true, maxGeneration: 5, expiredMaxGeneration: 0, expiredCount: 0, artifactCount: 1 },
    }),
    /Refusing to combine initialize_baseline=true with resolve_pending=retry/i
  );

  // Clean baseline rebuild (initialize_baseline=true, resolve_pending=none) advances generation above 5
  // and commits both comments so the next automatic run sends NOTHING!
  const rebuilt = structuredClone(staleState);
  const res = prepareNextDelivery(rebuilt, issue, [c1, c2], () => {}, {
    allowBaselineInit: true,
    resolvePending: 'none',
    authoritativeGeneration: { known: true, maxGeneration: 5, expiredMaxGeneration: 0, expiredCount: 0, artifactCount: 1 },
  });
  assert.equal(res.status, 'baseline-initialized');
  assert.equal(rebuilt.generation, 6);
  const autoNext = await reconcile(rebuilt, issue, [c1, c2], async (text) => sent.push(text), () => {}, {
    allowBaselineInit: false,
    authoritativeGeneration: { known: true, maxGeneration: 6, expiredMaxGeneration: 0, expiredCount: 0, artifactCount: 1 },
  });
  assert.equal(autoNext.status, 'up-to-date');
  assert.deepEqual(sent, []);
});

test('B15-36: runPrepare with pristine v1 fixtures enforces authoritativeGeneration and supports reconciled v1 migration preserving unseen comments', async () => {
  const { runPrepare } = require('../feishu-upstream-watch.cjs');
  const issue = {
    title: 'Hosting request',
    state: 'open',
    state_reason: null,
    labels: [{ name: 'hosting-request' }],
    html_url: 'https://github.com/jenkins-infra/repository-permissions-updater/issues/5412',
  };
  const newComment = {
    id: 9,
    user: { login: 'maintainer' },
    body: 'Please verify new comment 9',
    updated_at: '2026-11-15T10:00:00Z',
    html_url: 'https://github.com/jenkins-infra/repository-permissions-updater/issues/5412#issuecomment-9',
  };

  function makePristineV1() {
    return {
      version: 1,
      metadata: JSON.stringify([issue.title, issue.state, issue.state_reason, ['hosting-request']]),
      comments: {},
    };
  }

  function makeHarness({ artifacts = [], comments = [newComment], initialState, inputs = {}, failArtifacts = false }) {
    let stored = structuredClone(initialState);
    const outputs = {};
    const logs = [];
    const github = {
      rest: {
        issues: {
          get: async () => ({ data: issue }),
          listComments: () => {},
        },
        actions: {
          listArtifactsForRepo: async () => {
            if (failArtifacts) throw new Error('API 503 unavailable');
            return { data: { artifacts } };
          },
        },
      },
      paginate: async (fn) => {
        if (fn === github.rest.issues.listComments) return comments;
        if (fn === github.rest.actions.listArtifactsForRepo) {
          if (failArtifacts) throw new Error('API 503 unavailable');
          return artifacts;
        }
        return [];
      },
    };
    const context = { repo: { owner: 'xykong', repo: 'flux-markdown' }, payload: { inputs } };
    const core = {
      setOutput: (k, v) => { outputs[k] = v; },
      info: (m) => logs.push(m),
      warning: (m) => logs.push(m),
    };
    const stateStore = {
      read: () => structuredClone(stored),
      write: (next) => { stored = structuredClone(next); },
      get: () => stored,
    };
    return { github, context, core, stateStore, outputs, logs };
  }

  const prevMatched = process.env.UPSTREAM_CACHE_MATCHED_KEY;
  process.env.UPSTREAM_CACHE_MATCHED_KEY = 'upstream-5412-v1-abc';
  try {
    // 1. Pristine v1 + empty generation inventory WITHOUT explicit flag -> refuses automatic delivery AND surfaces unseen comment ID 9!
    const hEmpty = makeHarness({ artifacts: [], initialState: makePristineV1(), inputs: {} });
    await assert.rejects(
      () => runPrepare(hEmpty),
      (err) => {
        assert.match(err.message, /Unseen local v1 deltas detected \(comments=\[9\]/i);
        assert.match(err.message, /reconcile_v1_migration=true/i);
        return true;
      }
    );

    // 2. Pristine v1 + unavailable inventory -> refuses even WITH reconcile_v1_migration=true!
    const hUnavail = makeHarness({ failArtifacts: true, initialState: makePristineV1(), inputs: { reconcile_v1_migration: 'true' } });
    await assert.rejects(() => runPrepare(hUnavail), /Cannot establish authoritative latest cursor generation/i);

    // 3. Pristine v1 + positive generation floor -> refuses even WITH reconcile_v1_migration=true (never bypasses v2 floor)!
    const hFloor = makeHarness({
      artifacts: [{ name: 'upstream-5412-gen-3-committed-100-1', expired: false }],
      initialState: makePristineV1(),
      inputs: { reconcile_v1_migration: 'true' },
    });
    await assert.rejects(() => runPrepare(hFloor), /behind authoritative latest generation \(3\)/i);

    // 4. Pristine v1 + genuinely empty inventory + explicit reconcile_v1_migration=true -> preserves & queues unseen comment 9!
    const hMigNew = makeHarness({
      artifacts: [],
      comments: [newComment],
      initialState: makePristineV1(),
      inputs: { reconcile_v1_migration: 'true' },
    });
    const resNew = await runPrepare(hMigNew);
    assert.equal(resNew.status, 'pending-prepared');
    assert.equal(resNew.hasPending, true);
    assert.equal(resNew.url, newComment.html_url);
    assert.equal(hMigNew.outputs.has_pending, 'true');
    assert.equal(hMigNew.outputs.generation, '1');
    assert.equal(hMigNew.stateStore.get().pending.url, newComment.html_url);

    // 5. Independent pristine v1 + no new comments + explicit reconcile_v1_migration=true -> checkpoints clean migrated-v1!
    const hMigClean = makeHarness({
      artifacts: [],
      comments: [],
      initialState: makePristineV1(),
      inputs: { reconcile_v1_migration: 'true' },
    });
    const resClean = await runPrepare(hMigClean);
    assert.equal(resClean.status, 'migrated-v1');
    assert.equal(resClean.hasPending, false);
    assert.equal(hMigClean.outputs.generation, '1');

    // 6. Combining reconcile_v1_migration=true with initialize_baseline=true -> rejected!
    const hCombo = makeHarness({
      artifacts: [],
      initialState: makePristineV1(),
      inputs: { reconcile_v1_migration: 'true', initialize_baseline: 'true' },
    });
    await assert.rejects(() => runPrepare(hCombo), /Refusing to combine reconcile_v1_migration=true with initialize_baseline=true/i);
  } finally {
    if (prevMatched === undefined) delete process.env.UPSTREAM_CACHE_MATCHED_KEY;
    else process.env.UPSTREAM_CACHE_MATCHED_KEY = prevMatched;
  }
});

test('B17-21: cache miss + artifact inventory outage rejects initialize_baseline=true instead of saving stale generation 1', () => {
  const issue = {
    title: 'Hosting request',
    state: 'open',
    state_reason: null,
    labels: [{ name: 'hosting-request' }],
    html_url: 'https://github.com/jenkins-infra/repository-permissions-updater/issues/5412',
  };
  const comment = {
    id: 101,
    user: { login: 'maintainer' },
    body: 'Comment 101',
    updated_at: '2026-12-20T10:00:00Z',
    html_url: 'https://github.com/jenkins-infra/repository-permissions-updater/issues/5412#issuecomment-101',
  };
  // Call 1: cache miss + known:false + initialize_baseline=true MUST throw and NOT save generation 1!
  const emptyState = {};
  let savedCount = 0;
  assert.throws(
    () => prepareNextDelivery(emptyState, issue, [comment], () => { savedCount += 1; }, {
      allowBaselineInit: true,
      authoritativeGeneration: { known: false, maxGeneration: 0, expiredMaxGeneration: 0, expiredCount: 0, reason: 'api-503' },
    }),
    /refusing baseline initialization while authoritative generation inventory is unavailable/i
  );
  assert.equal(savedCount, 0);
  assert.equal(emptyState.version, undefined);
  assert.equal(emptyState.generation, undefined);

  // Call 2: once authoritative inventory recovers (known:true, maxGeneration:7), initialize_baseline=true
  // advances above 7 -> generation 8, and the next ordinary run at maxGeneration=8 succeeds cleanly!
  const initRes = prepareNextDelivery(emptyState, issue, [comment], () => { savedCount += 1; }, {
    allowBaselineInit: true,
    authoritativeGeneration: { known: true, maxGeneration: 7, expiredMaxGeneration: 0, expiredCount: 0 },
  });
  assert.equal(initRes.status, 'baseline-initialized');
  assert.equal(initRes.generation, 8);
  assert.equal(savedCount, 1);

  const nextRes = prepareNextDelivery(emptyState, issue, [comment], () => { savedCount += 1; }, {
    allowBaselineInit: false,
    authoritativeGeneration: { known: true, maxGeneration: 8, expiredMaxGeneration: 0, expiredCount: 0 },
  });
  assert.equal(nextRes.status, 'up-to-date');
});

test('B20-14: explicit initialize_baseline=true with resolve_pending=none on a current cursor absorbs new comment and metadata change without sending', async () => {
  const { runPrepare } = require('../feishu-upstream-watch.cjs');
  const newComment = {
    id: 202,
    body: 'New upstream comment',
    updated_at: '2026-12-23T01:00:00Z',
    user: { login: 'maintainer' },
    html_url: issue.html_url + '#issuecomment-202',
  };
  const updatedIssue = { ...issue, title: 'Updated Hosting request', state: 'closed' };
  let stored = {
    version: 1,
    generation: 7,
    metadata: JSON.stringify([issue.title, issue.state, null, ['hosting-request']]),
    comments: { [comment.id]: comment.updated_at },
  };
  const outputs = {};
  const sent = [];
  const res = await runPrepare({
    github: {
      rest: {
        issues: {
          get: async () => ({ data: updatedIssue }),
          listComments: () => {},
        },
        actions: {
          listArtifactsForRepo: () => {},
        },
      },
      paginate: async (fn) => {
        if (fn && fn.name === 'listComments') return [comment, newComment];
        return [{
          name: 'upstream-5412-gen-7-committed',
          expired: false,
          created_at: '2026-12-22T00:00:00Z',
          expires_at: '2027-03-22T00:00:00Z',
        }];
      },
    },
    context: {
      repo: { owner: 'xykong', repo: 'flux-markdown' },
      payload: { inputs: { initialize_baseline: 'true', resolve_pending: 'none' } },
    },
    core: {
      setOutput: (k, v) => { outputs[k] = v; },
      info: () => {},
    },
    stateStore: {
      read: () => structuredClone(stored),
      write: (s) => { stored = structuredClone(s); },
    },
    sendImpl: async (payload) => { sent.push(payload); },
  });

  assert.equal(res.status, 'baseline-initialized');
  assert.equal(res.hasPending, false);
  assert.equal(res.generation, 8);
  assert.equal(outputs.has_pending, 'false');
  assert.equal(outputs.state_status, 'baseline-initialized');
  assert.equal(sent.length, 0, 'No notification may be sent during explicit baseline reset');
  assert.equal(stored.pending, undefined, 'No deliverable pending state may remain after reset');
  assert.equal(stored.comments[newComment.id], newComment.updated_at, 'New comment must be absorbed into reset baseline');
  assert.match(stored.metadata, /Updated Hosting request/, 'Metadata delta must be absorbed into reset baseline');
});

test('B27-24: pendingId binds body, actor, and issueTitle so tampering saved pending fails before send, save, or cursor advance', async () => {
  const baseState = {
    version: 1,
    generation: 2,
    metadata: JSON.stringify([issue.title, issue.state, null, ['hosting-request']]),
    comments: {},
  };
  let savedCount = 0;
  const prep = prepareNextDelivery(baseState, issue, [comment], () => { savedCount++; });
  assert.equal(prep.status, 'pending-prepared');
  assert.ok(baseState.pending && baseState.pending.pendingId);
  const origId = baseState.pending.pendingId;

  for (const [field, newVal] of [
    ['body', 'tampered outbound body'],
    ['actor', 'spoofed-actor'],
    ['issueTitle', 'Tampered issue title'],
  ]) {
    const tampered = structuredClone(baseState);
    tampered.pending[field] = newVal;
    assert.notEqual(
      computePendingTransitionId(tampered.pending),
      origId,
      `Changing ${field} must change computePendingTransitionId`
    );

    let sentCalls = 0;
    let deliverSaves = 0;
    await assert.rejects(
      () => deliverPending(tampered, async () => { sentCalls++; }, () => { deliverSaves++; }),
      /integrity mismatch/i,
      `deliverPending must reject tampered ${field} before sending`
    );
    assert.equal(sentCalls, 0);
    assert.equal(deliverSaves, 0);
    assert.equal(tampered.comments[String(comment.id)], undefined, 'Cursor must not advance on tampered pending');

    let resolveSaves = 0;
    assert.throws(
      () => prepareNextDelivery(tampered, issue, [comment], () => { resolveSaves++; }, {
        allowBaselineInit: false,
        resolvePending: 'retry',
        expectedPendingGeneration: String(tampered.generation),
        expectedPendingId: origId,
      }),
      /integrity mismatch/i,
      `resolve_pending=retry must reject tampered ${field}`
    );
    assert.equal(resolveSaves, 0);
  }
});

test('B27-42: malformed stored metadata fails closed and semantically identical formatted metadata does not trigger spurious updates', () => {
  for (const badMeta of ['{', '["only-two","open"]', '["Title",123,null,[]]', '"plain-string"']) {
    const badState = {
      version: 1,
      generation: 3,
      metadata: badMeta,
      comments: { '1': comment.updated_at },
    };
    let saves = 0;
    assert.throws(
      () => prepareNextDelivery(badState, issue, [comment], () => { saves++; }),
      /Malformed|Invalid/i,
      `Malformed stored metadata ${JSON.stringify(badMeta)} must fail closed`
    );
    assert.equal(saves, 0);
    assert.equal(badState.pending, undefined);
  }

  // Semantically identical differently formatted 4-element tuple (extra spacing, unsorted labels) compares equal!
  const multiLabelIssue = {
    ...issue,
    labels: [{ name: 'zeta' }, { name: 'alpha' }],
  };
  const formattedState = {
    version: 1,
    generation: 3,
    metadata: '[\n  "Hosting request",\n  "open",\n  null,\n  ["zeta", "alpha"]\n]',
    comments: {},
  };
  const res = prepareNextDelivery(formattedState, multiLabelIssue, [], () => {}, { allowBaselineInit: false });
  assert.equal(res.status, 'up-to-date');
  assert.equal(res.hasPending, false);
});

test('B28-24: legacy URL-only and digestless structured delivered resolution never silently absorbs same-second edit B', async () => {
  const commentA = { ...comment, id: 77, body: 'Version A', updated_at: '2026-12-24T10:00:00Z', html_url: `${issue.html_url}#issuecomment-77` };
  const commentB = { ...commentA, body: 'Version B edited in same second' };
  const digestA = commentContentDigest(commentA);
  const digestB = commentContentDigest(commentB);
  assert.notEqual(digestA, digestB);
  const meta = JSON.stringify([issue.title, issue.state, null, ['hosting-request']]);

  // 1. Legacy URL-only pending: omitting digest at same timestamp must fail requesting content confirmation.
  const urlPendingNoDigest = { version: 1, generation: 2, metadata: meta, comments: {}, pending: commentA.html_url };
  assert.throws(
    () => prepareNextDelivery(urlPendingNoDigest, issue, [commentB], () => {}, {
      allowBaselineInit: false,
      resolvePending: 'delivered',
      ...pendingTarget(urlPendingNoDigest),
      legacyCursor: `comment:77:${commentA.updated_at}`,
    }),
    /without a content digest/i
  );
  assert.equal(urlPendingNoDigest.pending, commentA.html_url, 'Ambiguous legacy pending must stay intact');

  // 2. Legacy URL-only pending resolved with A's exact digest when upstream now holds B at same timestamp -> queues B!
  const urlPendingA = { version: 1, generation: 2, metadata: meta, comments: {}, pending: commentA.html_url };
  const resQueueB = prepareNextDelivery(urlPendingA, issue, [commentB], () => {}, {
    allowBaselineInit: false,
    resolvePending: 'delivered',
    ...pendingTarget(urlPendingA),
    legacyCursor: `comment:77:${commentA.updated_at}:${digestA}`,
  });
  assert.equal(resQueueB.status, 'pending-prepared');
  assert.equal(resQueueB.hasPending, true);
  assert.equal(urlPendingA.pending.eventKind, 'comment_edited');
  assert.match(urlPendingA.pending.text, /Version B edited in same second/);

  // 3. Matching digest (A delivered, upstream still A) -> idempotent up-to-date!
  const urlPendingMatch = { version: 1, generation: 2, metadata: meta, comments: {}, pending: commentA.html_url };
  const resMatch = prepareNextDelivery(urlPendingMatch, issue, [commentA], () => {}, {
    allowBaselineInit: false,
    resolvePending: 'delivered',
    ...pendingTarget(urlPendingMatch),
    legacyCursor: `comment:77:${commentA.updated_at}:${digestA}`,
  });
  assert.equal(resMatch.status, 'pending-resolved');
  assert.equal(resMatch.persisted, true);
  assert.equal(resMatch.hasPending, false);
  assert.equal(urlPendingMatch.commentDigests['77'], digestA);
  const resIdempotent = prepareNextDelivery(urlPendingMatch, issue, [commentA], () => {}, { allowBaselineInit: false });
  assert.equal(resIdempotent.status, 'up-to-date');

  // 4. Digestless structured pending resolved via deliverPending marks timestamp unverified so same-second edit B is NEVER silently absorbed!
  const structDigestless = {
    version: 1,
    generation: 2,
    metadata: meta,
    comments: {},
    pending: { url: commentA.html_url, text: 'Version A', eventKind: 'comment_created', nextState: { commentId: '77', updatedAt: commentA.updated_at } },
  };
  await deliverPending(structDigestless, async () => {}, () => {});
  assert.throws(
    () => prepareNextDelivery(structDigestless, issue, [commentB], () => {}, { allowBaselineInit: false }),
    /without a content digest/i
  );
});

test('B29-13: initialize_baseline=true rejects every non-none resolve_pending (including delivered and reprepare) on current generation', () => {
  const issue = {
    title: 'Parameter Foundry #5412',
    state: 'open',
    state_reason: null,
    labels: [{ name: 'hosting-request' }],
    html_url: 'https://github.com/jenkins-infra/repository-permissions-updater/issues/5412',
  };
  const comment1 = {
    id: 1,
    body: 'First comment',
    updated_at: '2026-12-20T00:00:00Z',
    user: { login: 'alice' },
    html_url: `${issue.html_url}#issuecomment-1`,
  };
  const comment2 = {
    id: 2,
    body: 'Second unseen comment',
    updated_at: '2026-12-21T00:00:00Z',
    user: { login: 'bob' },
    html_url: `${issue.html_url}#issuecomment-2`,
  };
  const meta = JSON.stringify([issue.title, issue.state, null, ['hosting-request']]);

  for (const mode of ['delivered', 'reprepare', 'retry', 'skipped']) {
    let saved = 0;
    const state = {
      version: 1,
      generation: 5,
      metadata: meta,
      comments: {},
      commentDigests: {},
      pending: {
        eventKind: 'comment_created',
        action: 'created',
        url: comment1.html_url,
        body: 'Pending 1',
        text: `Pending 1\n${comment1.html_url}`,
        issueTitle: issue.title,
        nextState: { commentId: '1', updatedAt: comment1.updated_at, contentSha256: commentContentDigest(comment1) },
      },
    };
    state.pending.pendingId = computePendingTransitionId(state.pending);
    const snapshotBefore = JSON.stringify(state);

    assert.throws(
      () => prepareNextDelivery(state, issue, [comment1, comment2], () => { saved++; }, {
        allowBaselineInit: true,
        resolvePending: mode,
        expectedPendingGeneration: '5',
        expectedPendingId: state.pending.pendingId,
        authoritativeGeneration: { known: true, maxGeneration: 5, expiredMaxGeneration: 0, expiredCount: 0 },
      }),
      /requires resolve_pending=none/i,
      `initialize_baseline=true must reject resolve_pending=${mode} on current generation`
    );
    assert.equal(saved, 0, `No state save may occur when rejecting resolve_pending=${mode}`);
    assert.equal(JSON.stringify(state), snapshotBefore, `State must remain unmodified when rejecting resolve_pending=${mode}`);
  }
});

test('B29-25: upstream watch comment truncation preserves emoji at code point 700 without lone surrogates', () => {
  const issue = {
    title: 'Parameter Foundry #5412',
    state: 'open',
    state_reason: null,
    labels: [{ name: 'hosting-request' }],
    html_url: 'https://github.com/jenkins-infra/repository-permissions-updater/issues/5412',
  };
  const meta = JSON.stringify([issue.title, issue.state, null, ['hosting-request']]);
  const comment = {
    id: 42,
    body: 'x'.repeat(699) + '🔥' + 'overflow',
    updated_at: '2026-12-22T00:00:00Z',
    user: { login: 'carol' },
    html_url: `${issue.html_url}#issuecomment-42`,
  };
  const state = { version: 1, generation: 1, metadata: meta, comments: {}, commentDigests: {} };
  const res = prepareNextDelivery(state, issue, [comment], () => {}, { allowBaselineInit: false });
  assert.equal(res.status, 'pending-prepared');
  assert.equal(state.pending.body.isWellFormed(), true, 'pending.body must be well-formed UTF-16');
  assert.equal(state.pending.text.isWellFormed(), true, 'pending.text must be well-formed UTF-16');
  assert.ok(state.pending.body.includes('x'.repeat(699) + '🔥'), 'Emoji at code point 700 must remain intact');
  assert.ok(!state.pending.body.includes('overflow'), 'Characters beyond code point 700 must be truncated');
});

test('B31-27: upstream watch canonicalizes duplicate comment IDs and rejects conflicting equal-timestamp versions', async () => {
  const issue = {
    title: 'Parameter Foundry #5412',
    state: 'open',
    state_reason: null,
    labels: [{ name: 'hosting-request' }],
    html_url: 'https://github.com/jenkins-infra/repository-permissions-updater/issues/5412',
  };
  const meta = JSON.stringify([issue.title, issue.state, null, ['hosting-request']]);

  // 1. Conflicting equal-timestamp duplicate records MUST fail closed before saving or sending!
  const conflictComments = [
    {
      id: 77,
      body: 'v1 body',
      updated_at: '2026-12-22T10:00:00Z',
      user: { login: 'alice' },
      html_url: `${issue.html_url}#issuecomment-77`,
    },
    {
      id: 77,
      body: 'v2 body',
      updated_at: '2026-12-22T10:00:00Z',
      user: { login: 'alice' },
      html_url: `${issue.html_url}#issuecomment-77`,
    },
  ];
  const state1 = { version: 1, generation: 1, metadata: meta, comments: {}, commentDigests: {} };
  const snap1 = JSON.stringify(state1);
  let saves1 = 0;
  let sends1 = 0;
  await assert.rejects(
    () => reconcile(state1, issue, conflictComments, async () => { sends1++; }, () => { saves1++; }, { allowBaselineInit: false }),
    /Conflicting duplicate upstream records for comment #77/i
  );
  assert.equal(saves1, 0);
  assert.equal(sends1, 0);
  assert.equal(JSON.stringify(state1), snap1);

  // 2. Exact duplicates collapse cleanly and deliver ONCE!
  const dupComments = [conflictComments[0], { ...conflictComments[0] }];
  const state2 = { version: 1, generation: 1, metadata: meta, comments: {}, commentDigests: {} };
  let sends2 = 0;
  const res2 = await reconcile(state2, issue, dupComments, async () => { sends2++; }, () => {}, { allowBaselineInit: false });
  assert.equal(res2.status, 'up-to-date');
  assert.equal(sends2, 1);

  // 3. Same ID with newer timestamp picks newer revision once and converges!
  const newerComments = [
    conflictComments[0],
    { ...conflictComments[0], body: 'v2 newer', updated_at: '2026-12-22T10:05:00Z' },
  ];
  const state3 = { version: 1, generation: 1, metadata: meta, comments: {}, commentDigests: {} };
  const sentBodies = [];
  const res3 = await reconcile(state3, issue, newerComments, async (txt) => { sentBodies.push(txt); }, () => {}, { allowBaselineInit: false });
  assert.equal(res3.status, 'up-to-date');
  assert.equal(sentBodies.length, 1);
  assert.ok(sentBodies[0].includes('v2 newer'));
});

test('B31-28: upstream watch fails closed without mutating state on malformed or contradictory unverifiedCommentTimestamps', () => {
  const issue = {
    title: 'Parameter Foundry #5412',
    state: 'open',
    state_reason: null,
    labels: [{ name: 'hosting-request' }],
    html_url: 'https://github.com/jenkins-infra/repository-permissions-updater/issues/5412',
  };
  const meta = JSON.stringify([issue.title, issue.state, null, ['hosting-request']]);
  const editedComment = {
    id: 88,
    body: 'same-second edited body',
    updated_at: '2026-12-22T12:00:00Z',
    user: { login: 'bob' },
    html_url: `${issue.html_url}#issuecomment-88`,
  };

  // Case 1: Array-shaped unverifiedCommentTimestamps MUST NOT silently fall through to migrated-digests!
  const badArrayState = {
    version: 1,
    generation: 2,
    metadata: meta,
    comments: { '88': '2026-12-22T12:00:00Z' },
    unverifiedCommentTimestamps: ['2026-12-22T12:00:00Z'],
  };
  const beforeArray = JSON.stringify(badArrayState);
  let saves = 0;
  assert.throws(
    () => prepareNextDelivery(badArrayState, issue, [editedComment], () => { saves++; }, { allowBaselineInit: false }),
    /unverifiedCommentTimestamps.*plain object/i
  );
  assert.equal(saves, 0);
  assert.equal(JSON.stringify(badArrayState), beforeArray);

  // Case 2: Mismatched timestamp in unverifiedCommentTimestamps vs comments[88] MUST throw without mutation!
  const mismatchedState = {
    version: 1,
    generation: 2,
    metadata: meta,
    comments: { '88': '2026-12-22T12:00:00Z' },
    unverifiedCommentTimestamps: { '88': '2026-12-22T11:59:59Z' },
  };
  const beforeMismatch = JSON.stringify(mismatchedState);
  assert.throws(
    () => prepareNextDelivery(mismatchedState, issue, [editedComment], () => { saves++; }, { allowBaselineInit: false }),
    /Contradictory unverifiedCommentTimestamps/i
  );
  assert.equal(saves, 0);
  assert.equal(JSON.stringify(mismatchedState), beforeMismatch);

  // Case 3: Present in BOTH commentDigests and unverifiedCommentTimestamps MUST throw without mutation!
  const dualState = {
    version: 1,
    generation: 2,
    metadata: meta,
    comments: { '88': '2026-12-22T12:00:00Z' },
    commentDigests: { '88': 'a'.repeat(64) },
    unverifiedCommentTimestamps: { '88': '2026-12-22T12:00:00Z' },
  };
  const beforeDual = JSON.stringify(dualState);
  assert.throws(
    () => prepareNextDelivery(dualState, issue, [editedComment], () => { saves++; }, { allowBaselineInit: false }),
    /both 'commentDigests' and 'unverifiedCommentTimestamps'/i
  );
  assert.equal(saves, 0);
  assert.equal(JSON.stringify(dualState), beforeDual);
});
