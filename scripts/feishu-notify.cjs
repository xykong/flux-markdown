const { createHmac } = require('node:crypto');

// B29-25: Truncate strictly on a Unicode code point boundary so astral characters (e.g. emoji)
// at limit-1 are never split into malformed UTF-16 lone high surrogates.
const clean = (value, limit = 1200) => {
  const sanitized = String(value || '').replace(/</g, '＜').replace(/>/g, '＞');
  if (!Number.isFinite(limit) || limit < 0 || sanitized.length <= limit) return sanitized;
  return Array.from(sanitized).slice(0, limit).join('');
};

function isExpectedRepoUrl(url, expectedRepo) {
  if (typeof url !== 'string' || !url) return false;
  const prefix = `https://github.com/${expectedRepo}`;
  return url === prefix || url.startsWith(`${prefix}/`);
}

function assertPositiveInt(value, label) {
  if (!Number.isInteger(value) || value <= 0) {
    throw new Error(`Invalid or missing ${label}`);
  }
  return value;
}

const MAX_TIMELINE_PAGES = 20;

async function findReviewDismissalActor({ github, owner, repo, prNumber, reviewId }) {
  if (typeof github.rest.issues?.listEventsForTimeline !== 'function') {
    return null;
  }
  let dismissalActor = null;
  try {
    // Paginate through all timeline pages (bounded at MAX_TIMELINE_PAGES) so dismissal events
    // beyond the first 100 timeline items are still located accurately (B5-22).
    for (let page = 1; page <= MAX_TIMELINE_PAGES; page++) {
      const { data: timeline } = await github.rest.issues.listEventsForTimeline({
        owner,
        repo,
        issue_number: prNumber,
        per_page: 100,
        page,
      });
      if (!Array.isArray(timeline) || timeline.length === 0) break;
      for (const ev of timeline) {
        if (ev?.event === 'review_dismissed' && ev?.dismissed_review?.review_id === reviewId && ev?.actor?.login) {
          dismissalActor = ev.actor.login;
        }
      }
      if (timeline.length < 100) break;
    }
  } catch {
    // Leave dismissalActor unset when authoritative timeline lookup is unavailable.
    return null;
  }
  return dismissalActor;
}

/**
 * Bind an untrusted workflow_run review artifact to trusted GitHub run metadata and authoritative API objects.
 * Never forwards unverified reviewer identities, review states, or arbitrary off-repo URLs.
 */
