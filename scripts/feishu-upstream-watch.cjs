const { buildMessage, sendMessage } = require('./feishu-notify.cjs');
const crypto = require('node:crypto');
const fs = require('node:fs');
const path = require('node:path');

// B29-25: Truncate strictly on a Unicode code point boundary so surrogate pairs (e.g. emoji)
// are never split into malformed UTF-16 lone high surrogates.
const truncateCodePoints = (value, limit) => {
  const s = String(value || '');
  if (!Number.isFinite(limit) || limit < 0 || s.length <= limit) return s;
  return Array.from(s).slice(0, limit).join('');
};
const UPSTREAM_TARGET = Object.freeze({
  owner: 'jenkins-infra',
  repo: 'repository-permissions-updater',
  issue_number: 5412,
});

function extractCanonicalLabelNames(rawLabels) {
  if (!Array.isArray(rawLabels)) {
    throw new Error(`Malformed upstream issue labels: expected array (got ${typeof rawLabels}).`);
  }
  const names = [];
  for (const entry of rawLabels) {
    if (typeof entry === 'string') {
      if (!entry.trim()) {
        throw new Error(`Malformed upstream issue label string: ${JSON.stringify(entry)}`);
      }
      names.push(entry);
    } else if (entry && typeof entry === 'object' && !Array.isArray(entry) && typeof entry.name === 'string') {
      if (!entry.name.trim()) {
        throw new Error(`Malformed upstream issue label name: ${JSON.stringify(entry.name)}`);
      }
      names.push(entry.name);
    } else {
      throw new Error(`Malformed upstream issue label entry: ${JSON.stringify(entry)}`);
    }
  }
  return names;
}

function isValidUpstreamTargetUrl(rawUrl, target = UPSTREAM_TARGET, expectedCommentId = null) {
  if (typeof rawUrl !== 'string') return false;
  const trimmed = rawUrl.trim();
  if (!trimmed || /\s/.test(trimmed)) return false;
  let parsed;
  try {
    parsed = new URL(trimmed);
  } catch {
    return false;
  }
  if (parsed.protocol !== 'https:' || parsed.hostname.toLowerCase() !== 'github.com') return false;
  if (parsed.port || parsed.username || parsed.password || parsed.search) return false;
  const pathMatch = parsed.pathname.match(/^\/([^/]+)\/([^/]+)\/(issues|pull)\/([1-9]\d*)$/);
  if (!pathMatch) return false;
  const [, owner, repo, , num] = pathMatch;
  if (owner.toLowerCase() !== String(target.owner).toLowerCase()) return false;
  if (repo.toLowerCase() !== String(target.repo).toLowerCase()) return false;
  if (num !== String(target.issue_number)) return false;
  if (expectedCommentId === null) {
    return parsed.hash === '';
  }
  const hashMatch = parsed.hash.match(/^#issuecomment-([1-9]\d*)$/);
  return Boolean(hashMatch && hashMatch[1] === String(expectedCommentId));
}

const clean = value => String(value || '').replace(/</g, '＜').replace(/>/g, '＞');
const metadata = issue => {
  if (!issue || typeof issue !== 'object' || Array.isArray(issue)) {
    throw new Error('Malformed upstream issue snapshot: expected object.');
  }
  if (typeof issue.title !== 'string' || typeof issue.state !== 'string' || !issue.state.trim()) {
    throw new Error('Malformed upstream issue snapshot: title and non-empty state must be strings.');
  }
  const stateReason = issue.state_reason === undefined ? null : issue.state_reason;
  if (stateReason !== null && typeof stateReason !== 'string') {
    throw new Error(`Malformed upstream issue snapshot: state_reason must be string or null (got ${typeof stateReason}).`);
  }
  const labels = extractCanonicalLabelNames(issue.labels).sort();
  return parseCanonicalMetadataCursor(JSON.stringify([issue.title, issue.state, stateReason, labels]));
};
const ISO8601_RE = /^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):(\d{2})(?:\.(\d+))?(Z|([+-])(\d{2}):(\d{2}))$/;
const SHA256_HEX_RE = /^[0-9a-f]{64}$/;

function isPlainObject(value) {
  if (!value || typeof value !== 'object' || Array.isArray(value)) return false;
  const proto = Object.getPrototypeOf(value);
  return proto === Object.prototype || proto === null;
}

const COMMENT_DIGEST_VERSION = 2;

function canonicalCommentUrlForDigest(rawUrl) {
  if (typeof rawUrl !== 'string') return '';
  const trimmed = rawUrl.trim();
  if (!trimmed) return '';
  try {
    const parsed = new URL(trimmed);
    const m = parsed.pathname.match(/^\/([^/]+)\/([^/]+)\/(?:issues|pull)\/([1-9]\d*)$/);
    if (parsed.protocol === 'https:' && parsed.hostname.toLowerCase() === 'github.com' && m) {
      const [, owner, repo, num] = m;
      return `https://github.com/${owner.toLowerCase()}/${repo.toLowerCase()}/issues/${num}${parsed.hash}`;
    }
  } catch {
    // Fall back to trimmed string for synthetic inputs.
  }
  return trimmed;
}

function legacyCommentContentDigestV1(comment, urlOverride = null) {
  const payload = JSON.stringify([
    String(comment?.user?.login || 'GitHub'),
    String(comment?.body || ''),
    String(urlOverride !== null ? urlOverride : (comment?.html_url || '')),
  ]);
  return crypto.createHash('sha256').update(payload, 'utf8').digest('hex');
}

function commentContentDigest(comment) {
  // R42 F-18: Version 2 content digest keys strictly on immutable comment ID, body, and
  // canonicalized URL (normalizing /pull/N <-> /issues/N and excluding mutable author display login).
  const payload = JSON.stringify([
    COMMENT_DIGEST_VERSION,
    String(comment?.id ?? ''),
    String(comment?.body || ''),
    canonicalCommentUrlForDigest(comment?.html_url || ''),
  ]);
  return crypto.createHash('sha256').update(payload, 'utf8').digest('hex');
}

function matchesLegacyCommentDigestV1(storedDigest, comment) {
  if (typeof storedDigest !== 'string') return false;
  if (storedDigest === legacyCommentContentDigestV1(comment)) return true;
  const rawUrl = typeof comment?.html_url === 'string' ? comment.html_url.trim() : '';
  if (rawUrl.includes('/pull/')) {
    if (storedDigest === legacyCommentContentDigestV1(comment, rawUrl.replace('/pull/', '/issues/'))) {
      return true;
    }
  } else if (rawUrl.includes('/issues/')) {
    if (storedDigest === legacyCommentContentDigestV1(comment, rawUrl.replace('/issues/', '/pull/'))) {
      return true;
    }
  }
  return false;
}

function effectiveCommentDigestVersion(state, cid) {
  if (isPlainObject(state.commentDigestVersions) && state.commentDigestVersions[cid] !== undefined) {
    return state.commentDigestVersions[cid];
  }
  return state.commentDigestVersion;
}

function recordCommentDigestVersioned(state, cid, digest, version) {
  if (!isPlainObject(state.commentDigests)) state.commentDigests = {};
  state.commentDigests[cid] = digest;
  if (version === COMMENT_DIGEST_VERSION) {
    if (state.commentDigestVersion === COMMENT_DIGEST_VERSION) {
      if (isPlainObject(state.commentDigestVersions)) {
        delete state.commentDigestVersions[cid];
        if (Object.keys(state.commentDigestVersions).length === 0) {
          delete state.commentDigestVersions;
        }
      }
    } else {
      if (!isPlainObject(state.commentDigestVersions)) state.commentDigestVersions = {};
      state.commentDigestVersions[cid] = COMMENT_DIGEST_VERSION;
    }
  } else {
    // R44 F-16: Preserve legacy/unversioned digest identity per comment instead of
    // mislabeling a replayed v1 digest as v2 before matching against live upstream content.
    if (!isPlainObject(state.commentDigestVersions)) state.commentDigestVersions = {};
    state.commentDigestVersions[cid] = 1;
  }
}

function recordCommentDigestV2(state, cid, digest) {
  recordCommentDigestVersioned(state, cid, digest, COMMENT_DIGEST_VERSION);
}

function maybePromoteGlobalCommentDigestVersion(state) {
  const commentIds = isPlainObject(state.comments) ? Object.keys(state.comments) : [];
  const hasPerCommentLegacy = isPlainObject(state.commentDigestVersions)
    && Object.values(state.commentDigestVersions).some(v => v !== COMMENT_DIGEST_VERSION);
  const allMigrated = !hasPerCommentLegacy && commentIds.every(cid => {
    const hasUnverified = isPlainObject(state.unverifiedCommentTimestamps) && state.unverifiedCommentTimestamps[cid] !== undefined;
    if (hasUnverified) return false;
    return effectiveCommentDigestVersion(state, cid) === COMMENT_DIGEST_VERSION;
  });
  if (allMigrated) {
    state.commentDigestVersion = COMMENT_DIGEST_VERSION;
    if (state.commentDigestVersions !== undefined) delete state.commentDigestVersions;
  }
}

/**
 * B22-76 & B25-25: Validate restored cursor version and minimum required fields strictly BEFORE
 * ANY resolve, retry, save, or webhook send operation. Explicitly distinguishes a genuinely empty
 * fresh baseline `{}` from a damaged or unsupported established cursor (e.g., missing `comments`,
 * missing `metadata`, or unsupported `version: 42`) and preserves the original state on error!
 */
