const { buildMessage, sendMessage } = require('./feishu-notify.cjs');
const fs = require('node:fs');
const path = require('node:path');
const clean = value => String(value || '').replace(/</g, '＜').replace(/>/g, '＞');
const metadata = issue => JSON.stringify([issue.title, issue.state, issue.state_reason, issue.labels.map(l=>l.name).sort()]);

function writeFileAtomic(file, content) {
  const dir = path.dirname(file);
  fs.mkdirSync(dir, { recursive: true });
  const tmp = `${file}.tmp.${process.pid}.${Date.now()}`;
  fs.writeFileSync(tmp, content, { mode: 0o600 });
  fs.renameSync(tmp, file);
}

async function reconcile(state, issue, comments, send, save, options = {}) {
  const allowBaselineInit = options.allowBaselineInit !== undefined ? Boolean(options.allowBaselineInit) : true;
  if (state.pending) throw new Error(`Delivery pending manual verification: ${state.pending}`);
  if (!state.version) {
    if (!allowBaselineInit) {
      throw new Error('Upstream watch state missing (possible cache eviction); refusing silent baseline reset. Re-run with initialize_baseline=true after manual verification.');
    }
    Object.assign(state, { version:1, metadata:metadata(issue), comments:Object.fromEntries(comments.map(c=>[c.id,c.updated_at])) });
    save();
    return;
  }
  if (state.version !== 1) throw new Error('Unsupported cursor version');
  async function deliver(url, text, advance) {
    state.pending=url;
    // Persist pending marker BEFORE any network transmission so an interrupted run never double-sends or silently skips.
    save();
    await send(clean(text));
    advance();
    delete state.pending;
    save();
  }
  if (state.metadata !== metadata(issue)) {
    await deliver(issue.html_url, `Parameter Foundry 上游申请有更新\n${issue.title}\n状态：${issue.state}\n标签：${issue.labels.map(l=>l.name).join(', ')}\n${issue.html_url}`, ()=>{ state.metadata=metadata(issue); });
  }
  for (const c of comments) {
    if (state.comments[c.id] === c.updated_at) continue;
    await deliver(c.html_url, `Parameter Foundry 上游申请 · ${state.comments[c.id] ? '评论已编辑' : '新评论'}\n${c.user?.login || 'GitHub'}\n${String(c.body || '').slice(0,700)}\n${c.html_url}`, ()=>{state.comments[c.id]=c.updated_at;});
  }
}

async function run({github, context, core}) {
  const target={owner:'jenkins-infra',repo:'repository-permissions-updater',issue_number:5412};
  const issue=(await github.rest.issues.get(target)).data;
  const comments=await github.paginate(github.rest.issues.listComments,{...target,per_page:100});
  const file='.upstream-watch/state.json';
  const exists=fs.existsSync(file);
  const state=exists ? JSON.parse(fs.readFileSync(file,'utf8')) : {};
  const allowBaselineInit = context.payload.inputs?.initialize_baseline === 'true' || process.env.UPSTREAM_ALLOW_BASELINE_INIT === 'true';
  const save=()=>writeFileAtomic(file,JSON.stringify(state));
  const send=async text=>sendMessage(buildMessage('issue_comment',{
    repository:{full_name:'xykong/flux-markdown · Parameter Foundry upstream'},
    issue:{number:5412,title:issue.title}, action:'created',
    sender:{login:'upstream-watch'},comment:{body:text,html_url:text.split('\n').at(-1)}
  },process.env.FEISHU_MENTION_OPEN_ID),{url:process.env.FEISHU_WEBHOOK_URL,secret:process.env.FEISHU_WEBHOOK_SECRET});
  if (context.payload.inputs?.test_connection === 'true') {
    await send(`Parameter Foundry 上游通知连接测试：仅监控 #5412，新评论和状态变化将转发到本群。\n${issue.html_url}`);
  }
  const baseline=!state.version;
  await reconcile(state,issue,comments,send,save,{ allowBaselineInit });
  core.info(baseline ? 'Baseline saved; historical messages were not forwarded.' : 'Upstream cursor checked and saved.');
}
module.exports={reconcile,run,writeFileAtomic};