async function resolveTrustedReviewEvent({ run, event, expectedRepo, github }) {
  if (!run || typeof run !== 'object') throw new Error('Missing workflow_run metadata');
  if (run.repository?.full_name !== expectedRepo) throw new Error('Unexpected review repository');
  if (!['pull_request_review', 'pull_request_review_comment'].includes(run.event)) {
    throw new Error('Unexpected review event');
  }
  if (!event || typeof event !== 'object') throw new Error('Invalid review event artifact');
  if (event.eventName !== run.event) throw new Error('Artifact eventName does not match workflow_run.event');
  if (event.payload?.repository?.full_name !== expectedRepo) {
    throw new Error('Artifact repository does not match expected repository');
  }
  if (event.runId !== undefined && event.runId !== run.id) {
    throw new Error('Artifact runId does not match workflow_run.id');
  }

  const prNumber = assertPositiveInt(event.payload?.pull_request?.number, 'pull_request.number');
  if (Array.isArray(run.pull_requests) && run.pull_requests.length > 0) {
    const allowedPrNumbers = new Set(run.pull_requests.map(p => p?.number).filter(Number.isInteger));
    if (allowedPrNumbers.size > 0 && !allowedPrNumbers.has(prNumber)) {
      throw new Error(`Artifact PR #${prNumber} is not bound to workflow_run pull_requests`);
    }
  }

  // Reject any off-repository URL injected into the artifact before making API calls.
  const artifactUrls = [
    event.payload?.repository?.html_url,
    event.payload?.pull_request?.html_url,
    event.payload?.review?.html_url,
    event.payload?.comment?.html_url,
  ].filter(Boolean);
  for (const url of artifactUrls) {
    if (!isExpectedRepoUrl(url, expectedRepo)) {
      throw new Error(`Untrusted destination URL outside ${expectedRepo}: ${url}`);
    }
  }

  const [owner, repo] = expectedRepo.split('/');
  const repoHtmlUrl = `https://github.com/${expectedRepo}`;
  const { data: pr } = await github.rest.pulls.get({ owner, repo, pull_number: prNumber });
  if (!pr || pr.number !== prNumber || !isExpectedRepoUrl(pr.html_url, expectedRepo)) {
    throw new Error(`Authoritative PR #${prNumber} verification failed`);
  }

  const trustedRepo = { full_name: expectedRepo, html_url: repoHtmlUrl };
  const trustedPR = { number: pr.number, title: pr.title, html_url: pr.html_url };
  const action = String(event.payload?.action || '');

  if (run.event === 'pull_request_review') {
    const reviewId = assertPositiveInt(event.payload?.review?.id, 'review.id');
    try {
      const { data: review } = await github.rest.pulls.getReview({
        owner,
        repo,
        pull_number: prNumber,
        review_id: reviewId,
      });
      if (!isExpectedRepoUrl(review.html_url, expectedRepo)) {
        throw new Error('Unexpected review URL from GitHub API');
      }
      const reviewAuthor = review.user?.login || 'GitHub';
      const effectiveAction = action || 'submitted';
      // R41 F-18: Select actor strictly from the captured event action (`effectiveAction`),
      // NEVER attributing a delayed `submitted`/`edited` notification to a later dismisser
      // merely because the live API state is now `DISMISSED`.
      const isDismissedAction = effectiveAction === 'dismissed';
      const isEdited = effectiveAction === 'edited';
      const dismissalActor = isDismissedAction
        ? await findReviewDismissalActor({ github, owner, repo, prNumber, reviewId })
        : null;
      return {
        eventName: 'pull_request_review',
        payload: {
          action: effectiveAction,
          repository: trustedRepo,
          sender: isDismissedAction
            ? (dismissalActor ? { login: dismissalActor } : undefined)
            : (isEdited ? undefined : { login: reviewAuthor }),
          pull_request: trustedPR,
          review: {
            state: review.state,
            author: reviewAuthor,
            editor: null,
            dismissalActor,
            body: review.body || '',
            html_url: review.html_url,
          },
        },
      };
    } catch (err) {
      if (err?.status !== 404) throw err;
      const isDismissed = action === 'dismissed';
      const dismissalActor = isDismissed
        ? await findReviewDismissalActor({ github, owner, repo, prNumber, reviewId })
        : null;
      return {
        eventName: 'pull_request_review',
        payload: {
          action: action || 'submitted',
          repository: trustedRepo,
          sender: isDismissed
            ? (dismissalActor ? { login: dismissalActor } : undefined)
            : { login: 'unverified (review unavailable)' },
          pull_request: trustedPR,
          review: {
            state: 'unverified',
            author: null,
            dismissalActor,
            unverified: true,
            body: `审核 #${reviewId} 已不可用或已删除（未转发未经核验的 artifact 内容）`,
            html_url: trustedPR.html_url,
          },
        },
      };
    }
  }

  // pull_request_review_comment
  const commentId = assertPositiveInt(event.payload?.comment?.id, 'comment.id');
  try {
    const { data: comment } = await github.rest.pulls.getReviewComment({
      owner,
      repo,
      comment_id: commentId,
    });
    const commentPrUrl = comment.pull_request_url || '';
    if (commentPrUrl && !commentPrUrl.endsWith(`/pulls/${prNumber}`)) {
      throw new Error(`Review comment #${commentId} does not belong to PR #${prNumber}`);
    }
    if (!isExpectedRepoUrl(comment.html_url, expectedRepo)) {
      throw new Error('Unexpected review comment URL from GitHub API');
    }
    const commentAuthor = comment.user?.login || 'GitHub';
    const effectiveAction = action || 'created';
    const isEdited = effectiveAction === 'edited';
    // B35-26: For edited review comments, the REST comment endpoint only identifies the original
    // comment author, NOT the editor who performed the edit. Keep author distinct and leave
    // editor unverified unless independently confirmed.
    return {
      eventName: 'pull_request_review_comment',
      payload: {
        action: effectiveAction,
        repository: trustedRepo,
        sender: isEdited ? undefined : { login: commentAuthor },
        pull_request: trustedPR,
        comment: {
          author: commentAuthor,
          editor: null,
          path: comment.path || '',
          body: comment.body || '',
          html_url: comment.html_url,
        },
      },
    };
  } catch (err) {
    if (err?.status !== 404) throw err;
    return {
      eventName: 'pull_request_review_comment',
      payload: {
        action: action || 'deleted',
        repository: trustedRepo,
        sender: { login: 'unverified (comment deleted)' },
        pull_request: trustedPR,
        comment: {
          author: null,
          editor: null,
          unverified: true,
          path: '',
          body: `代码行评论 #${commentId} 已删除或不可用（未转发未经核验的 artifact 内容）`,
          html_url: trustedPR.html_url,
        },
      },
    };
  }
}