function validateRestoredCursorState(state, { requireEstablished = false } = {}) {
  if (!isPlainObject(state)) {
    throw new Error('Malformed upstream watch state: root state must be a plain JSON object.');
  }
  const keys = Object.keys(state);
  if (keys.length === 0) {
    if (requireEstablished) {
      throw new Error('Malformed upstream watch state: established cursor is required for delivery.');
    }
    return;
  }
  if (state.version !== 1) {
    throw new Error(
      `Unsupported cursor version (${JSON.stringify(state.version)}); refusing resolve, save, or delivery and preserving original cursor state.`
    );
  }
  if (state.generation !== undefined && (!Number.isInteger(state.generation) || state.generation < 0)) {
    throw new Error(
      `Malformed upstream watch state: 'generation' must be a non-negative integer (got ${JSON.stringify(state.generation)}).`
    );
  }
  if (typeof state.metadata !== 'string' || !state.metadata.trim()) {
    throw new Error(
      `Malformed established upstream watch state: missing or invalid 'metadata' cursor field (got ${typeof state.metadata}).`
    );
  }
  // B27-42: Validate and canonicalize stored metadata cursor strictly so malformed JSON or
  // unsupported schemas fail closed instead of triggering spurious notifications!
  canonicalizeStoredMetadataCursor(state.metadata, 'state.metadata');
  if (!isPlainObject(state.comments)) {
    throw new Error(
      `Malformed established upstream watch state: 'comments' must be a plain object mapping comment IDs to timestamps (got ${state.comments === undefined ? 'undefined' : Array.isArray(state.comments) ? 'array' : typeof state.comments}).`
    );
  }
  for (const [cid, ts] of Object.entries(state.comments)) {
    if (!/^[1-9]\d*$/.test(cid) || typeof ts !== 'string' || !ts.trim()) {
      throw new Error(`Malformed comment cursor entry for key ${JSON.stringify(cid)}: ${JSON.stringify(ts)}`);
    }
    normalizeIsoTimestamp(ts, `state.comments[${cid}]`);
  }
  if (state.commentDigests !== undefined) {
    if (!isPlainObject(state.commentDigests)) {
      throw new Error(
        `Malformed upstream watch state: 'commentDigests' must be a plain object mapping comment IDs to SHA-256 digests (got ${Array.isArray(state.commentDigests) ? 'array' : typeof state.commentDigests}).`
      );
    }
    for (const [cid, dg] of Object.entries(state.commentDigests)) {
      if (!/^[1-9]\d*$/.test(cid) || typeof dg !== 'string' || !SHA256_HEX_RE.test(dg)) {
        throw new Error(`Malformed comment digest entry for key ${JSON.stringify(cid)}: ${JSON.stringify(dg)}`);
      }
    }
  }
  if (state.commentDigestVersion !== undefined) {
    if (!Number.isInteger(state.commentDigestVersion) || (state.commentDigestVersion !== 1 && state.commentDigestVersion !== COMMENT_DIGEST_VERSION)) {
      throw new Error(
        `Unsupported commentDigestVersion (${JSON.stringify(state.commentDigestVersion)}); refusing resolve, save, or delivery.`
      );
    }
  }
  if (state.commentDigestVersions !== undefined) {
    if (!isPlainObject(state.commentDigestVersions)) {
      throw new Error(
        `Malformed upstream watch state: 'commentDigestVersions' must be a plain object mapping comment IDs to digest versions.`
      );
    }
    for (const [cid, ver] of Object.entries(state.commentDigestVersions)) {
      if (!/^[1-9]\d*$/.test(cid) || !Number.isInteger(ver) || (ver !== 1 && ver !== COMMENT_DIGEST_VERSION)) {
        throw new Error(`Malformed commentDigestVersions entry for key ${JSON.stringify(cid)}: ${JSON.stringify(ver)}`);
      }
    }
  }
  // B31-28: Strictly validate `unverifiedCommentTimestamps` shape, IDs, ISO timestamps, and
  // consistency with the stored comment tuple BEFORE any migration, save, or delivery!
  if (state.unverifiedCommentTimestamps !== undefined) {
    if (!isPlainObject(state.unverifiedCommentTimestamps)) {
      throw new Error(
        `Malformed upstream watch state: 'unverifiedCommentTimestamps' must be a plain object mapping comment IDs to ISO timestamps (got ${Array.isArray(state.unverifiedCommentTimestamps) ? 'array' : typeof state.unverifiedCommentTimestamps}).`
      );
    }
    for (const [cid, ts] of Object.entries(state.unverifiedCommentTimestamps)) {
      if (!/^[1-9]\d*$/.test(cid) || typeof ts !== 'string' || !ts.trim()) {
        throw new Error(
          `Malformed unverifiedCommentTimestamps entry for key ${JSON.stringify(cid)}: ${JSON.stringify(ts)}`
        );
      }
      normalizeIsoTimestamp(ts, `state.unverifiedCommentTimestamps[${cid}]`);
      const storedTs = state.comments[cid];
      if (!storedTs || !sameTimestampInstant(ts, storedTs)) {
        throw new Error(
          `Contradictory unverifiedCommentTimestamps entry for comment #${cid}: marker=${JSON.stringify(ts)} does not match stored comment timestamp=${JSON.stringify(storedTs)}.`
        );
      }
      if (isPlainObject(state.commentDigests) && state.commentDigests[cid] !== undefined) {
        throw new Error(
          `Contradictory upstream watch state for comment #${cid}: present in both 'commentDigests' and 'unverifiedCommentTimestamps'.`
        );
      }
    }
  }
  // R45 F-16 & R46 F-12: EVERY stored comment timestamp with an effective digest version
  // (whether from per-comment `commentDigestVersions[cid]` OR global `commentDigestVersion`)
  // MUST have either a valid digest in `commentDigests[cid]` or a matching
  // `unverifiedCommentTimestamps[cid]` marker! Never silently absorb a damaged/missing digest
  // entry in either a mixed-version or global v2 cursor as a pre-digest legacy migration.
  for (const [cid, storedTs] of Object.entries(state.comments)) {
    const effVer = effectiveCommentDigestVersion(state, cid);
    if (effVer !== undefined) {
      const hasDigest = isPlainObject(state.commentDigests) && state.commentDigests[cid] !== undefined;
      const unverifiedTs = isPlainObject(state.unverifiedCommentTimestamps)
        ? state.unverifiedCommentTimestamps[cid]
        : undefined;
      const hasUnverified = typeof unverifiedTs === 'string' && sameTimestampInstant(unverifiedTs, storedTs);
      if (!hasDigest && !hasUnverified) {
        throw new Error(
          `Incomplete versioned (v${effVer}) upstream watch state: comment #${cid} at ${storedTs} ` +
          `is missing both a 'commentDigests' entry and an 'unverifiedCommentTimestamps' marker.`
        );
      }
    }
  }
}

/**
 * B31-27: Canonicalize upstream comment snapshots by comment ID before computing deltas.
 * Collapses exact duplicates, selects the newer revision when pagination spans an edit, and
 * rejects conflicting equal-timestamp versions for the same ID so reconcile never alternates!
 */
function canonicalizeCommentsSnapshot(rawComments, target = UPSTREAM_TARGET) {
  if (!Array.isArray(rawComments)) {
    throw new Error(`Malformed upstream comments snapshot: expected array (got ${typeof rawComments}).`);
  }
  const byId = new Map();
  const order = [];
  for (const c of rawComments) {
    if (!c || typeof c !== 'object') {
      throw new Error('Malformed upstream comment entry: expected object.');
    }
    const cid = String(c.id ?? '');
    if (!/^[1-9]\d*$/.test(cid)) {
      throw new Error(`Malformed upstream comment ID: ${JSON.stringify(c.id)}`);
    }
    // B33-24 & B34-35: Require a canonical GitHub comment html_url pointing to the exact tracked
    // repository, issue/PR number, AND `#issuecomment-<id>` BEFORE accepting the snapshot!
    const rawUrl = typeof c.html_url === 'string' ? c.html_url.trim() : '';
    if (!isValidUpstreamTargetUrl(rawUrl, target, cid)) {
      throw new Error(
        `Malformed or mismatched upstream comment #${cid} html_url (${JSON.stringify(c.html_url)}); ` +
        `expected https://github.com/${target.owner}/${target.repo}/(issues|pull)/${target.issue_number}#issuecomment-${cid}.`
      );
    }
    normalizeIsoTimestamp(c.updated_at, `upstream comment #${cid}.updated_at`);
    const digest = commentContentDigest(c);
    const existing = byId.get(cid);
    if (!existing) {
      byId.set(cid, { comment: c, digest });
      order.push(cid);
      continue;
    }
    const cmp = compareTimestampInstants(c.updated_at, existing.comment.updated_at);
    if (cmp === null) {
      throw new Error(`Invalid timestamp comparison for duplicate upstream comment #${cid}.`);
    }
    if (cmp === 0) {
      if (digest === existing.digest) {
        continue;
      }
      throw new Error(
        `Conflicting duplicate upstream records for comment #${cid} at ${c.updated_at} ` +
        `(sha256 ${existing.digest} vs ${digest}); refusing inconsistent snapshot until a fresh authoritative read succeeds.`
      );
    }
    if (cmp > 0) {
      byId.set(cid, { comment: c, digest });
    }
  }
  return order.map(cid => byId.get(cid).comment);
}

function parseCanonicalMetadataCursor(rawJson) {
  let parsed;
  try {
    parsed = JSON.parse(rawJson);
  } catch {
    throw new Error('Invalid JSON in metadata legacy_cursor.');
  }
  if (!Array.isArray(parsed) || parsed.length !== 4) {
    throw new Error('Invalid metadata legacy_cursor schema: expected 4-element array [title, state, state_reason, labels].');
  }
  const [title, issueState, stateReason, labels] = parsed;
  if (typeof title !== 'string' || typeof issueState !== 'string' || !issueState) {
    throw new Error('Invalid metadata legacy_cursor: title and state must be strings.');
  }
  if (stateReason !== null && typeof stateReason !== 'string') {
    throw new Error('Invalid metadata legacy_cursor: state_reason must be string or null.');
  }
  if (!Array.isArray(labels) || !labels.every(item => typeof item === 'string')) {
    throw new Error('Invalid metadata legacy_cursor: labels must be an array of strings.');
  }
  return JSON.stringify([title, issueState, stateReason, [...labels].sort()]);
}

function canonicalizeStoredMetadataCursor(rawJson, label = 'state.metadata') {
  if (typeof rawJson !== 'string' || !rawJson.trim()) {
    throw new Error(`Malformed ${label}: expected non-empty JSON string.`);
  }
  let parsed;
  try {
    parsed = JSON.parse(rawJson);
  } catch {
    throw new Error(`Malformed ${label}: invalid JSON.`);
  }
  if (Array.isArray(parsed)) {
    return parseCanonicalMetadataCursor(rawJson);
  }
  if (isPlainObject(parsed)) {
    const title = parsed.title;
    const issueState = parsed.state;
    const stateReason = parsed.reason !== undefined
      ? parsed.reason
      : (parsed.state_reason !== undefined ? parsed.state_reason : null);
    const labels = parsed.labels;
    if (typeof title !== 'string' || typeof issueState !== 'string' || !issueState) {
      throw new Error(`Malformed legacy object ${label}: title and state must be strings.`);
    }
    if (stateReason !== null && typeof stateReason !== 'string') {
      throw new Error(`Malformed legacy object ${label}: state_reason must be string or null.`);
    }
    if (!Array.isArray(labels) || !labels.every(item => typeof item === 'string')) {
      throw new Error(`Malformed legacy object ${label}: labels must be an array of strings.`);
    }
    return JSON.stringify([title, issueState, stateReason, [...labels].sort()]);
  }
  throw new Error(`Malformed ${label} schema: expected 4-element metadata array or supported legacy object.`);
}

function normalizeIsoTimestamp(value, target) {
  const raw = String(value || '').trim();
  const m = raw.match(ISO8601_RE);
  if (!m) {
    throw new Error(`Invalid ISO-8601 updated_at timestamp (${value}) in legacy_cursor for ${target}.`);
  }
  const year = Number(m[1]);
  const month = Number(m[2]);
  const day = Number(m[3]);
  const hour = Number(m[4]);
  const minute = Number(m[5]);
  const second = Number(m[6]);
  const tzSign = m[9];
  const tzHour = m[10] ? Number(m[10]) : 0;
  const tzMinute = m[11] ? Number(m[11]) : 0;

  if (month < 1 || month > 12 || day < 1 || day > 31 || hour > 23 || minute > 59 || second > 59) {
    throw new Error(`Invalid calendar date/time in ISO-8601 timestamp (${value}) for ${target}.`);
  }
  if (tzSign && (tzHour > 23 || tzMinute > 59)) {
    throw new Error(`Invalid timezone offset in ISO-8601 timestamp (${value}) for ${target}.`);
  }
  // Verify exact Gregorian calendar date (rejects impossible dates such as 2026-02-30, P3-01).
  const checkDate = new Date(Date.UTC(year, month - 1, day, hour, minute, second));
  if (
    checkDate.getUTCFullYear() !== year
    || checkDate.getUTCMonth() + 1 !== month
    || checkDate.getUTCDate() !== day
  ) {
    throw new Error(`Non-existent calendar date in ISO-8601 timestamp (${value}) for ${target}.`);
  }
  const parsedMs = Date.parse(raw);
  if (Number.isNaN(parsedMs)) {
    throw new Error(`Invalid ISO-8601 updated_at timestamp (${value}) in legacy_cursor for ${target}.`);
  }
  // Canonicalize to UTC ISO-8601 (second precision without trailing .000 when whole second) so
  // equivalent instants (+08:00, .000Z, Z) compare equal and never re-queue delivered comments (P3-01).
  return new Date(parsedMs).toISOString().replace(/\.000Z$/, 'Z');
}

