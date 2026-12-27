const { test } = require('node:test');
const assert = require('node:assert/strict');
const { createHmac } = require('node:crypto');
const { buildMessage, sendMessage, resolveTrustedReviewEvent } = require('../feishu-notify.cjs');

const repository = { full_name: 'xykong/flux-markdown', html_url: 'https://github.com/xykong/flux-markdown' };
const issue = { number: 7, title: 'A title', body: 'Details', html_url: `${repository.html_url}/issues/7` };
const base = { repository, sender: { login: 'reporter' }, action: 'opened', issue };

test('issue details, configured mention, and no accidental mentions from input', () => {
  const p = buildMessage('issues', { ...base, issue: { ...issue, body: '<at user_id="all">everyone</at>' } }, 'ou_example');
  assert.equal(p.msg_type, 'text');
  assert.match(p.content.text, /Issue #7 · 新建/);
  assert.match(p.content.text, /reporter/);
  assert.match(p.content.text, /<at user_id="ou_example">/);
  assert.doesNotMatch(p.content.text, /<at user_id="all">/);
  assert.match(p.content.text, /issues\/7/);
});

test('merge and fork PR notifications', () => {
  const p = buildMessage('pull_request_target', { ...base, action: 'closed', pull_request: { ...issue, merged: true, head: { repo: { fork: true } } } });
  assert.match(p.content.text, /PR #7 · 已合并/);
  assert.doesNotMatch(p.content.text, /<at/);
});

test('PR conversation comments retain comment permalink', () => {
  const p = buildMessage('issue_comment', { ...base, action: 'created', issue: { ...issue, pull_request: {} }, comment: { body: 'reply', html_url: `${issue.html_url}#issuecomment-1` } });
  assert.match(p.content.text, /PR #7 · 新评论/);
  assert.match(p.content.text, /reply/);
  assert.match(p.content.text, /#issuecomment-1/);
});

test('reviews, inline comments and manual smoke notification', () => {
  assert.match(buildMessage('pull_request_review', { ...base, pull_request: issue, review: { state: 'approved', body: 'LGTM' } }).content.text, /approved/);
  assert.match(buildMessage('pull_request_review_comment', { ...base, pull_request: issue, comment: { body: 'fix', path: 'a.swift', html_url: issue.html_url } }).content.text, /a.swift/);
  assert.match(buildMessage('workflow_dispatch', { repository }).content.text, /测试/);
});

test('body is bounded and invalid mention IDs are rejected', () => {
  assert.ok(buildMessage('issues', { ...base, issue: { ...issue, body: '😀'.repeat(40000) } }).content.text.length < 4500);
  assert.throws(() => buildMessage('issues', base, 'all'), /Open ID/);
});

test('signed payload and business status are checked', async () => {
  let sent;
  await sendMessage({ msg_type: 'text', content: { text: 'test' } }, { url: 'https://open.feishu.cn/open-apis/bot/v2/hook/example', secret: 'test-secret', now: () => 123000, fetchImpl: async (_, init) => { sent = JSON.parse(init.body); return { ok: true, json: async () => ({ code: 0 }) }; } });
  assert.equal(sent.timestamp, '123');
  assert.equal(sent.sign, createHmac('sha256', '123\ntest-secret').update('').digest('base64'));
  await assert.rejects(sendMessage({}, { url: 'https://open.feishu.cn/open-apis/bot/v2/hook/example', fetchImpl: async () => ({ ok: true, json: async () => ({ code: 19024 }) }) }), /19024/);
});

test('429 rate limits retry; 5xx, timeout and business errors do not auto-resend (B7-23)', async () => {
  let calls = 0;
  const opts = { url: 'https://open.feishu.cn/open-apis/bot/v2/hook/example', sleep: async () => {}, fetchImpl: async () => { calls++; return calls < 3 ? { ok: false, status: 429 } : { ok: true, json: async () => ({ StatusCode: 0 }) }; } };
  await sendMessage({}, opts);
  assert.equal(calls, 3);
  calls = 0;
  await assert.rejects(
    sendMessage({}, { ...opts, fetchImpl: async () => { calls++; return { ok: false, status: 503 }; } }),
    /HTTP 503; delivery unknown \(not automatically resent\)/
  );
  assert.equal(calls, 1, '5xx response must never be auto-resent because gateway may have accepted downstream');
  calls = 0;
  await assert.rejects(sendMessage({}, { ...opts, fetchImpl: async () => { calls++; throw new Error('secret URL'); } }), /network/);
  assert.equal(calls, 1);
});

test('resolveTrustedReviewEvent re-reads authoritative GitHub review and ignores forged artifact text', async () => {
  const run = {
    id: 9001,
    event: 'pull_request_review',
    repository: { full_name: 'xykong/flux-markdown' },
    pull_requests: [{ number: 12 }],
  };
  const event = {
    runId: 9001,
    eventName: 'pull_request_review',
    payload: {
      action: 'submitted',
      repository,
      sender: { login: 'spoofed-attacker' },
      pull_request: { number: 12, title: 'Spoofed title', html_url: `${repository.html_url}/pull/12` },
      review: { id: 555, state: 'approved', body: 'Spoofed body', html_url: `${repository.html_url}/pull/12#pullrequestreview-555` },
    },
  };
  const github = {
    rest: {
      pulls: {
        get: async () => ({ data: { number: 12, title: 'Real PR title', html_url: `${repository.html_url}/pull/12` } }),
        getReview: async () => ({
          data: {
            id: 555,
            user: { login: 'real-reviewer' },
            state: 'CHANGES_REQUESTED',
            body: 'Real review feedback',
            html_url: `${repository.html_url}/pull/12#pullrequestreview-555`,
          },
        }),
      },
    },
  };

  const resolved = await resolveTrustedReviewEvent({ run, event, expectedRepo: 'xykong/flux-markdown', github });
  assert.equal(resolved.payload.sender.login, 'real-reviewer');
  assert.equal(resolved.payload.pull_request.title, 'Real PR title');
  assert.equal(resolved.payload.review.state, 'CHANGES_REQUESTED');
  assert.equal(resolved.payload.review.body, 'Real review feedback');
});

test('resolveTrustedReviewEvent rejects mismatched PR/run/URL and handles deleted comment with unverified fallback', async () => {
  const run = {
    id: 9002,
    event: 'pull_request_review_comment',
    repository: { full_name: 'xykong/flux-markdown' },
    pull_requests: [{ number: 15 }],
  };
  const github = {
    rest: {
      pulls: {
        get: async ({ pull_number }) => ({ data: { number: pull_number, title: 'PR 15', html_url: `${repository.html_url}/pull/${pull_number}` } }),
        getReviewComment: async () => {
          const err = new Error('Not Found');
          err.status = 404;
          throw err;
        },
      },
    },
  };

  // Mismatched PR number vs workflow_run.pull_requests
  await assert.rejects(
    resolveTrustedReviewEvent({
      run,
      expectedRepo: 'xykong/flux-markdown',
      github,
      event: {
        runId: 9002,
        eventName: 'pull_request_review_comment',
        payload: {
          action: 'created',
          repository,
          pull_request: { number: 99, html_url: `${repository.html_url}/pull/99` },
          comment: { id: 10, html_url: `${repository.html_url}/pull/99#discussion_r10` },
        },
      },
    }),
    /not bound to workflow_run/
  );

  // Off-repo destination URL rejected
  await assert.rejects(
    resolveTrustedReviewEvent({
      run,
      expectedRepo: 'xykong/flux-markdown',
      github,
      event: {
        runId: 9002,
        eventName: 'pull_request_review_comment',
        payload: {
          action: 'created',
          repository,
          pull_request: { number: 15, html_url: `${repository.html_url}/pull/15` },
          comment: { id: 10, html_url: 'https://evil.example/phish' },
        },
      },
    }),
    /Untrusted destination URL/
  );

  // Deleted comment returns explicitly unverified fallback pointing only to verified PR URL
  const deletedRes = await resolveTrustedReviewEvent({
    run,
    expectedRepo: 'xykong/flux-markdown',
    github,
    event: {
      runId: 9002,
      eventName: 'pull_request_review_comment',
      payload: {
        action: 'deleted',
        repository,
        sender: { login: 'forged-user' },
        pull_request: { number: 15, html_url: `${repository.html_url}/pull/15` },
        comment: { id: 10, body: 'unverified text', html_url: `${repository.html_url}/pull/15#discussion_r10` },
      },
    },
  });
  assert.match(deletedRes.payload.sender.login, /unverified/);
  assert.equal(deletedRes.payload.comment.html_url, `${repository.html_url}/pull/15`);
  assert.doesNotMatch(deletedRes.payload.comment.body, /unverified text/);
});

test('dismissed PR review labels review author separately and only shows authoritative dismissal actor', async () => {
  const run = {
    id: 9003,
    event: 'pull_request_review',
    repository: { full_name: 'xykong/flux-markdown' },
    pull_requests: [{ number: 22 }],
  };
  const event = {
    runId: 9003,
    eventName: 'pull_request_review',
    payload: {
      action: 'dismissed',
      repository,
      sender: { login: 'untrusted-artifact-sender' },
      pull_request: { number: 22, title: 'PR 22', html_url: `${repository.html_url}/pull/22` },
      review: { id: 88, state: 'DISMISSED', html_url: `${repository.html_url}/pull/22#pullrequestreview-88` },
    },
  };

  // 1. Without timeline API: review author is labeled 审核作者, NEVER 操作者.
  const githubNoTimeline = {
    rest: {
      pulls: {
        get: async () => ({ data: { number: 22, title: 'PR 22', html_url: `${repository.html_url}/pull/22` } }),
        getReview: async () => ({
          data: { id: 88, user: { login: 'review-author' }, state: 'DISMISSED', body: 'Old review', html_url: `${repository.html_url}/pull/22#pullrequestreview-88` },
        }),
      },
    },
  };
  const resolvedNoActor = await resolveTrustedReviewEvent({ run, event, expectedRepo: 'xykong/flux-markdown', github: githubNoTimeline });
  const msgNoActor = buildMessage(resolvedNoActor.eventName, resolvedNoActor.payload).content.text;
  assert.match(msgNoActor, /审核 DISMISSED/);
  assert.match(msgNoActor, /审核作者：review-author/);
  assert.doesNotMatch(msgNoActor, /操作者：review-author/);
  assert.doesNotMatch(msgNoActor, /untrusted-artifact-sender/);

  // 2. With authoritative timeline review_dismissed event: both review author and distinct dismissal actor are shown accurately.
  const githubWithTimeline = {
    rest: {
      ...githubNoTimeline.rest,
      issues: {
        listEventsForTimeline: async () => ({
          data: [
            { event: 'review_dismissed', actor: { login: 'maintainer-dismisser' }, dismissed_review: { review_id: 88 } },
          ],
        }),
      },
    },
  };
  const resolvedWithActor = await resolveTrustedReviewEvent({ run, event, expectedRepo: 'xykong/flux-markdown', github: githubWithTimeline });
  const msgWithActor = buildMessage(resolvedWithActor.eventName, resolvedWithActor.payload).content.text;
  assert.match(msgWithActor, /审核作者：review-author/);
  assert.match(msgWithActor, /操作者：maintainer-dismisser/);

  // 3. P3-17: Dismissed review returning 404 must NEVER fabricate `审核作者：GitHub`.
  const githubDismissed404NoTimeline = {
    rest: {
      pulls: {
        get: async () => ({ data: { number: 22, title: 'PR 22', html_url: `${repository.html_url}/pull/22` } }),
        getReview: async () => {
          const err = new Error('Not Found');
          err.status = 404;
          throw err;
        },
      },
    },
  };
  const resolved404NoTimeline = await resolveTrustedReviewEvent({ run, event, expectedRepo: 'xykong/flux-markdown', github: githubDismissed404NoTimeline });
  const msg404NoTimeline = buildMessage(resolved404NoTimeline.eventName, resolved404NoTimeline.payload).content.text;
  assert.match(msg404NoTimeline, /审核 unverified/);
  assert.doesNotMatch(msg404NoTimeline, /审核作者：GitHub/);
  assert.match(msg404NoTimeline, /审核作者：未核实/);
  assert.doesNotMatch(msg404NoTimeline, /操作者：/);

  // 4. P3-17: Dismissed review returning 404 WITH matching timeline event lists authoritative dismissal actor without fabricating author.
  const githubDismissed404WithTimeline = {
    rest: {
      ...githubDismissed404NoTimeline.rest,
      issues: {
        listEventsForTimeline: async () => ({
          data: [
            { event: 'review_dismissed', actor: { login: 'maintainer-dismisser' }, dismissed_review: { review_id: 88 } },
          ],
        }),
      },
    },
  };
  const resolved404WithTimeline = await resolveTrustedReviewEvent({ run, event, expectedRepo: 'xykong/flux-markdown', github: githubDismissed404WithTimeline });
  const msg404WithTimeline = buildMessage(resolved404WithTimeline.eventName, resolved404WithTimeline.payload).content.text;
  assert.doesNotMatch(msg404WithTimeline, /审核作者：GitHub/);
  assert.match(msg404WithTimeline, /操作者：maintainer-dismisser/);
});

test('B5-22: review_dismissed timeline lookup paginates past the first 100 events in both normal and 404 paths', async () => {
  const run = {
    id: 999,
    event: 'pull_request_review',
    repository: { full_name: 'xykong/flux-markdown' },
    pull_requests: [{ number: 42 }],
  };
  const event = {
    eventName: 'pull_request_review',
    runId: 999,
    payload: {
      action: 'dismissed',
      repository: { full_name: 'xykong/flux-markdown' },
      pull_request: { number: 42 },
      review: { id: 188 },
    },
  };
  const requestedPages = [];
  const page1 = Array.from({ length: 100 }, (_, i) => ({ event: 'commented', id: i + 1 }));
  const page2 = [
    { event: 'review_dismissed', actor: { login: 'page2-dismisser' }, dismissed_review: { review_id: 188 } },
  ];
  const githubPaginated = {
    rest: {
      pulls: {
        get: async () => ({
          data: { number: 42, title: 'Big PR', html_url: 'https://github.com/xykong/flux-markdown/pull/42' },
        }),
        getReview: async () => ({
          data: {
            state: 'DISMISSED',
            user: { login: 'reviewer-alice' },
            body: 'Review body',
            html_url: 'https://github.com/xykong/flux-markdown/pull/42#pullrequestreview-188',
          },
        }),
      },
      issues: {
        listEventsForTimeline: async ({ page = 1 }) => {
          requestedPages.push(page);
          return { data: page === 1 ? page1 : page === 2 ? page2 : [] };
        },
      },
    },
  };
  const resolved = await resolveTrustedReviewEvent({ run, event, expectedRepo: 'xykong/flux-markdown', github: githubPaginated });
  assert.deepEqual(requestedPages, [1, 2]);
  const text = buildMessage(resolved.eventName, resolved.payload).content.text;
  assert.match(text, /审核作者：reviewer-alice/);
  assert.match(text, /操作者：page2-dismisser/);
});

test('B29-25: buildMessage truncates title and body at Unicode code point boundaries without splitting emoji', () => {
  const titleWithEmoji = 'a'.repeat(299) + '🎉' + 'tail';
  const bodyWithEmoji = 'b'.repeat(1199) + '🔥' + 'tail';
  const msg = buildMessage('issues', {
    action: 'opened',
    repository: { full_name: 'xykong/flux-markdown' },
    sender: { login: 'tester' },
    issue: {
      number: 99,
      title: titleWithEmoji,
      body: bodyWithEmoji,
      html_url: 'https://github.com/xykong/flux-markdown/issues/99',
    },
  });
  const text = msg.content.text;
  assert.equal(text.isWellFormed(), true, 'Notification text must never contain lone UTF-16 surrogates');
  assert.ok(text.includes('a'.repeat(299) + '🎉'), 'Title emoji at code point 300 must remain intact');
  assert.ok(text.includes('b'.repeat(1199) + '🔥'), 'Body emoji at code point 1200 must remain intact');
  assert.ok(!text.includes('tail'), 'Trailing content past the code point limit must be truncated');
});

test('B-18: PR review notifications distinguish submitted, edited, and dismissed actions while separating author from editor', async () => {
  const run = {
    id: 9010,
    event: 'pull_request_review',
    repository: { full_name: 'xykong/flux-markdown' },
    pull_requests: [{ number: 77 }],
  };
  const github = {
    rest: {
      pulls: {
        get: async () => ({ data: { number: 77, title: 'PR 77', html_url: `${repository.html_url}/pull/77` } }),
        getReview: async () => ({
          data: {
            id: 700,
            user: { login: 'original-reviewer' },
            state: 'APPROVED',
            body: 'Looks good',
            html_url: `${repository.html_url}/pull/77#pullrequestreview-700`,
          },
        }),
      },
      issues: {
        listEventsForTimeline: async () => ({
          data: [
            { event: 'review_dismissed', actor: { login: 'dismiss-maintainer' }, dismissed_review: { review_id: 700 } },
          ],
        }),
      },
    },
  };

  const makeResolvedText = async (action) => {
    const resolved = await resolveTrustedReviewEvent({
      run,
      expectedRepo: 'xykong/flux-markdown',
      github,
      event: {
        runId: 9010,
        eventName: 'pull_request_review',
        payload: {
          action,
          repository,
          sender: { login: 'untrusted-sender' },
          pull_request: { number: 77, html_url: `${repository.html_url}/pull/77` },
          review: { id: 700, html_url: `${repository.html_url}/pull/77#pullrequestreview-700` },
        },
      },
    });
    return buildMessage(resolved.eventName, resolved.payload).content.text;
  };

  const submittedMsg = await makeResolvedText('submitted');
  const editedMsg = await makeResolvedText('edited');
  const dismissedMsg = await makeResolvedText('dismissed');

  assert.notEqual(submittedMsg, editedMsg, 'submitted and edited review events must render distinct notification text');
  assert.notEqual(editedMsg, dismissedMsg, 'edited and dismissed review events must render distinct notification text');
  assert.match(submittedMsg, /审核 APPROVED（已提交）/);
  assert.match(editedMsg, /审核 APPROVED（已修改）/);
  assert.match(editedMsg, /审核作者：original-reviewer/);
  assert.match(editedMsg, /编辑者：未核实/);
  assert.doesNotMatch(editedMsg, /untrusted-sender/);
  assert.match(dismissedMsg, /审核 APPROVED（已驳回）/);
  assert.match(dismissedMsg, /审核作者：original-reviewer/);
  assert.match(dismissedMsg, /操作者：dismiss-maintainer/);
});

test('R41 F-18: delayed submitted and edited events observed after later dismissal never attribute earlier actions to dismisser', async () => {
  const run = {
    id: 9041,
    event: 'pull_request_review',
    repository: { full_name: 'xykong/flux-markdown' },
    pull_requests: [{ number: 410 }],
  };
  let timelineCalls = 0;
  const githubLaterDismissed = {
    rest: {
      pulls: {
        get: async () => ({ data: { number: 410, title: 'PR 410', html_url: `${repository.html_url}/pull/410` } }),
        getReview: async () => ({
          data: {
            id: 4101,
            user: { login: 'reviewAuthor' },
            state: 'DISMISSED',
            body: 'Review body',
            html_url: `${repository.html_url}/pull/410#pullrequestreview-4101`,
          },
        }),
      },
      issues: {
        listEventsForTimeline: async () => {
          timelineCalls += 1;
          return {
            data: [
              { event: 'review_dismissed', actor: { login: 'moderator' }, dismissed_review: { review_id: 4101 } },
            ],
          };
        },
      },
    },
  };

  const replay = async (action) => {
    const resolved = await resolveTrustedReviewEvent({
      run,
      expectedRepo: 'xykong/flux-markdown',
      github: githubLaterDismissed,
      event: {
        runId: 9041,
        eventName: 'pull_request_review',
        payload: {
          action,
          repository,
          sender: { login: 'untrusted-sender' },
          pull_request: { number: 410, html_url: `${repository.html_url}/pull/410` },
          review: { id: 4101, html_url: `${repository.html_url}/pull/410#pullrequestreview-4101` },
        },
      },
    });
    return buildMessage(resolved.eventName, resolved.payload).content.text;
  };

  const submittedText = await replay('submitted');
  const editedText = await replay('edited');
  assert.equal(timelineCalls, 0, 'submitted/edited events must not query or attribute the later dismisser');
  assert.match(submittedText, /审核已提交（当前状态：DISMISSED，原始状态未核实）/);
  assert.match(submittedText, /审核作者：reviewAuthor/);
  assert.doesNotMatch(submittedText, /操作者：moderator/);
  assert.match(editedText, /审核已修改（当前状态：DISMISSED，原始状态未核实）/);
  assert.match(editedText, /审核作者：reviewAuthor/);
  assert.match(editedText, /编辑者：未核实/);
  assert.doesNotMatch(editedText, /操作者：moderator/);

  const dismissedText = await replay('dismissed');
  assert.equal(timelineCalls, 1, 'dismissed event must query timeline for dismissal actor');
  assert.match(dismissedText, /审核 DISMISSED（已驳回）/);
  assert.match(dismissedText, /审核作者：reviewAuthor/);
  assert.match(dismissedText, /操作者：moderator/);
});