function buildMessage(event, payload, mention = '') {
  if (mention && !/^ou_[a-zA-Z0-9_-]+$/.test(mention)) throw new Error('Invalid mention Open ID');
  const repo = payload.repository;
  if (!repo?.full_name) throw new Error('Missing repository');
  const item = payload.pull_request || payload.issue;
  const isPR = !!payload.pull_request || !!payload.issue?.pull_request;
  const actions = { opened: '新建', edited: '已修改', closed: '已关闭', reopened: '重新打开', deleted: '已删除', synchronize: '提交已更新', ready_for_review: '准备审核', converted_to_draft: '转为草稿', review_requested: '请求审核', review_request_removed: '取消审核请求', locked: '已锁定', unlocked: '已解锁' };
  let action = actions[payload.action] || clean(payload.action, 80);
  let detail = item?.body;
  let link = item?.html_url || repo.html_url;
  if (payload.pull_request?.merged && payload.action === 'closed') action = '已合并';
  if (payload.comment) {
    if (event === 'pull_request_review_comment') {
      action = '代码行评论';
      if (payload.action !== 'created') action += `（${actions[payload.action] || clean(payload.action, 80)}）`;
    } else if (payload.action === 'created') {
      action = '新评论';
    } else {
      action = `评论（${actions[payload.action] || clean(payload.action, 80)}）`;
    }
    detail = [payload.comment.path, payload.comment.body].filter(Boolean).join('\n');
    link = payload.comment.html_url || link;
  }
  let actorLines = [`操作者：${clean(payload.sender?.login || 'GitHub Actions', 100)}`];
  if (payload.comment && payload.action === 'edited') {
    // B35-26: Label API-derived identity as the comment author and show an editor only when
    // independently verified, never misattributing an edit to the original author as 操作者!
    const commentAuthor = payload.comment.author || payload.comment.user?.login || '';
    const verifiedEditor = payload.comment.editor
      || (payload.comment.editor === undefined && payload.sender?.login ? payload.sender.login : '');
    actorLines = [];
    if (commentAuthor) {
      actorLines.push(`评论作者：${clean(commentAuthor, 100)}`);
    } else if (payload.comment.unverified) {
      actorLines.push('评论作者：未核实');
    }
    if (verifiedEditor) {
      actorLines.push(`编辑者：${clean(verifiedEditor, 100)}`);
    } else {
      actorLines.push('编辑者：未核实');
    }
  }
  if (payload.review) {
    const reviewActions = { submitted: '已提交', edited: '已修改', dismissed: '已驳回' };
    const effectiveAction = payload.action || 'submitted';
    const reviewActionText = payload.action
      ? (reviewActions[payload.action] || clean(payload.action, 80))
      : '已提交';
    const isDismissedAction = effectiveAction === 'dismissed';
    const isEdited = effectiveAction === 'edited';
    const isCurrentlyDismissed = String(payload.review.state || '').toUpperCase() === 'DISMISSED';
    // R41 F-18: When a delayed `submitted`/`edited` event is observed after a later dismissal,
    // show the current API state separately instead of implying the earlier event was a dismissal
    // or attributing it to the moderator who later dismissed the review.
    if (!isDismissedAction && isCurrentlyDismissed) {
      action = `审核${reviewActionText}（当前状态：DISMISSED，原始状态未核实）`;
    } else {
      action = `审核 ${clean(payload.review.state, 80)}（${reviewActionText}）`;
    }
    detail = payload.review.body;
    link = payload.review.html_url || link;
    const isUnverified = Boolean(payload.review.unverified) || String(payload.review.state || '').toLowerCase() === 'unverified';
    const reviewAuthor = payload.review.author || payload.review.user?.login || (!isDismissedAction && !isEdited && !isUnverified ? payload.sender?.login : '');
    const verifiedEditor = isEdited
      ? (payload.review.editor || (payload.review.editor === undefined && payload.sender?.login ? payload.sender.login : ''))
      : '';
    const dismissalActor = isDismissedAction
      ? (payload.review.dismissalActor || (payload.review.author && payload.sender?.login ? payload.sender.login : ''))
      : '';
    actorLines = [];
    if (reviewAuthor) {
      actorLines.push(`审核作者：${clean(reviewAuthor, 100)}`);
    } else if (isUnverified || !isDismissedAction) {
      actorLines.push('审核作者：未核实');
    }
    if (isEdited) {
      actorLines.push(verifiedEditor ? `编辑者：${clean(verifiedEditor, 100)}` : '编辑者：未核实');
    }
    if (isDismissedAction && dismissalActor) {
      actorLines.push(`操作者：${clean(dismissalActor, 100)}`);
    }
    if (actorLines.length === 0) {
      actorLines.push('审核作者：未核实');
    }
  }
  const lines = [
    mention ? `<at user_id="${mention}">提醒</at>` : '',
    `GitHub · ${clean(repo.full_name, 200)}`,
    event === 'workflow_dispatch' ? '通知连接测试' : `${isPR ? 'PR' : 'Issue'} #${item?.number} · ${action}`,
    item ? clean(item.title, 300) : '',
    ...actorLines,
    clean(detail), clean(link, 500),
  ];
  return { msg_type: 'text', content: { text: lines.filter(Boolean).join('\n') } };
}