function validateIsoTimestamp(value, target) {
  return normalizeIsoTimestamp(value, target);
}

function compareTimestampInstants(a, b) {
  if (!a || !b) return null;
  try {
    const msA = Date.parse(normalizeIsoTimestamp(a, 'compare'));
    const msB = Date.parse(normalizeIsoTimestamp(b, 'compare'));
    if (Number.isNaN(msA) || Number.isNaN(msB)) return null;
    if (msA < msB) return -1;
    if (msA > msB) return 1;
    return 0;
  } catch {
    return null;
  }
}

function sameTimestampInstant(a, b) {
  if (!a || !b) return false;
  if (a === b) return true;
  return compareTimestampInstants(a, b) === 0;
}

function fsyncParentDirSync(dir) {
  const openFlags = fs.constants.O_RDONLY | (fs.constants.O_DIRECTORY || 0);
  const dfd = fs.openSync(dir, openFlags);
  try {
    fs.fsyncSync(dfd);
  } finally {
    fs.closeSync(dfd);
  }
}

function writeFileAtomic(file, content) {
  const dir = path.dirname(file);
  fs.mkdirSync(dir, { recursive: true });
  const tmp = `${file}.tmp.${process.pid}.${Date.now()}.${crypto.randomBytes(4).toString('hex')}`;
  const fd = fs.openSync(tmp, 'wx', 0o600);
  try {
    try {
      const buf = Buffer.isBuffer(content) ? content : Buffer.from(String(content), 'utf8');
      let written = 0;
      while (written < buf.length) {
        const n = fs.writeSync(fd, buf, written, buf.length - written);
        if (n <= 0) throw new Error(`Short write persisting ${tmp}`);
        written += n;
      }
      fs.fsyncSync(fd);
    } finally {
      fs.closeSync(fd);
    }
    fs.renameSync(tmp, file);
    fsyncParentDirSync(dir);
  } catch (err) {
    try { fs.unlinkSync(tmp); } catch {}
    throw err;
  }
}

/**
 * Resolve an existing pending record explicitly via operator action ('delivered', 'retry', or 'reprepare'),
 * or fail closed if an unresolved pending delivery exists from an interrupted prior run.
 * For legacy URL-only pending records lacking `nextState`, `delivered` NEVER silently clears and
 * falls through to auto-resend; the operator must supply `legacyCursor` identifying the exact
 * delivered comment timestamp (`comment:<id>:<updated_at>`), deleted comment (`deleted:<id>`),
 * or metadata JSON (`metadata:<json>`) (P2-13).
 * Returns:
 *   'none'     - no pending record existed
 *   'cleared'  - pending record was resolved and removed
 *   'replay'   - structured pending record is preserved intact for verbatim retry delivery
 */
// B12-39 & B13-26: Validate and canonicalize structured pending transitions as strictly as legacy cursors:
// require EXACTLY ONE complete transition (metadata OR canonical positive commentId+valid ISO-8601 updatedAt)
// whose commentId matches the stored URL `#issuecomment-<id>` anchor and whose eventKind agrees with the
// transition before sending, replaying, or clearing; retain inconsistent records for explicit recovery.
function parseCanonicalCursorTransition(pending) {
  if (!pending || typeof pending !== 'object') return null;
  const ns = pending.nextState;
  if (!ns || typeof ns !== 'object') return null;
  const hasMetaKey = ns.metadata !== undefined;
  const hasCommentKey = ns.commentId !== undefined || ns.updatedAt !== undefined;
  if (hasMetaKey === hasCommentKey) return null; // must have exactly one transition type
  const target = typeof pending.url === 'string' ? pending.url.trim() : '';
  const eventKind = typeof pending.eventKind === 'string' ? pending.eventKind.trim() : '';
  if (hasMetaKey) {
    if (eventKind && eventKind !== 'issue_updated') return null;
    if (!isValidUpstreamTargetUrl(target, UPSTREAM_TARGET, null)) return null;
    if (typeof ns.metadata !== 'string' || !ns.metadata.trim()) return null;
    try {
      const canonicalMeta = parseCanonicalMetadataCursor(ns.metadata);
      return { kind: 'metadata', metadata: canonicalMeta };
    } catch {
      return null;
    }
  }
  if (eventKind && eventKind !== 'comment_created' && eventKind !== 'comment_edited') return null;
  const rawCommentId = (typeof ns.commentId === 'string' || typeof ns.commentId === 'number')
    ? String(ns.commentId).trim()
    : '';
  // Reject non-canonical IDs including leading zeros (e.g. "042") or "0".
  if (!/^[1-9]\d*$/.test(rawCommentId)) return null;
  // B34-35: Require stored URL host, repository, issue/PR number, AND `#issuecomment-<id>` to match tracked target!
  if (!isValidUpstreamTargetUrl(target, UPSTREAM_TARGET, rawCommentId)) return null;
  if (typeof ns.updatedAt !== 'string' || !ns.updatedAt.trim()) return null;
  let contentSha256 = null;
  if (ns.contentSha256 !== undefined && ns.contentSha256 !== null) {
    if (typeof ns.contentSha256 !== 'string' || !SHA256_HEX_RE.test(ns.contentSha256.trim())) return null;
    contentSha256 = ns.contentSha256.trim();
  }
  let contentDigestVersion = null;
  if (ns.contentDigestVersion !== undefined && ns.contentDigestVersion !== null) {
    if (!Number.isInteger(ns.contentDigestVersion) || (ns.contentDigestVersion !== 1 && ns.contentDigestVersion !== COMMENT_DIGEST_VERSION)) {
      return null;
    }
    contentDigestVersion = ns.contentDigestVersion;
  }
  try {
    const canonicalUpdatedAt = normalizeIsoTimestamp(ns.updatedAt.trim(), target || 'pending');
    return { kind: 'comment', commentId: rawCommentId, updatedAt: canonicalUpdatedAt, contentSha256, contentDigestVersion };
  } catch {
    return null;
  }
}

function hasValidCursorTransition(pending) {
  return parseCanonicalCursorTransition(pending) !== null;
}

/**
 * B24-22: Enforce monotonic comment cursor ordering BEFORE saving a retry, applying delivered
 * resolution (structured or legacy), or sending a webhook so a stale pending record can NEVER
 * send a duplicate notification or roll back a newer delivered cursor!
 */
function assertCursorTransitionMonotonic(state, transition, context = 'pending transition') {
  if (!transition || transition.kind !== 'comment') return;
  if (!isPlainObject(state.comments)) return;
  const prevTs = state.comments[transition.commentId];
  if (!prevTs) return;
  const cmp = compareTimestampInstants(transition.updatedAt, prevTs);
  if (cmp === null) {
    throw new Error(
      `Invalid ISO-8601 timestamp during ${context} for comment #${transition.commentId} ` +
      `(stored=${prevTs}, candidate=${transition.updatedAt}).`
    );
  }
  if (cmp < 0) {
    throw new Error(
      `Refusing stale ${context} that would roll back comment #${transition.commentId} cursor ` +
      `from ${prevTs} to older ${transition.updatedAt}; resolve explicitly after verifying Feishu history.`
    );
  }
}

function computePendingTransitionId(pending) {
  if (typeof pending === 'string') {
    return crypto.createHash('sha256').update(`legacy:${pending}`, 'utf8').digest('hex').slice(0, 24);
  }
  if (!pending || typeof pending !== 'object') return '';
  // B27-24: Bind ALL outbound delivery fields (including body, actor, and issueTitle) plus
  // cursor transition into the pending transition ID so tampering any delivered payload field
  // is detected on restore and before send!
  const canonical = {
    eventKind: typeof pending.eventKind === 'string' ? pending.eventKind : '',
    action: typeof pending.action === 'string' ? pending.action : '',
    actor: typeof pending.actor === 'string' ? pending.actor : '',
    issueTitle: typeof pending.issueTitle === 'string' ? pending.issueTitle : '',
    url: typeof pending.url === 'string' ? pending.url : '',
    body: typeof pending.body === 'string' ? pending.body : '',
    text: typeof pending.text === 'string' ? pending.text : '',
    nextState: pending.nextState ?? null,
  };
  return crypto.createHash('sha256').update(JSON.stringify(canonical), 'utf8').digest('hex').slice(0, 24);
}

function assertPendingPayloadIntegrity(pending, context = 'pending delivery') {
  if (!pending || typeof pending !== 'object') return;
  if (pending.pendingId !== undefined) {
    const storedId = typeof pending.pendingId === 'string' ? pending.pendingId.trim() : '';
    const recomputedId = computePendingTransitionId(pending);
    if (!storedId || storedId !== recomputedId) {
      throw new Error(
        `Pending payload integrity mismatch during ${context}: stored pendingId (${storedId || '<empty>'}) ` +
        `does not match recomputed outbound payload digest (${recomputedId}); ` +
        `refusing to send, save, or advance cursor.`
      );
    }
  }
}

function parseCommentLegacyCursor(cursor, commentId, target) {
  const prefix = `comment:${commentId}:`;
  if (!cursor.startsWith(prefix) || cursor.length <= prefix.length) {
    throw new Error(
      `Invalid legacy_cursor for ${target}: expected '${prefix}<updated_at>:<sha256>', '${prefix}<updated_at>', or 'deleted:${commentId}'.`
    );
  }
  const rest = cursor.slice(prefix.length).trim();
  let rawTs = rest;
  let confirmedDigest = null;
  const digestMatch = rest.match(/^(.*):([0-9a-fA-F]{64})$/);
  if (digestMatch) {
    rawTs = digestMatch[1].trim();
    confirmedDigest = digestMatch[2].toLowerCase();
  }
  const confirmedUpdatedAt = validateIsoTimestamp(rawTs, target);
  return { confirmedUpdatedAt, confirmedDigest };
}

function clearUnverifiedCommentTimestamp(state, commentId) {
  if (isPlainObject(state.unverifiedCommentTimestamps) && Object.prototype.hasOwnProperty.call(state.unverifiedCommentTimestamps, commentId)) {
    delete state.unverifiedCommentTimestamps[commentId];
    if (Object.keys(state.unverifiedCommentTimestamps).length === 0) {
      delete state.unverifiedCommentTimestamps;
    }
  }
}