async function sendMessage(message, { url, secret = '', fetchImpl = fetch, now = Date.now, sleep = ms => new Promise(resolve => setTimeout(resolve, ms)) }) {
  if (!/^https:\/\/open\.feishu\.cn\/open-apis\/bot\/v2\/hook\/[a-zA-Z0-9-]+$/.test(url || '')) throw new Error('Missing or invalid FEISHU_WEBHOOK_URL');
  for (let attempt = 0; attempt < 3; attempt++) {
    const body = { ...message };
    if (secret) {
      body.timestamp = String(Math.floor(now() / 1000));
      body.sign = createHmac('sha256', `${body.timestamp}\n${secret}`).update('').digest('base64');
    }
    let response;
    try {
      response = await fetchImpl(url, { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(body), signal: AbortSignal.timeout(15000) });
    } catch {
      throw new Error('Feishu network request failed; delivery unknown (not automatically resent)');
    }
    if (!response.ok) {
      // Only auto-retry explicit pre-acceptance rate limits (429). A 5xx gateway/upstream error may occur
      // AFTER downstream acceptance, so resending automatically could deliver duplicates (B7-23).
      if (response.status === 429 && attempt < 2) { await sleep(1000 * 2 ** attempt); continue; }
      if (response.status >= 500) {
        throw new Error(`Feishu HTTP ${response.status}; delivery unknown (not automatically resent)`);
      }
      throw new Error(`Feishu HTTP ${response.status}`);
    }
    let result;
    try { result = await response.json(); } catch { throw new Error('Invalid Feishu response (not automatically resent)'); }
    const code = result.code ?? result.StatusCode;
    if (code !== 0) throw new Error(`Feishu error code ${Number.isInteger(code) ? code : 'unknown'}`);
    return { accepted: true, mentionConfigured: /<at user_id=/.test(message.content?.text || '') };
  }
}

module.exports = { buildMessage, sendMessage, resolveTrustedReviewEvent, isExpectedRepoUrl };