function resolvePendingIfRequested(
  state,
  issue,
  comments,
  save,
  resolvePending,
  legacyCursor = '',
  { expectedPendingGeneration = '', expectedPendingId = '' } = {}
) {
  const action = String(resolvePending || '').trim().toLowerCase();
  const hasAction = Boolean(action && action !== 'none');
  const currentGen = Number.isInteger(state.generation) ? state.generation : 0;

  if (!state.pending) {
    if (hasAction) {
      // B26-20: Replaying a manual resolution decision when no pending record exists (e.g. an
      // already-cleared earlier generation) must fail visibly without modifying any state field!
      throw new Error(
        `No pending delivery to resolve for resolve_pending=${action} ` +
        `(current generation=${currentGen}, requested pending_generation=${String(expectedPendingGeneration || '<unset>')}, ` +
        `pending_id=${String(expectedPendingId || '<unset>')}); refusing state change.`
      );
    }
    return 'none';
  }
  const isStructured = typeof state.pending === 'object' && typeof state.pending.text === 'string' && state.pending.text.length > 0;
  const canonicalTransition = parseCanonicalCursorTransition(state.pending);
  const hasNextState = canonicalTransition !== null;
  const hasRawNextState = typeof state.pending === 'object' && state.pending !== null && state.pending.nextState !== undefined;
  const target = typeof state.pending === 'string' ? state.pending : (state.pending?.url || 'unknown');
  // B27-24: Recompute and verify pendingId against ALL outbound payload fields on restore before
  // reporting or acting on a structured pending record (allowing explicit `reprepare` only when
  // matched to the stored/recomputed pending record after manual verification).
  const recomputedPendingId = computePendingTransitionId(state.pending);
  if (action !== 'reprepare') {
    assertPendingPayloadIntegrity(state.pending, hasAction ? `resolve_pending=${action}` : 'pending inspection');
  }
  const actualPendingId = recomputedPendingId;
  if (!hasAction) {
    throw new Error(
      `Delivery pending manual verification: ${target} ` +
      `(pending_generation=${currentGen}, pending_id=${actualPendingId})`
    );
  }
  // B26-20: Require BOTH the exact expected pending_generation AND the stable pending_id for EVERY
  // manual resolve_pending action BEFORE mutating any state field, so replaying an older dispatch
  // (e.g. acknowledging notification A) can NEVER consume or skip a newer pending notification B!
  const expGenRaw = String(expectedPendingGeneration ?? '').trim();
  const expIdRaw = String(expectedPendingId ?? '').trim();
  if (!/^(?:0|[1-9]\d*)$/.test(expGenRaw) || !expIdRaw) {
    throw new Error(
      `Manual resolve_pending=${action} requires both pending_generation and pending_id ` +
      `(current pending_generation=${currentGen}, pending_id=${actualPendingId}); refusing to modify state.`
    );
  }
  const expGen = Number(expGenRaw);
  if (expGen !== currentGen || expIdRaw !== actualPendingId) {
    throw new Error(
      `Pending target mismatch for resolve_pending=${action}: ` +
      `requested (generation=${expGen}, pending_id=${expIdRaw}) does not match active pending ` +
      `(generation=${currentGen}, pending_id=${actualPendingId}, url=${target}); ` +
      `leaving active pending notification untouched.`
    );
  }
  if (action === 'delivered') {
    if (hasNextState) {
      assertCursorTransitionMonotonic(state, canonicalTransition, 'resolve_pending=delivered');
      if (canonicalTransition.kind === 'metadata') {
        state.metadata = canonicalTransition.metadata;
      } else {
        // B25-26 & B28-24: Update comment timestamp and digest atomically as one cursor tuple.
        // For digestless legacy structured transitions, NEVER let a same-second edit be silently
        // absorbed by the migration branch: require explicit content confirmation via
        // `legacy_cursor=comment:<id>:<updated_at>:<sha256>` whenever the live comment shares the
        // same timestamp, and record `unverifiedCommentTimestamps` if live is absent!
        const cid = canonicalTransition.commentId;
        const liveComment = (comments || []).find(c => String(c.id) === cid);
        let resolvedDigest = canonicalTransition.contentSha256 || null;
        if (!resolvedDigest) {
          const cursor = String(legacyCursor || '').trim();
          if (cursor) {
            const parsed = parseCommentLegacyCursor(cursor, cid, target);
            if (!sameTimestampInstant(parsed.confirmedUpdatedAt, canonicalTransition.updatedAt)) {
              throw new Error(
                `legacy_cursor timestamp (${parsed.confirmedUpdatedAt}) does not match pending transition ` +
                `(${canonicalTransition.updatedAt}) for comment #${cid}.`
              );
            }
            if (parsed.confirmedDigest) {
              resolvedDigest = parsed.confirmedDigest;
            }
          }
          if (!resolvedDigest && liveComment && sameTimestampInstant(liveComment.updated_at, canonicalTransition.updatedAt)) {
            const liveDigest = commentContentDigest(liveComment);
            throw new Error(
              `Digestless pending transition for comment #${cid} at ${canonicalTransition.updatedAt} matches the live ` +
              `upstream timestamp and cannot distinguish unchanged content from a same-second edit; verify what Feishu ` +
              `received and re-run with resolve_pending=delivered and ` +
              `legacy_cursor=comment:${cid}:${canonicalTransition.updatedAt}:${liveDigest} (or the exact delivered sha256).`
            );
          }
        }
        if (!isPlainObject(state.comments)) state.comments = {};
        state.comments[cid] = canonicalTransition.updatedAt;
        if (resolvedDigest) {
          const resolvedVersion = canonicalTransition.contentSha256
            ? (canonicalTransition.contentDigestVersion ?? 1)
            : (liveComment && resolvedDigest === commentContentDigest(liveComment) ? COMMENT_DIGEST_VERSION : 1);
          recordCommentDigestVersioned(state, cid, resolvedDigest, resolvedVersion);
          clearUnverifiedCommentTimestamp(state, cid);
          maybePromoteGlobalCommentDigestVersion(state);
        } else {
          // B30-15: Preserve unverifiedCommentTimestamps whenever an acknowledged transition lacks
          // a confirmed digest — even if liveComment exists with an older/regressed timestamp — so
          // a subsequent poll at the acknowledged second cannot silently absorb a same-second edit!
          if (isPlainObject(state.commentDigests)) delete state.commentDigests[cid];
          if (!isPlainObject(state.unverifiedCommentTimestamps)) state.unverifiedCommentTimestamps = {};
          state.unverifiedCommentTimestamps[cid] = canonicalTransition.updatedAt;
        }
      }
      delete state.pending;
      save();
      return 'cleared';
    }
    if (hasRawNextState && !String(legacyCursor || '').trim()) {
      throw new Error(
        `Structured pending record (${target}) has a malformed cursor transition (nextState); ` +
        `retaining pending record for recovery. Supply an explicit legacy_cursor with resolve_pending=delivered ` +
        `or use resolve_pending=reprepare after manual verification.`
      );
    }
    // Legacy URL-only pending record (lacking nextState): require explicit cursor confirmation
    // so marking delivered can NEVER silently clear and re-send the same item (P2-13) or silently
    // absorb a same-second edit without delivered content confirmation (B28-24).
    const cursor = String(legacyCursor || '').trim();
    const commentMatch = String(target).match(/#issuecomment-(\d+)$/);
    if (commentMatch) {
      const commentId = commentMatch[1];
      const liveComment = (comments || []).find(c => String(c.id) === commentId);
      if (!cursor) {
        const hint = liveComment
          ? `comment:${commentId}:${liveComment.updated_at}:${commentContentDigest(liveComment)}`
          : `deleted:${commentId}`;
        throw new Error(
          `Legacy pending record (${target}) has no saved cursor transition (nextState); ` +
          `refusing to clear and re-prepare automatically. Verify what Feishu received and re-run with ` +
          `resolve_pending=delivered and legacy_cursor=${hint} (or the exact delivered updated_at[:sha256]).`
        );
      }
      if (cursor === `deleted:${commentId}`) {
        if (liveComment) {
          throw new Error(
            `Legacy cursor ${cursor} rejected because comment #${commentId} still exists upstream ` +
            `(updated_at=${liveComment.updated_at}); confirm exact delivered timestamp and content digest instead.`
          );
        }
        delete state.pending;
        save();
        return 'cleared';
      }
      const { confirmedUpdatedAt, confirmedDigest } = parseCommentLegacyCursor(cursor, commentId, target);
      assertCursorTransitionMonotonic(
        state,
        { kind: 'comment', commentId, updatedAt: confirmedUpdatedAt },
        'legacy resolve_pending=delivered'
      );
      if (!confirmedDigest && liveComment && sameTimestampInstant(liveComment.updated_at, confirmedUpdatedAt)) {
        const liveDigest = commentContentDigest(liveComment);
        throw new Error(
          `Legacy cursor for ${target} at ${confirmedUpdatedAt} matches the live upstream timestamp without a content ` +
          `digest and cannot distinguish unchanged content from a same-second edit; verify what Feishu received and ` +
          `re-run with resolve_pending=delivered and legacy_cursor=comment:${commentId}:${confirmedUpdatedAt}:${liveDigest} ` +
          `(or the exact delivered content sha256).`
        );
      }
      if (!isPlainObject(state.comments)) state.comments = {};
      state.comments[commentId] = confirmedUpdatedAt;
      if (confirmedDigest) {
        // R45 F-15: Route confirmed legacy URL-only digests through the version-aware writer!
        // Recognize exact v2 or legacy v1 match against an unchanged live comment (migrating v1->v2
        // cleanly without re-queueing a duplicate edit), while preserving version 1 identity for
        // non-matching or absent live comments so genuine same-second edits are still detected.
        if (liveComment && sameTimestampInstant(liveComment.updated_at, confirmedUpdatedAt)) {
          const liveDigestV2 = commentContentDigest(liveComment);
          if (confirmedDigest === liveDigestV2) {
            recordCommentDigestV2(state, commentId, liveDigestV2);
          } else if (matchesLegacyCommentDigestV1(confirmedDigest, liveComment)) {
            recordCommentDigestV2(state, commentId, liveDigestV2);
          } else {
            recordCommentDigestVersioned(state, commentId, confirmedDigest, 1);
          }
        } else {
          recordCommentDigestVersioned(state, commentId, confirmedDigest, 1);
        }
        clearUnverifiedCommentTimestamp(state, commentId);
        maybePromoteGlobalCommentDigestVersion(state);
      } else {
        // B30-15: Preserve unverifiedCommentTimestamps whenever an acknowledged legacy transition
        // lacks a confirmed digest (including when liveComment is regressed/older)!
        if (isPlainObject(state.commentDigests)) delete state.commentDigests[commentId];
        if (isPlainObject(state.commentDigestVersions)) {
          delete state.commentDigestVersions[commentId];
          if (Object.keys(state.commentDigestVersions).length === 0) delete state.commentDigestVersions;
        }
        if (!isPlainObject(state.unverifiedCommentTimestamps)) state.unverifiedCommentTimestamps = {};
        state.unverifiedCommentTimestamps[commentId] = confirmedUpdatedAt;
      }
      delete state.pending;
      save();
      return 'cleared';
    }

    // Legacy issue-level metadata pending record
    const currentMeta = issue ? metadata(issue) : '';
    if (!cursor) {
      throw new Error(
        `Legacy metadata pending record (${target}) has no saved cursor transition (nextState); ` +
        `refusing to clear and re-prepare automatically. Verify what Feishu received and re-run with ` +
        `resolve_pending=delivered and legacy_cursor=metadata:${currentMeta}`
      );
    }
    const metaPrefix = 'metadata:';
    if (!cursor.startsWith(metaPrefix) || cursor.length <= metaPrefix.length) {
      throw new Error(`Invalid legacy_cursor for metadata record ${target}: expected 'metadata:<json>'.`);
    }
    const confirmedMeta = parseCanonicalMetadataCursor(cursor.slice(metaPrefix.length));
    state.metadata = confirmedMeta;
    delete state.pending;
    save();
    return 'cleared';
  }
  if (action === 'retry') {
    if (!isStructured || !hasNextState) {
      throw new Error(
        `Pending record (${target}) lacks a complete message payload and valid cursor transition (nextState) to replay safely; ` +
        `if not delivered, re-run with resolve_pending=reprepare; if already delivered, re-run with ` +
        `resolve_pending=delivered AND explicit legacy_cursor confirmation.`
      );
    }
    assertCursorTransitionMonotonic(state, canonicalTransition, 'resolve_pending=retry');
    // Keep the stored pending object (original text + exact cursor transition) intact so retry
    // replays the exact failed notification instead of losing deleted/edited upstream content.
    save();
    return 'replay';
  }
  if (action === 'reprepare') {
    delete state.pending;
    save();
    return 'cleared';
  }
  throw new Error(`Unsupported resolve_pending action: ${action}`);
}

/**
 * Verify that an actions/cache/save actually persisted remotely via exact-key readback (no restore-keys)
 * and byte-for-byte comparison against the expected local snapshot (P2-12).
 */
function verifyRemoteCheckpoint({ phase, expectedFile, restoredFile, cacheHit, matchedKey, expectedKey, core }) {
  const hit = String(cacheHit || '').trim().toLowerCase() === 'true';
  const matched = String(matchedKey || '').trim();
  const expected = String(expectedKey || '').trim();
  const cleanupExpected = () => {
    try { fs.unlinkSync(expectedFile); } catch {}
  };
  if (!expected) {
    cleanupExpected();
    throw new Error(`Remote ${phase} checkpoint verification missing expectedKey`);
  }
  if (!hit || matched !== expected) {
    cleanupExpected();
    const detail = phase === 'pending'
      ? `Remote pending checkpoint save was NOT confirmed (cache-hit=${cacheHit}, matched=${matched || 'none'}, expected=${expected}); refusing to send Feishu webhook.`
      : `Remote committed cursor save was NOT confirmed (cache-hit=${cacheHit}, matched=${matched || 'none'}, expected=${expected}); manual verification required because delivery may already have occurred.`;
    if (core && typeof core.setFailed === 'function') core.setFailed(detail);
    throw new Error(detail);
  }
  if (!fs.existsSync(expectedFile) || !fs.existsSync(restoredFile)) {
    cleanupExpected();
    const detail = `Remote ${phase} checkpoint readback file missing (expected=${fs.existsSync(expectedFile)}, restored=${fs.existsSync(restoredFile)}).`;
    if (core && typeof core.setFailed === 'function') core.setFailed(detail);
    throw new Error(detail);
  }
  const expectedBytes = fs.readFileSync(expectedFile);
  const restoredBytes = fs.readFileSync(restoredFile);
  cleanupExpected();
  if (!expectedBytes.equals(restoredBytes)) {
    const detail = `Remote ${phase} checkpoint readback content mismatch for key ${expected}; refusing to proceed.`;
    if (core && typeof core.setFailed === 'function') core.setFailed(detail);
    throw new Error(detail);
  }
  if (core && typeof core.info === 'function') {
    core.info(`Verified remote ${phase} checkpoint persistence (${expected}, ${restoredBytes.length} bytes).`);
  }
  return { verified: true, phase, key: expected, bytes: restoredBytes.length };
}

const GENERATION_ARTIFACT_RE = /^upstream-5412-gen-(\d+)-(pending|committed)-/;

/**
 * Query authoritative non-evictable workflow artifacts to establish the highest committed/pending
 * cursor generation persisted outside the evictable Actions prefix cache (B10-22).
 */
async function queryAuthoritativeMaxGeneration({ github, context }) {
  if (!github?.rest?.actions?.listArtifactsForRepo || !context?.repo?.owner || !context?.repo?.repo) {
    return { known: false, maxGeneration: 0, reason: 'actions-artifacts-api-unavailable' };
  }
  try {
    let maxGeneration = 0;
    let expiredMaxGeneration = 0;
    let activeCount = 0;
    let expiredCount = 0;
    let latestArtifact = null;
    let latestCreatedAt = null;
    let latestExpiresAt = null;
    const listFn = github.rest.actions.listArtifactsForRepo;
    let artifacts = [];
    if (typeof github.paginate === 'function') {
      artifacts = await github.paginate(listFn, {
        owner: context.repo.owner,
        repo: context.repo.repo,
        per_page: 100,
      });
    } else {
      const resp = await listFn({
        owner: context.repo.owner,
        repo: context.repo.repo,
        per_page: 100,
      });
      artifacts = resp?.data?.artifacts || [];
    }
    for (const art of artifacts) {
      if (!art) continue;
      const m = String(art.name || '').match(GENERATION_ARTIFACT_RE);
      if (!m) continue;
      const gen = Number.parseInt(m[1], 10);
      if (!Number.isInteger(gen) || gen <= 0) continue;
      if (art.expired) {
        expiredCount += 1;
        if (gen > expiredMaxGeneration) expiredMaxGeneration = gen;
        continue;
      }
      activeCount += 1;
      if (gen > maxGeneration) {
        maxGeneration = gen;
        latestArtifact = art.name;
        latestCreatedAt = art.created_at || null;
        latestExpiresAt = art.expires_at || null;
      }
    }
    return {
      known: true,
      maxGeneration,
      expiredMaxGeneration,
      activeCount,
      expiredCount,
      latestArtifact,
      latestCreatedAt,
      latestExpiresAt,
    };
  } catch (err) {
    return { known: false, maxGeneration: 0, expiredMaxGeneration: 0, activeCount: 0, expiredCount: 0, latestCreatedAt: null, latestExpiresAt: null, reason: err?.message || String(err) };
  }
}

/**
 * B22-77: Verify that an `actions/upload-artifact` step actually created a positive artifact ID
 * AND that authoritative Actions artifact readback confirms the uploaded generation artifact exists
 * with matching ID and generation floor BEFORE allowing delivery or acknowledging completion!
 */
async function verifyAuthoritativeGenerationUpload({
  phase,
  artifactId,
  expectedArtifactName,
  expectedGeneration,
  github,
  context,
  core,
}) {
  const rawId = String(artifactId ?? '').trim();
  const expName = String(expectedArtifactName ?? '').trim();
  const expGen = Number.parseInt(String(expectedGeneration ?? ''), 10);
  const fail = (detail) => {
    if (core && typeof core.setFailed === 'function') core.setFailed(detail);
    throw new Error(detail);
  };
  if (!/^[1-9]\d*$/.test(rawId)) {
    fail(
      `Authoritative ${phase} generation artifact upload did not return a positive artifact-id ` +
      `(got ${JSON.stringify(artifactId)}, expected artifact ${expName}); refusing to proceed.`
    );
  }
  const numericId = Number(rawId);
  if (!expName || !Number.isInteger(expGen) || expGen <= 0) {
    fail(`Invalid expected generation artifact verification inputs (name=${expName}, gen=${expectedGeneration}).`);
  }
  if (!github?.rest?.actions?.listArtifactsForRepo || !context?.repo?.owner || !context?.repo?.repo) {
    fail(`Cannot read back authoritative ${phase} generation artifact ${expName}: GitHub Actions artifacts API unavailable.`);
  }
  const listFn = github.rest.actions.listArtifactsForRepo;
  let artifacts = [];
  if (typeof github.paginate === 'function') {
    artifacts = await github.paginate(listFn, {
      owner: context.repo.owner,
      repo: context.repo.repo,
      per_page: 100,
    });
  } else {
    const resp = await listFn({
      owner: context.repo.owner,
      repo: context.repo.repo,
      per_page: 100,
    });
    artifacts = resp?.data?.artifacts || [];
  }
  const matched = artifacts.find(
    a => a && !a.expired && Number(a.id) === numericId && String(a.name || '') === expName
  );
  if (!matched) {
    fail(
      `Authoritative ${phase} generation artifact readback failed: active artifact id=${numericId} ` +
      `name=${expName} was not found in repository artifacts; refusing to proceed.`
    );
  }
  const m = String(matched.name || '').match(GENERATION_ARTIFACT_RE);
  const observedGen = m ? Number.parseInt(m[1], 10) : 0;
  if (!Number.isInteger(observedGen) || observedGen < expGen) {
    fail(
      `Authoritative ${phase} generation artifact ${expName} parsed generation (${observedGen}) ` +
      `does not meet expected generation (${expGen}); refusing to proceed.`
    );
  }
  if (core && typeof core.info === 'function') {
    core.info(`Verified authoritative ${phase} generation artifact id=${numericId} (${expName}, generation=${observedGen}).`);
  }
  return { verified: true, phase, artifactId: numericId, artifactName: expName, generation: observedGen };
}

function advanceGeneration(state, floor = 0) {
  const cur = Number.isInteger(state.generation) && state.generation >= 0 ? state.generation : 0;
  const base = Math.max(cur, Number.isInteger(floor) && floor >= 0 ? floor : 0);
  state.generation = base + 1;
  return state.generation;
}

/**
 * Phase 1 (Prepare): Inspect upstream state and queue at most ONE pending delivery into `state.pending`
 * WITHOUT sending any network notification. The workflow commits this state to remote durable cache
 * and records the authoritative generation outside the evictable cache BEFORE Phase 2 (`deliverPending`)
 * sends the webhook, so runner loss or stale prefix-cache restores never double-send (B10-22).
 */
function prepareNextDelivery(state, issue, comments, save, options = {}) {
  // B22-76 & B31-28: Fail closed on malformed restored state BEFORE computing deltas or mutating!
  validateRestoredCursorState(state);
  // B31-27: Canonicalize upstream comments by ID before computing deltas or saving baselines!
  comments = canonicalizeCommentsSnapshot(comments);
  const explicitBaselineInit = options.allowBaselineInit === true;
  const allowBaselineInit = options.allowBaselineInit !== undefined ? Boolean(options.allowBaselineInit) : true;
  const reconcileV1Migration = Boolean(options.reconcileV1Migration);
  const restoredFromV1 = Boolean(options.restoredFromV1);
  const authGen = options.authoritativeGeneration || null;
  const authMax = (authGen && authGen.known && Number.isInteger(authGen.maxGeneration)) ? authGen.maxGeneration : 0;
  const authExpiredMax = (authGen && authGen.known && Number.isInteger(authGen.expiredMaxGeneration)) ? authGen.expiredMaxGeneration : 0;
  const authExpiredCount = (authGen && authGen.known && Number.isInteger(authGen.expiredCount)) ? authGen.expiredCount : 0;
  // B13-27: Compute max observed generation across BOTH active and expired artifacts before stale
  // and baseline decisions so an older active artifact can never hide a higher expired generation!
  const effectiveFloor = Math.max(authMax, authExpiredMax);
  const restoredGen = Number.isInteger(state.generation) && state.generation >= 0 ? state.generation : 0;
  const isEstablishedWatcher = Boolean(state.version) || restoredGen > 0 || restoredFromV1 || authExpiredCount > 0 || authExpiredMax > 0;

  if (reconcileV1Migration && allowBaselineInit) {
    throw new Error(
      'Refusing to combine reconcile_v1_migration=true with initialize_baseline=true; choose reconcile_v1_migration=true to preserve unseen v1 deltas or initialize_baseline=true to reset.'
    );
  }
  if (reconcileV1Migration && (!restoredFromV1 || !state.version)) {
    throw new Error(
      'reconcile_v1_migration=true requires a restored legacy v1 state snapshot; refusing unverified migration.'
    );
  }

  // Compute unseen delta summary for diagnostic clarity when refusing unverified v1 migration (B15-36).
  const unseenCommentIds = (state && state.version && isPlainObject(state.comments))
    ? comments.filter(c => {
      const storedTs = state.comments[c.id];
      if (!storedTs) return true;
      const cmp = compareTimestampInstants(c.updated_at, storedTs);
      if (cmp !== null && cmp < 0) return false;
      if (cmp !== 0) return true;
      const storedDg = isPlainObject(state.commentDigests) ? state.commentDigests[c.id] : undefined;
      return Boolean(storedDg && storedDg !== commentContentDigest(c));
    }).map(c => c.id)
    : [];
  const unseenMetadataChanged = Boolean(
    state && state.version && state.metadata
    && canonicalizeStoredMetadataCursor(state.metadata, 'state.metadata') !== metadata(issue)
  );

  if (authGen) {
    // B17-21: Always require a verified authoritative generation inventory (`authGen.known === true`)
    // BEFORE delivery OR baseline initialization (even on cache miss with initialize_baseline=true!),
    // so an API outage can NEVER write a stale generation=1 baseline that the next run rejects!
    if (!authGen.known) {
      throw new Error(
        `Cannot establish authoritative latest cursor generation outside evictable cache (${authGen.reason || 'unknown'}); ` +
        (state.version
          ? `refusing delivery or recovery on restored cursor while authoritative lookup is unavailable.`
          : allowBaselineInit
            ? `refusing baseline initialization while authoritative generation inventory is unavailable. Retry once the GitHub Actions artifacts API is reachable.`
            : `refusing automatic delivery to prevent replay. Re-run with initialize_baseline=true after manual verification once authoritative inventory is reachable.`)
      );
    }
    // B12-24 & B15-36: Distinguish an empty/all-expired generation inventory for an established watcher
    // from an initial bootstrap! For a restored v1 snapshot with a genuinely empty pre-v2 generation
    // inventory (effectiveFloor === 0 && authExpiredCount === 0), require explicit `reconcile_v1_migration=true`
    // (which preserves & delivers unseen deltas!) rather than forcing a baseline reset that absorbs them.
    const verifiedReconciledV1 = (
      reconcileV1Migration
      && restoredFromV1
      && Boolean(state.version)
      && authGen.known
      && effectiveFloor === 0
      && authExpiredCount === 0
    );
    if (authGen.known && authMax === 0 && isEstablishedWatcher && !allowBaselineInit && !verifiedReconciledV1) {
      const deltaNote = (unseenCommentIds.length > 0 || unseenMetadataChanged)
        ? ` Unseen local v1 deltas detected (comments=${JSON.stringify(unseenCommentIds)}, metadataChanged=${unseenMetadataChanged}).`
        : '';
      const guidance = (restoredFromV1 && effectiveFloor === 0 && authExpiredCount === 0)
        ? 'Re-run with reconcile_v1_migration=true to preserve and deliver unseen v1 deltas, or initialize_baseline=true to reset and absorb them after verifying Feishu.'
        : 'Re-run with initialize_baseline=true after verifying Feishu.';
      throw new Error(
        `Authoritative generation inventory is empty or all-expired (expiredCount=${authExpiredCount}, restoredGeneration=${restoredGen}) ` +
        `for an established watcher; refusing automatic delivery without a verified authoritative generation floor.${deltaNote} ${guidance}`
      );
    }
    if (authGen.known && effectiveFloor > 0) {
      if (restoredGen < effectiveFloor && !allowBaselineInit) {
        throw new Error(
          `Restored cache snapshot generation (${restoredGen}) is behind authoritative latest generation (${effectiveFloor}) ` +
          `[active=${authMax}, expired=${authExpiredMax}]; ` +
          `refusing automatic delivery to prevent replaying an already-delivered notification. ` +
          `Re-run with initialize_baseline=true after verifying Feishu.`
        );
      }
    }
  }

  // B14-06, B20-14 & B29-13: Reject combining initialize_baseline=true with ANY resolve_pending!=none
  // (including delivered, reprepare, retry, or skipped) on BOTH stale and current baselines BEFORE
  // any save or pending transition! When initialize_baseline=true with resolve_pending=none is
  // explicitly requested, ALWAYS absorb current upstream metadata and comments without notification.
  const requestedResolvePending = String(options.resolvePending || 'none').trim().toLowerCase();
  const explicitResetBaseline = explicitBaselineInit && requestedResolvePending === 'none';
  const needsReconcileBaseline = allowBaselineInit && (
    !state.version
    || (effectiveFloor > 0 && restoredGen < effectiveFloor)
    || (authGen && authGen.known && authMax === 0 && isEstablishedWatcher)
  );
  if (explicitBaselineInit && requestedResolvePending !== 'none') {
    throw new Error(
      `Refusing to combine initialize_baseline=true with resolve_pending=${requestedResolvePending} ` +
      `(restoredGeneration=${restoredGen}, authoritativeFloor=${effectiveFloor}); ` +
      `initialize_baseline=true requires resolve_pending=none.`
    );
  }
  if (allowBaselineInit && requestedResolvePending !== 'none') {
    if (needsReconcileBaseline || requestedResolvePending === 'retry') {
      throw new Error(
        `Refusing to combine initialize_baseline=true with resolve_pending=${requestedResolvePending} ` +
        `(restoredGeneration=${restoredGen}, authoritativeFloor=${effectiveFloor}); ` +
        `run initialize_baseline=true with resolve_pending=none first to rebuild a verified baseline.`
      );
    }
  }

  if (explicitResetBaseline || needsReconcileBaseline) {
    // B32-30 & B34-34: Build and strictly validate the candidate baseline cursor BEFORE mutating
    // generation or replacing `state`, preserving the last good state untouched on any failure!
    const nextMeta = metadata(issue);
    const curGen = Number.isInteger(state.generation) && state.generation >= 0 ? state.generation : 0;
    const baseGen = Math.max(curGen, Number.isInteger(effectiveFloor) && effectiveFloor >= 0 ? effectiveFloor : 0);
    const candidateState = {
      version: 1,
      generation: baseGen + 1,
      metadata: nextMeta,
      comments: Object.fromEntries(comments.map(c => [String(c.id), c.updated_at])),
      commentDigests: Object.fromEntries(comments.map(c => [String(c.id), commentContentDigest(c)])),
      commentDigestVersion: COMMENT_DIGEST_VERSION,
    };
    validateRestoredCursorState(candidateState, { requireEstablished: true });
    for (const k of Object.keys(state)) delete state[k];
    Object.assign(state, candidateState);
    save();
    return { status: 'baseline-initialized', hasPending: false, generation: state.generation };
  }

  const pendingAction = resolvePendingIfRequested(
    state,
    issue,
    comments,
    save,
    options.resolvePending,
    options.legacyCursor,
    {
      expectedPendingGeneration: options.expectedPendingGeneration,
      expectedPendingId: options.expectedPendingId,
    }
  );

  if (pendingAction === 'replay') {
    advanceGeneration(state, effectiveFloor);
    save();
    return { status: 'pending-retrying', hasPending: true, url: state.pending.url, generation: state.generation };
  }

  if (!state.version) {
    if (!allowBaselineInit) {
      throw new Error('Upstream watch state missing (possible cache eviction); refusing silent baseline reset. Re-run with initialize_baseline=true after manual verification.');
    }
    const nextMeta = metadata(issue);
    const curGen = Number.isInteger(state.generation) && state.generation >= 0 ? state.generation : 0;
    const baseGen = Math.max(curGen, Number.isInteger(effectiveFloor) && effectiveFloor >= 0 ? effectiveFloor : 0);
    const candidateState = {
      version: 1,
      generation: baseGen + 1,
      metadata: nextMeta,
      comments: Object.fromEntries(comments.map(c => [String(c.id), c.updated_at])),
      commentDigests: Object.fromEntries(comments.map(c => [String(c.id), commentContentDigest(c)])),
      commentDigestVersion: COMMENT_DIGEST_VERSION,
    };
    validateRestoredCursorState(candidateState, { requireEstablished: true });
    for (const k of Object.keys(state)) delete state[k];
    Object.assign(state, candidateState);
    save();
    return { status: 'baseline-initialized', hasPending: false, generation: state.generation };
  }
  if (state.version !== 1) throw new Error('Unsupported cursor version');

  const currentMeta = metadata(issue);
  const canonicalPrevMeta = canonicalizeStoredMetadataCursor(state.metadata, 'state.metadata');
  if (canonicalPrevMeta !== currentMeta) {
    // B16-22 & B27-42: Compare canonicalized stored prior state with new state so closed-to-closed
    // label edits report `edited`, open-to-closed reports `closed`, closed-to-open reports `reopened`,
    // and semantically identical JSON spacing never triggers a spurious notification!
    const prevMeta = JSON.parse(canonicalPrevMeta);
    const prevState = typeof prevMeta[1] === 'string' ? prevMeta[1] : null;
    const prevReason = prevMeta[2] !== undefined ? prevMeta[2] : null;
    let statusAction = 'edited';
    if (prevState !== 'closed' && issue.state === 'closed') {
      statusAction = 'closed';
    } else if (prevState === 'closed' && issue.state === 'open') {
      statusAction = 'reopened';
    }
    const reasonLine = (issue.state_reason !== undefined && issue.state_reason !== prevReason && issue.state_reason)
      ? `\n原因：${issue.state_reason}`
      : '';
    const bodyOnly = clean(
      `Parameter Foundry 上游申请有更新\n${issue.title}\n状态：${issue.state}${reasonLine}\n标签：${extractCanonicalLabelNames(issue.labels).join(', ')}`
    );
    const issueUrl = typeof issue.html_url === 'string' ? issue.html_url.trim() : '';
    if (!isValidUpstreamTargetUrl(issueUrl, UPSTREAM_TARGET, null)) {
      throw new Error(
        `Malformed or mismatched upstream issue html_url (${JSON.stringify(issue.html_url)}); refusing undeliverable pending metadata transition.`
      );
    }
    const candidatePending = {
      eventKind: 'issue_updated',
      action: statusAction,
      url: issueUrl,
      body: bodyOnly,
      text: clean(`${bodyOnly}\n${issueUrl}`),
      issueTitle: issue.title,
      nextState: { metadata: currentMeta },
    };
    candidatePending.pendingId = computePendingTransitionId(candidatePending);
    if (!parseCanonicalCursorTransition(candidatePending)) {
      throw new Error('Constructed pending issue metadata transition failed canonical validation; refusing to save.');
    }
    advanceGeneration(state, effectiveFloor);
    state.pending = candidatePending;
    save();
    return { status: 'pending-prepared', hasPending: true, url: issueUrl, generation: state.generation, pendingId: state.pending.pendingId };
  }

  if (!isPlainObject(state.comments)) state.comments = {};
  const priorInconsistentJson = JSON.stringify(isPlainObject(state.inconsistentObservations) ? state.inconsistentObservations : null);
  let migratedCommentDigests = false;
  const inconsistentObservations = [];
  for (const c of comments) {
    const cid = String(c.id);
    const curDigest = commentContentDigest(c);
    const storedTs = state.comments[cid];
    const hasStoredTs = Boolean(storedTs);
    const tsCmp = hasStoredTs ? compareTimestampInstants(c.updated_at, storedTs) : 1;
    if (hasStoredTs && tsCmp === null) {
      throw new Error(
        `Invalid ISO-8601 timestamp while comparing comment #${cid} (stored=${storedTs}, upstream=${c.updated_at}).`
      );
    }
    if (hasStoredTs && tsCmp < 0) {
      // B23-50: Upstream returned a regressed/older timestamp (t1 < t2) for an already delivered
      // comment. Retain the higher cursor (t2) and its content digest, record the inconsistent
      // observation for retry, and NEVER roll back or re-deliver the older revision!
      if (!isPlainObject(state.inconsistentObservations)) state.inconsistentObservations = {};
      const obs = {
        commentId: cid,
        observedUpdatedAt: c.updated_at,
        retainedUpdatedAt: storedTs,
        observedSha256: curDigest,
      };
      state.inconsistentObservations[cid] = obs;
      inconsistentObservations.push(obs);
      continue;
    }
    if (isPlainObject(state.inconsistentObservations) && state.inconsistentObservations[cid]) {
      delete state.inconsistentObservations[cid];
      if (Object.keys(state.inconsistentObservations).length === 0) {
        delete state.inconsistentObservations;
      }
    }
    const tsMatches = hasStoredTs && tsCmp === 0;
    const storedDigest = isPlainObject(state.commentDigests) ? state.commentDigests[cid] : undefined;
    const storedDigestVersion = effectiveCommentDigestVersion(state, cid);
    if (tsMatches) {
      if (storedDigest === curDigest) {
        if (storedDigestVersion !== COMMENT_DIGEST_VERSION) {
          recordCommentDigestV2(state, cid, curDigest);
          migratedCommentDigests = true;
        }
        clearUnverifiedCommentTimestamp(state, cid);
        continue;
      }
      if (storedDigest !== undefined && storedDigestVersion !== COMMENT_DIGEST_VERSION && matchesLegacyCommentDigestV1(storedDigest, c)) {
        // R42 F-18 & R43 F-14: Quietly migrate pre-v2 comment digests per comment without
        // prematurely promoting global commentDigestVersion while other retained entries remain v1.
        recordCommentDigestV2(state, cid, curDigest);
        clearUnverifiedCommentTimestamp(state, cid);
        migratedCommentDigests = true;
        continue;
      }
      if (storedDigest === undefined) {
        // B28-24: If this timestamp came from a digestless legacy delivery/confirmation, NEVER
        // silently absorb current upstream bytes into commentDigests (a same-second edit could be
        // hidden!); fail closed requesting explicit content confirmation!
        const unverifiedTs = isPlainObject(state.unverifiedCommentTimestamps)
          ? state.unverifiedCommentTimestamps[cid]
          : undefined;
        if (unverifiedTs && sameTimestampInstant(unverifiedTs, storedTs)) {
          throw new Error(
            `Comment #${cid} at ${storedTs} was acknowledged without a content digest and cannot ` +
            `be distinguished from a same-second edit (current sha256=${curDigest}); verify Feishu ` +
            `and reconcile explicitly (initialize_baseline=true if already received).`
          );
        }
        // R45 F-16 & R46 F-12: Restrict silent timestamp-only digest migration strictly to
        // identifiable pre-digest legacy entries whose effective digest version (BOTH per-comment
        // `commentDigestVersions[cid]` AND global `commentDigestVersion`) is `undefined`. Never
        // silently absorb live bytes when ANY version is set (mixed-version or global v2 restore)!
        if (storedDigestVersion !== undefined) {
          throw new Error(
            `Incomplete v${storedDigestVersion} upstream watch state: comment #${cid} at ${storedTs} ` +
            `is missing a 'commentDigests' entry and cannot be silently migrated without risking a missed same-second edit.`
          );
        }
        // B22-76 & B23-49: Explicit migration of pre-digest legacy timestamp-only cursor entries:
        // record the current content digest without re-sending an already-seen comment, AND
        // persist the migrated digests via a bumped generation so CI commits them between runs!
        recordCommentDigestV2(state, cid, curDigest);
        migratedCommentDigests = true;
        continue;
      }
      // Same timestamp, DIFFERENT content digest -> genuine same-second comment edit!
    }
    const isEdit = hasStoredTs;
    const commentUrl = typeof c.html_url === 'string' ? c.html_url.trim() : '';
    const commentAuthor = c.user?.login || 'GitHub';
    const bodyOnly = clean(
      `Parameter Foundry 上游申请 · ${isEdit ? '评论已编辑' : '新评论'}\n` +
      `${isEdit ? `评论作者：${commentAuthor}（编辑者未核实）` : commentAuthor}\n` +
      `${truncateCodePoints(c.body, 700)}`
    );
    const candidatePending = {
      eventKind: isEdit ? 'comment_edited' : 'comment_created',
      action: isEdit ? 'edited' : 'created',
      actor: commentAuthor,
      url: commentUrl,
      body: bodyOnly,
      text: clean(`${bodyOnly}\n${commentUrl}`),
      issueTitle: issue.title,
      nextState: { commentId: cid, updatedAt: c.updated_at, contentSha256: curDigest, contentDigestVersion: COMMENT_DIGEST_VERSION },
    };
    candidatePending.pendingId = computePendingTransitionId(candidatePending);
    const candidateTransition = parseCanonicalCursorTransition(candidatePending);
    if (!candidateTransition) {
      throw new Error(
        `Constructed pending comment #${cid} transition failed canonical validation (url=${JSON.stringify(c.html_url)}); ` +
        'refusing to advance generation or checkpoint undeliverable state.'
      );
    }
    assertCursorTransitionMonotonic(state, candidateTransition, 'preparePending');
    // B09: Preserve `unverifiedCommentTimestamps[cid]` across pending preparation and
    // cancellation/repreparation; clear it ONLY when a digest-backed transition commits
    // (`deliverPending`) or matches an already-verified digest.
    advanceGeneration(state, effectiveFloor);
    state.pending = candidatePending;
    save();
    return { status: 'pending-prepared', hasPending: true, url: commentUrl, generation: state.generation, pendingId: state.pending.pendingId };
  }

  const afterInconsistentJson = JSON.stringify(isPlainObject(state.inconsistentObservations) ? state.inconsistentObservations : null);
  const inconsistentObservationsChanged = afterInconsistentJson !== priorInconsistentJson;

  // B16-10 & B24-23: Evaluate checkpoint renewal BEFORE returning `inconsistent-regression` so
  // repeated stale upstream observations NEVER prevent renewing an expiring generation artifact,
  // and persist BOTH new/updated inconsistent observations AND cleared inconsistencies!
  let renewalDue = false;
  if (authGen && authGen.known && authMax > 0) {
    const nowMs = Number.isFinite(options.nowMs) ? Number(options.nowMs) : Date.now();
    const renewAfterDays = Number.isFinite(options.renewalIntervalDays) ? Number(options.renewalIntervalDays) : 45;
    const minRemainingDays = Number.isFinite(options.renewalRemainingDays) ? Number(options.renewalRemainingDays) : 30;
    const dayMs = 24 * 60 * 60 * 1000;
    const createdMs = authGen.latestCreatedAt ? Date.parse(authGen.latestCreatedAt) : NaN;
    const expiresMs = authGen.latestExpiresAt ? Date.parse(authGen.latestExpiresAt) : NaN;
    const dueByAge = Number.isFinite(createdMs) && (nowMs - createdMs >= renewAfterDays * dayMs);
    const dueByExpiry = Number.isFinite(expiresMs) && (expiresMs - nowMs <= minRemainingDays * dayMs);
    renewalDue = dueByAge || dueByExpiry;
  }

  let persistedResolution = false;
  if (restoredFromV1 || pendingAction === 'resolved' || pendingAction === 'cleared') {
    advanceGeneration(state, effectiveFloor);
    save();
    if (restoredFromV1) {
      return { status: 'migrated-v1', hasPending: false, persisted: true, generation: state.generation, inconsistentObservations };
    }
    persistedResolution = true;
  } else if (migratedCommentDigests) {
    // B23-49, R42 F-18 & R43 F-14: Promote global commentDigestVersion to v2 ONLY once EVERY
    // retained comment in state.comments has been migrated to v2; partial/stale polls retain
    // per-comment versions so unmigrated retained comments are not falsely flagged as edited!
    maybePromoteGlobalCommentDigestVersion(state);
    advanceGeneration(state, effectiveFloor);
    save();
    return { status: 'migrated-digests', hasPending: false, persisted: true, generation: state.generation, inconsistentObservations };
  }

  if (inconsistentObservations.length > 0) {
    const shouldAdvance = renewalDue || inconsistentObservationsChanged;
    if (shouldAdvance && !persistedResolution) {
      advanceGeneration(state, effectiveFloor);
    }
    const wasPersisted = persistedResolution || shouldAdvance;
    if (wasPersisted) {
      save();
    }
    return {
      status: 'inconsistent-regression',
      hasPending: false,
      persisted: wasPersisted,
      renewed: renewalDue,
      generation: Number.isInteger(state.generation) ? state.generation : 0,
      inconsistentObservations,
    };
  }

  if (inconsistentObservationsChanged) {
    if (!persistedResolution) {
      advanceGeneration(state, effectiveFloor);
    }
    save();
    return { status: 'inconsistency-cleared', hasPending: false, persisted: true, renewed: renewalDue, generation: state.generation };
  }

  if (renewalDue) {
    if (!persistedResolution) {
      advanceGeneration(state, effectiveFloor);
    }
    save();
    return { status: 'idle-refresh', hasPending: false, persisted: true, renewed: true, generation: state.generation };
  }

  if (persistedResolution) {
    // B33-37: Report resolved pending state accurately as persisted instead of falling through
    // to up-to-date with persisted=false!
    return { status: 'pending-resolved', hasPending: false, persisted: true, generation: state.generation };
  }

  return { status: 'up-to-date', hasPending: false, persisted: false, generation: Number.isInteger(state.generation) ? state.generation : 0 };
}

/**
 * Phase 2 (Deliver): Send the already remotely-checkpointed `state.pending` item and advance the cursor.
 */
async function deliverPending(state, send, save, options = {}) {
  const logger = typeof options.logger === 'function' ? options.logger : null;
  // B22-76 & B25-25: Validate restored cursor version & required fields strictly BEFORE sending!
  validateRestoredCursorState(state, { requireEstablished: true });
  if (!state.pending || typeof state.pending !== 'object' || !state.pending.text) {
    throw new Error('No prepared pending delivery found');
  }
  const canonicalTransition = parseCanonicalCursorTransition(state.pending);
  if (!canonicalTransition) {
    throw new Error(
      `Pending delivery (${state.pending.url || 'unknown'}) lacks a valid cursor transition (nextState); ` +
      `refusing to send without advancing cursor. Use resolve_pending=reprepare or resolve_pending=delivered with legacy_cursor.`
    );
  }
  // B27-24: Recompute and verify pendingId immediately before invoking send() so a tampered
  // outbound body/actor/issueTitle can never be sent while advancing the original cursor!
  assertPendingPayloadIntegrity(state.pending, 'pending delivery');
  // B24-22: Reject stale/regressing pending comment transitions BEFORE invoking the external sender!
  assertCursorTransitionMonotonic(state, canonicalTransition, 'pending delivery');
  const pending = state.pending;
  // B24: Always log the validated generation, stable pending_id, and public target URL BEFORE
  // invoking the outbound sender (including retries) so operators can recover directly from a
  // failed run's log without exposing message payloads or secrets.
  if (logger) {
    logger(
      `Upstream watch delivery attempt: generation=${state.generation || 0} ` +
      `pending_id=${pending.pendingId || 'unknown'} url=${pending.url || 'unknown'}`
    );
  }
  await send(pending.text, pending);
  if (canonicalTransition.kind === 'metadata') {
    state.metadata = canonicalTransition.metadata;
  } else {
    // B25-26 & B28-24: Update timestamp + digest atomically as one tuple. When a digestless legacy
    // pending transition is delivered, clear stale prior digest AND mark this timestamp unverified
    // so a same-second edit at that timestamp is never silently absorbed by digest migration!
    if (!isPlainObject(state.comments)) state.comments = {};
    state.comments[canonicalTransition.commentId] = canonicalTransition.updatedAt;
    if (canonicalTransition.contentSha256) {
      // R44 F-16: Only record as v2 when the pending transition itself was stamped with v2;
      // legacy/unversioned pending digests stay v1 until matched against the live comment.
      const digestVersion = canonicalTransition.contentDigestVersion ?? 1;
      recordCommentDigestVersioned(state, canonicalTransition.commentId, canonicalTransition.contentSha256, digestVersion);
      clearUnverifiedCommentTimestamp(state, canonicalTransition.commentId);
      maybePromoteGlobalCommentDigestVersion(state);
    } else {
      if (isPlainObject(state.commentDigests)) {
        delete state.commentDigests[canonicalTransition.commentId];
      }
      if (isPlainObject(state.commentDigestVersions)) {
        delete state.commentDigestVersions[canonicalTransition.commentId];
      }
      if (!isPlainObject(state.unverifiedCommentTimestamps)) state.unverifiedCommentTimestamps = {};
      state.unverifiedCommentTimestamps[canonicalTransition.commentId] = canonicalTransition.updatedAt;
    }
  }
  delete state.pending;
  advanceGeneration(state);
  save();
  return { delivered: true, url: pending.url, generation: state.generation };
}

/**
 * Combined helper for tests and callers providing a remote checkpoint hook `options.checkpointRemote`.
 * Loops until all pending changes are prepared -> remotely checkpointed -> delivered -> committed.
 */
async function reconcile(state, issue, comments, send, save, options = {}) {
  const checkpointRemote = options.checkpointRemote || (() => {});
  const canonicalComments = canonicalizeCommentsSnapshot(comments);
  // B31-27: Bound transitions for one fixed snapshot (at most existing pending + metadata + 1 per comment + final settle).
  const maxTransitions = canonicalComments.length + 3;
  let didInitial = false;
  let transitions = 0;
  while (true) {
    const res = prepareNextDelivery(state, issue, canonicalComments, save, didInitial ? { ...options, resolvePending: 'none' } : options);
    didInitial = true;
    if (!res.hasPending) {
      await checkpointRemote(structuredClone(state));
      return res;
    }
    transitions += 1;
    if (transitions > maxTransitions) {
      throw new Error(
        `Reconciliation exceeded bounded transition limit (${maxTransitions}) for a fixed snapshot; refusing non-convergent notification loop.`
      );
    }
    // Durable remote checkpoint MUST succeed BEFORE calling send().
    await checkpointRemote(structuredClone(state));
    await deliverPending(state, send, save);
    await checkpointRemote(structuredClone(state));
  }
}

function buildUpstreamMessage(text, pending, issueTitle, mention = '') {
  const url = String(pending?.url || String(text || '').split('\n').at(-1) || '').trim();
  let detailBody = typeof pending?.body === 'string' && pending.body.length > 0 ? pending.body : String(text || '');
  if (url) {
    const lines = detailBody.split('\n');
    if (lines.length > 1 && lines[lines.length - 1].trim() === url) {
      lines.pop();
      detailBody = lines.join('\n');
    }
  }
  let eventKind = pending?.eventKind;
  if (!eventKind) {
    if (pending?.nextState && pending.nextState.metadata !== undefined) {
      eventKind = 'issue_updated';
    } else if (String(text || '').includes('评论已编辑')) {
      eventKind = 'comment_edited';
    } else {
      eventKind = 'comment_created';
    }
  }
  const repository = { full_name: 'xykong/flux-markdown · Parameter Foundry upstream', html_url: url };
  const title = pending?.issueTitle || issueTitle || 'Parameter Foundry #5412';

  if (eventKind === 'connection_test') {
    return buildMessage('workflow_dispatch', {
      repository,
      issue: { number: 5412, title, body: detailBody, html_url: url },
      action: 'test',
      sender: { login: 'upstream-watch' },
    }, mention);
  }
  if (eventKind === 'issue_updated') {
    return buildMessage('issues', {
      repository,
      issue: { number: 5412, title, body: detailBody, html_url: url },
      action: pending?.action || 'edited',
      sender: { login: 'upstream-watch' },
    }, mention);
  }
  const commentAction = eventKind === 'comment_edited' ? 'edited' : (pending?.action || 'created');
  const commentAuthor = pending?.actor || 'upstream-watch';
  // B35-26: For observed comment edits, the upstream issues/comments API only returns the original
  // comment author (`c.user.login`), not the editor — label author separately and mark editor unverified.
  return buildMessage('issue_comment', {
    repository,
    issue: { number: 5412, title, html_url: url },
    action: commentAction,
    sender: commentAction === 'edited' ? undefined : { login: commentAuthor },
    comment: commentAction === 'edited'
      ? { author: commentAuthor, editor: null, body: detailBody, html_url: url }
      : { body: detailBody, html_url: url },
  }, mention);
}

function makeSender(issueTitle, sendImpl = sendMessage) {
  return async (text, pending) => sendImpl(
    buildUpstreamMessage(text, pending, issueTitle, process.env.FEISHU_MENTION_OPEN_ID),
    {
      url: process.env.FEISHU_WEBHOOK_URL,
      secret: process.env.FEISHU_WEBHOOK_SECRET,
    }
  );
}

async function runPrepare({ github, context, core, stateStore = null, sendImpl = sendMessage, nowMs = undefined }) {
  const target = { owner: 'jenkins-infra', repo: 'repository-permissions-updater', issue_number: 5412 };
  const testConnection = context.payload?.inputs?.test_connection === 'true'
    || context.payload?.inputs?.test_connection === true
    || process.env.UPSTREAM_TEST_CONNECTION === 'true';
  const allowBaselineInit = context.payload?.inputs?.initialize_baseline === 'true'
    || context.payload?.inputs?.initialize_baseline === true
    || process.env.UPSTREAM_ALLOW_BASELINE_INIT === 'true';
  const reconcileV1Migration = context.payload?.inputs?.reconcile_v1_migration === 'true'
    || context.payload?.inputs?.reconcile_v1_migration === true
    || process.env.UPSTREAM_RECONCILE_V1_MIGRATION === 'true';
  const resolvePending = String(context.payload?.inputs?.resolve_pending || process.env.UPSTREAM_RESOLVE_PENDING || 'none').trim();
  const pendingGeneration = String(context.payload?.inputs?.pending_generation ?? process.env.UPSTREAM_PENDING_GENERATION ?? '').trim();
  const pendingId = String(context.payload?.inputs?.pending_id ?? process.env.UPSTREAM_PENDING_ID ?? '').trim();
  const legacyCursor = String(context.payload?.inputs?.legacy_cursor || process.env.UPSTREAM_LEGACY_CURSOR || '').trim();

  // B16-11: Isolate test_connection into a pure test-only mode BEFORE touching state, cursor, or
  // real deliveries; reject conflicting reconciliation inputs before sending anything!
  if (testConnection) {
    if (allowBaselineInit || reconcileV1Migration || resolvePending.toLowerCase() !== 'none' || pendingGeneration.length > 0 || pendingId.length > 0 || legacyCursor.length > 0) {
      throw new Error(
        'Refusing to combine test_connection=true with state reconciliation options ' +
        '(initialize_baseline, reconcile_v1_migration, resolve_pending, pending_generation, pending_id, or legacy_cursor); ' +
        'run test_connection alone to isolate the connection check.'
      );
    }
    const issue = (await github.rest.issues.get(target)).data;
    const send = makeSender(issue.title, sendImpl);
    const bodyOnly = 'Parameter Foundry 上游通知连接测试：仅监控 #5412，新评论和状态变化将转发到本群。';
    await send(`${bodyOnly}\n${issue.html_url}`, {
      eventKind: 'connection_test',
      action: 'test',
      url: issue.html_url,
      body: bodyOnly,
      issueTitle: issue.title,
    });
    core.setOutput('has_pending', 'false');
    core.setOutput('state_status', 'connection-test-only');
    core.setOutput('generation', '0');
    core.info('Upstream watch connection test sent (test-only mode; cursor and pending deliveries untouched).');
    return { status: 'connection-test-only', hasPending: false, generation: 0 };
  }

  const issue = (await github.rest.issues.get(target)).data;
  const comments = await github.paginate(github.rest.issues.listComments, { ...target, per_page: 100 });
  const file = '.upstream-watch/state.json';
  const state = stateStore
    ? stateStore.read()
    : (fs.existsSync(file) ? JSON.parse(fs.readFileSync(file, 'utf8')) : {});
  const matchedKey = String(process.env.UPSTREAM_CACHE_MATCHED_KEY || '');
  const restoredFromV1 = matchedKey.startsWith('upstream-5412-v1-');
  const save = stateStore
    ? () => stateStore.write(state)
    : () => writeFileAtomic(file, JSON.stringify(state));

  const authoritativeGeneration = await queryAuthoritativeMaxGeneration({ github, context });
  const result = prepareNextDelivery(state, issue, comments, save, {
    allowBaselineInit,
    reconcileV1Migration,
    resolvePending,
    expectedPendingGeneration: pendingGeneration,
    expectedPendingId: pendingId,
    legacyCursor,
    restoredFromV1,
    authoritativeGeneration,
    nowMs,
  });
  core.setOutput('has_pending', result.hasPending ? 'true' : 'false');
  core.setOutput('state_status', result.status);
  core.setOutput('state_persisted', result.persisted ? 'true' : 'false');
  core.setOutput('generation', String(result.generation || state.generation || 0));
  if (result.hasPending && state.pending) {
    core.info(
      `Upstream watch prepare completed: ${result.status} ` +
      `(generation=${result.generation || state.generation || 0}, ` +
      `pending_id=${state.pending.pendingId || 'unknown'}, url=${state.pending.url || 'unknown'})`
    );
  } else {
    core.info(`Upstream watch prepare completed: ${result.status} (generation=${result.generation || state.generation || 0})`);
  }
  return result;
}

async function runDeliver({ core }) {
  const file = '.upstream-watch/state.json';
  const state = JSON.parse(fs.readFileSync(file, 'utf8'));
  const save = () => writeFileAtomic(file, JSON.stringify(state));
  const send = makeSender(state.pending?.issueTitle || 'Parameter Foundry #5412');
  const result = await deliverPending(state, send, save, {
    logger: (msg) => core.info(msg),
  });
  core.setOutput('generation', String(result.generation || state.generation || 0));
  core.info(`Upstream watch delivery accepted and cursor advanced: ${result.url} (generation=${result.generation || state.generation || 0})`);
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
  computePendingTransitionId,
  verifyRemoteCheckpoint,
  verifyAuthoritativeGenerationUpload,
  queryAuthoritativeMaxGeneration,
  validateRestoredCursorState,
  commentContentDigest,
  reconcile,
  buildUpstreamMessage,
  makeSender,
  runPrepare,
  runDeliver,
  run,
  writeFileAtomic,
};
