#!/bin/bash
# Stock macOS only. No installation, registration repair, cache reset or upload.
set -u
umask 077
export LC_ALL=C
summarize() {
/usr/bin/osascript -l JavaScript - "$1" "$2" <<'JXA'
ObjC.import('Foundation');
function readLimited(path) {
    var f=$.NSFileHandle.fileHandleForReadingAtPath(path);
    if (!f || f.isNil()) return {text:'', state:'unavailable'};
    var data=f.readDataOfLength(4194305); f.closeFile;
    var n=Number(data.length);
    if(n>4194304)return {text:'',state:'size-limit'};
    var s=$.NSString.alloc.initWithDataEncoding(data,$.NSUTF8StringEncoding);
    if(!s || s.isNil())return {text:'',state:'invalid-encoding'};
    return {text:ObjC.unwrap(s),state:'read'};
}
function canonical(p){return typeof p==='string' && p.charAt(0)==='/' ? ObjC.unwrap($(p).stringByResolvingSymlinksInPath.stringByStandardizingPath) : '';}
function choice(x,values,fallback){return values.indexOf(x)>=0?x:fallback;}
function run(args){
    var configRead=readLimited(args[1]), cfg=JSON.parse(configRead.text);
    var input=readLimited(args[0]), records=[], invalid=0, ignoredHeaderLines=0;
    var trimmed=input.text.trim();
    if (trimmed.length>0) {
        try {
            var parsed=JSON.parse(trimmed);
            if (Array.isArray(parsed)) {
                parsed.forEach(function(item){
                    if (item && typeof item==='object' && !Array.isArray(item)) records.push(item);
                    else invalid++;
                });
            }
            else if (parsed && typeof parsed==='object') records=[parsed];
            else invalid++;
        }
        catch(e){
            var seenRecordOrInvalid=false;
            input.text.split('\n').forEach(function(line){
                var t=line.trim();
                if(!t)return;
                // macOS `log stream --style ndjson` prints a leading filter banner line before NDJSON events.
                if(!seenRecordOrInvalid && /^Filtering the log data using\b/.test(t)){
                    ignoredHeaderLines++;
                    return;
                }
                seenRecordOrInvalid=true;
                try{
                    var obj=JSON.parse(line);
                    if (obj && typeof obj==='object' && !Array.isArray(obj)) records.push(obj);
                    else invalid++;
                }catch(e){invalid++;}
            });
        }
    }
    var uuid=/^[A-F0-9]{8}-[A-F0-9]{4}-[A-F0-9]{4}-[A-F0-9]{4}-[A-F0-9]{12}$/;
    if(!uuid.test(cfg.selfToken)||!uuid.test(cfg.finderToken)||cfg.selfToken===cfg.finderToken||!canonical(cfg.expectedExecutable))throw Error('Invalid session identity');
    function empty(){return {status:'unconfirmed',lastStage:null,identityMismatches:0,actualHost:'not-verified',attempts:[],events:[]};}
    // B30-28: Strictly validate scalar types, allowed values, and cross-field agreement of
    // capture health fields so non-scalar replay inputs (e.g. `[0]`, `[]`) or contradictory
    // baseline fields (`baselineState="ok"` with `baselineExit="7"`) NEVER count as verified evidence!
    var observedVal=(typeof cfg.observed==='string')?choice(cfg.observed,['rendered','plain-text','blank','error','not-checked'],'not-reported'):'not-reported';
    var streamVal=(typeof cfg.stream==='string')?choice(cfg.stream,['completed','stopped','unavailable','exited-early','output-limit'],'unknown'):'unknown';
    var selfTestVal=(typeof cfg.selfTest==='string')?choice(cfg.selfTest,['rendered','unconfirmed','failed','timed-out','forced-cleanup','unresolved','skipped'],'unknown'):'unknown';
    var out={schema:1,selfTest:empty(),finder:empty(),observed:observedVal,capture:{stream:streamVal,logRead:input.state,invalidRecords:invalid,ignoredHeaderLines:ignoredHeaderLines,eventLimitReached:records.length>1000,selfTestCommand:selfTestVal},visibleOutcomeMismatch:false,visibleOutcomeCorrelation:'uncorrelated-no-rendered-full-attempt',absenceIsNotProof:true,systemCandidateRecords:0};
    var streamExitOk=true;
    if(cfg.streamExit!==undefined&&cfg.streamExit!==null&&cfg.streamExit!==''){
        if(typeof cfg.streamExit==='number'&&Number.isInteger(cfg.streamExit)&&cfg.streamExit>=0&&cfg.streamExit<=99999){
            out.capture.streamExit=cfg.streamExit;
            streamExitOk=(cfg.streamExit===0);
        }else if(typeof cfg.streamExit==='string'&&/^\d{1,5}$/.test(cfg.streamExit)){
            out.capture.streamExit=Number(cfg.streamExit);
            streamExitOk=(out.capture.streamExit===0);
        }else{
            // B29-18 & B30-28: Reject non-scalar (e.g. `[0]`) or malformed values without echoing raw text!
            out.capture.streamExit='invalid';
            streamExitOk=false;
        }
    }
    var streamQuiescedOk=true;
    if(cfg.streamQuiesced!==undefined&&cfg.streamQuiesced!==null&&cfg.streamQuiesced!==''){
        if(typeof cfg.streamQuiesced==='boolean'){
            streamQuiescedOk=cfg.streamQuiesced;
            out.capture.streamQuiesced=streamQuiescedOk;
        }else if(typeof cfg.streamQuiesced==='string'&&(cfg.streamQuiesced==='true'||cfg.streamQuiesced==='yes'||cfg.streamQuiesced==='false'||cfg.streamQuiesced==='no')){
            streamQuiescedOk=(cfg.streamQuiesced==='true'||cfg.streamQuiesced==='yes');
            out.capture.streamQuiesced=streamQuiescedOk;
        }else{
            // B30-28: Reject arrays (`[]`), objects, numbers, or arbitrary strings as invalid!
            out.capture.streamQuiesced='invalid';
            streamQuiescedOk=false;
        }
    }
    var stages=['prepared','fileRead','fileReadFailed','handshake','handshakeTimeout','renderStarted','rendered','rendererFailed','renderUnverified','sourceMode'];
    var re=/^FluxQuickLookStage schema=2 token=([A-F0-9-]{36}) version=([A-Za-z0-9._-]{1,64}) build=([A-Za-z0-9._-]{1,32}) attempt=([A-F0-9-]{36}) context=(compact|quicklook|unknown) stage=([A-Za-z]+) error=(none|NSCocoaErrorDomain|NSPOSIXErrorDomain|NSURLErrorDomain|WKErrorDomain|other) code=(-?\d{1,10})$/;
    records.slice(0,1000).forEach(function(e){
        if(!e||typeof e!=='object'){
            out.capture.invalidRecords++;
            return;
        }
        // B31-37: Count missing or non-string eventMessage records from the filtered application
        // subsystem (or expected executable) as invalid BEFORE prefix checks so a corrupted
        // conflicting terminal event never yields positive correlated-mismatch!
        if(typeof e.eventMessage!=='string'){
            if(e.subsystem==='com.markdownquicklook.app'||(typeof e.processImagePath==='string'&&canonical(e.processImagePath)===canonical(cfg.expectedExecutable))){
                out.capture.invalidRecords++;
            }
            return;
        }
        var msg=e.eventMessage;
        var m=msg?msg.match(re):null;
        if(!m){
            // Any truncated/malformed FluxQuickLookStage record belonging to this session must
            // increment invalidRecords so incomplete evidence never produces correlated-mismatch (P3-03).
            if(msg.indexOf('FluxQuickLookStage')>=0 && (e.subsystem==='com.markdownquicklook.app' || msg.indexOf(cfg.selfToken)>=0 || msg.indexOf(cfg.finderToken)>=0)){
                out.capture.invalidRecords++;
                return;
            }
            if(msg.indexOf('com.xykong.Markdown')>=0 && /\/(pkd|sandboxd|amfid|syspolicyd)$/.test(e.processImagePath||''))out.systemCandidateRecords++;
            return;
        }
        var belongsToSession=(m[1]===cfg.selfToken||m[1]===cfg.finderToken);
        if(e.subsystem!=='com.markdownquicklook.app'){
            if(belongsToSession)out.capture.invalidRecords++;
            return;
        }
        // B32-20: Validate strict UUID shape of token m[1] BEFORE session filtering so a malformed
        // 36-char token from our subsystem is always counted in invalidRecords while well-formed
        // UUIDs from unrelated sessions continue to be ignored cleanly!
        if(!uuid.test(m[1])){
            out.capture.invalidRecords++;
            return;
        }
        if(stages.indexOf(m[6])<0||!uuid.test(m[4])){
            if(belongsToSession)out.capture.invalidRecords++;
            return;
        }
        var target=m[1]===cfg.selfToken?out.selfTest:m[1]===cfg.finderToken?out.finder:null;
        if(!target)return;
        if(canonical(e.processImagePath)!==canonical(cfg.expectedExecutable)||m[2]!==cfg.version||m[3]!==cfg.build){target.identityMismatches++;return;}
        var verifiedStatus=m[6]==='rendered'?'rendered':m[6]==='renderUnverified'?'render-unverified':m[6]==='sourceMode'?'source-mode':/Failed$|Timeout$/.test(m[6])?'explicit-failure':'unconfirmed';
        target.lastStage=m[6];target.status=verifiedStatus;
        var attempt=target.attempts.filter(function(a){return a.id===m[4];})[0];
        if(!attempt && target.attempts.length<20){attempt={id:m[4],contexts:[],terminalOutcomes:[],outOfOrder:false};target.attempts.push(attempt);}
        if(attempt){
            if(attempt.contexts.indexOf(m[5])<0)attempt.contexts.push(m[5]);
            attempt.context=attempt.contexts.length===1?attempt.contexts[0]:'mixed';
            attempt.lastStage=m[6];
            if(verifiedStatus!=='unconfirmed'){
                if(attempt.terminalOutcomes.indexOf(verifiedStatus)<0){
                    attempt.terminalOutcomes.push(verifiedStatus);
                }
            }else if(attempt.terminalOutcomes.length>0){
                // A non-terminal lifecycle stage arriving after a terminal stage on the same attempt
                // indicates out-of-order delivery or restarted attempt; never claim rendered (B22-43).
                attempt.outOfOrder=true;
            }
            attempt.status=attempt.terminalOutcomes.length>1?'conflicting-terminal-events':(attempt.outOfOrder?'unresolved-order':(attempt.terminalOutcomes.length===1?attempt.terminalOutcomes[0]:'unconfirmed'));
        }
        else out.capture.eventLimitReached=true;
        if(target.events.length<80)target.events.push({attempt:m[4],context:m[5],stage:m[6],errorDomain:m[7],errorCode:Number(m[8]),pid:Number.isInteger(e.processID)&&e.processID>0?e.processID:null});
        else out.capture.eventLimitReached=true;
    });
    // B18-24 & B22-43: Derive aggregate identity & terminal-outcome verdicts deterministically AFTER
    // all events so arrival order never flips `status` or hides conflicting terminal stages!
    [out.selfTest,out.finder].forEach(function(t){
        t.attempts.forEach(function(a){
            if(a.terminalOutcomes&&a.terminalOutcomes.length>1){
                a.terminalOutcomes.sort();
                a.status='conflicting-terminal-events';
            }else if(a.outOfOrder){
                a.status='unresolved-order';
            }else if(a.terminalOutcomes&&a.terminalOutcomes.length===1){
                a.status=a.terminalOutcomes[0];
            }else{
                a.status='unconfirmed';
            }
        });
        if(t.identityMismatches>0){
            t.identityStatus=t.attempts.length>0?'mixed-identity':'identity-mismatch';
            t.status=t.identityStatus;
        }else{
            t.identityStatus=t.attempts.length>0?'verified':'none';
            if(t.attempts.length>1)t.status='multiple-attempts';
            else if(t.attempts.length===1)t.status=t.attempts[0].status;
            else t.status='unconfirmed';
        }
    });
    var streamComplete=!out.capture.eventLimitReached&&input.state==='read'&&(out.capture.stream==='completed'||out.capture.stream==='stopped')&&streamExitOk&&streamQuiescedOk;
    if(!streamComplete){
        [out.selfTest,out.finder].forEach(function(t){if(t.status==='rendered')t.status='unconfirmed-incomplete-capture';});
    }
    // Preserve parsed DOM stages above, while separately requiring zero corrupt/truncated records and
    // an actual visual observation (rendered/plain-text/blank/error) before correlating outcome (P2-14).
    var correlationCaptureComplete=streamComplete && out.capture.invalidRecords===0;
    var visualObservationPresent=['rendered','plain-text','blank','error'].indexOf(out.observed)>=0;
    var negativeObserved=['plain-text','blank','error'].indexOf(out.observed)>=0;
    var fullAttempts=out.finder.attempts.filter(function(a){return a.contexts&&a.contexts.length===1&&a.contexts[0]==='quicklook';});
    var compactAttempts=out.finder.attempts.filter(function(a){return a.contexts&&a.contexts.length===1&&a.contexts[0]==='compact';});
    var mixedContextAttempts=out.finder.attempts.filter(function(a){return a.contexts&&a.contexts.length>1;});
    var conflictingAttempts=out.finder.attempts.filter(function(a){return a.status==='conflicting-terminal-events';});
    var outOfOrderAttempts=out.finder.attempts.filter(function(a){return a.status==='unresolved-order';});
    if(!correlationCaptureComplete){
        out.visibleOutcomeCorrelation='uncorrelated-incomplete-capture';
        out.visibleOutcomeMismatch=false;
    }else if(!visualObservationPresent){
        out.visibleOutcomeCorrelation='uncorrelated-unobserved';
        out.visibleOutcomeMismatch=false;
    }else if(out.finder.identityMismatches>0){
        out.visibleOutcomeCorrelation='uncorrelated-identity-mismatch';
        out.visibleOutcomeMismatch=false;
    }else if(conflictingAttempts.length>0){
        out.visibleOutcomeCorrelation='uncorrelated-conflicting-terminal-events';
        out.visibleOutcomeMismatch=false;
    }else if(outOfOrderAttempts.length>0){
        out.visibleOutcomeCorrelation='uncorrelated-unresolved-order';
        out.visibleOutcomeMismatch=false;
    }else if(out.finder.attempts.length===1 && fullAttempts.length===1 && fullAttempts[0].status==='rendered'){
        out.visibleOutcomeCorrelation=negativeObserved?'correlated-mismatch':'correlated';
        out.visibleOutcomeMismatch=negativeObserved;
    }else if(mixedContextAttempts.length>0){
        out.visibleOutcomeCorrelation='uncorrelated-mixed-context';
        out.visibleOutcomeMismatch=false;
    }else if(out.finder.attempts.length>1){
        out.visibleOutcomeCorrelation='uncorrelated-mixed-attempts';
        out.visibleOutcomeMismatch=false;
    }else if(compactAttempts.length>0 && fullAttempts.length===0){
        out.visibleOutcomeCorrelation='uncorrelated-compact-only';
        out.visibleOutcomeMismatch=false;
    }else{
        out.visibleOutcomeCorrelation='uncorrelated-no-rendered-full-attempt';
        out.visibleOutcomeMismatch=false;
    }
    out.baseline={};
    // B29-18 & B30-28: Validate baselineState scalar type + allowlist, baselineExit scalar type,
    // and cross-field agreement (`baselineState === 'ok'` requires omitted or 0 exitCode; failure
    // states cannot pair with exitCode 0) before extracting any baseline facts!
    var hasBaselineState=(cfg.baselineState!==undefined&&cfg.baselineState!==null&&cfg.baselineState!=='');
    var baselineState;
    if(!hasBaselineState){
        baselineState='ok';
    }else if(typeof cfg.baselineState==='string'){
        baselineState=choice(cfg.baselineState,['ok','failed','timed-out','forced-cleanup','unresolved','skipped'],'unknown');
    }else{
        baselineState='unknown';
    }
    var hasBaselineExit=(cfg.baselineExit!==undefined&&cfg.baselineExit!==null&&cfg.baselineExit!=='');
    var baselineExitValid=true;
    var baselineExitNum=null;
    if(hasBaselineExit){
        if(typeof cfg.baselineExit==='number'&&Number.isInteger(cfg.baselineExit)&&cfg.baselineExit>=0&&cfg.baselineExit<=99999){
            baselineExitNum=cfg.baselineExit;
            out.baseline.exitCode=baselineExitNum;
        }else if(typeof cfg.baselineExit==='string'&&/^\d{1,5}$/.test(cfg.baselineExit)){
            baselineExitNum=Number(cfg.baselineExit);
            out.baseline.exitCode=baselineExitNum;
        }else{
            baselineExitValid=false;
            out.baseline.exitCode='invalid';
        }
    }
    var baselineContradictory=!baselineExitValid
        || (baselineState==='ok'&&baselineExitNum!==null&&baselineExitNum!==0)
        || ((baselineState==='failed'||baselineState==='timed-out'||baselineState==='forced-cleanup'||baselineState==='unresolved')&&baselineExitNum===0);
    if(baselineContradictory&&baselineState!=='unknown'){
        baselineState='inconsistent';
    }
    out.baseline.status=baselineState;
    // B21-22, B30-28, B13 & B14: Only extract baseline facts from a verified, consistent, successful capture,
    // keeping capture success separate from `registrationQuery` and aligning the finite allowlists
    // for `installedCopyElection` and `pendingRepairLedger` with the native producer (`QuickLookRegistration.swift`).
    if(baselineState==='ok'&&cfg.baselinePath){var b=readLimited(cfg.baselinePath);out.capture.baselineRead=b.state;b.text.split('\n').forEach(function(line){var m=line.match(/^- (installedCopyEnabled|installedCopyRegistered|installedCopyElection|registeredCopies|otherRegisteredCopies|signature|diagnosticSessionSchema|registrationQuery|pendingRepairLedger): ([^\s]+)$/);if(!m)return;var k=m[1],v=m[2],ok=false;if(k==='installedCopyEnabled'||k==='installedCopyRegistered')ok=/^(true|false|unknown)$/.test(v);else if(k==='installedCopyElection')ok=/^(enabled|disabled|default|absent|unmatched|ambiguous|unknown)$/.test(v);else if(k==='registeredCopies'||k==='otherRegisteredCopies')ok=/^(\d{1,5}|unknown)$/.test(v);else if(k==='diagnosticSessionSchema')ok=/^\d{1,5}$/.test(v);else if(k==='signature')ok=/^(valid|invalid|timeout|launch-failed|failed|unknown)$/.test(v);else if(k==='registrationQuery')ok=/^(true|false|ok|incomplete|valid|invalid|failed|timeout|unavailable|unknown|\d{1,5})$/.test(v);else if(k==='pendingRepairLedger')ok=/^(none|active|committed|unreadable|unsupported|unknown)$/.test(v);if(ok)out.baseline[k]=v;});}
    else if(baselineState!=='ok'){out.capture.baselineRead='skipped-'+baselineState;}
    out.processEvidence={expectedExtensionObserved:false,otherExtensionObserved:false,finderObserved:false,quickLookHostObserved:false,samples:0};
    if(cfg.samplesPath){var p=readLimited(cfg.samplesPath);out.capture.samplesRead=p.state;p.text.split('\n').forEach(function(line){if(/^sample=\d+$/.test(line)){out.processEvidence.samples++;return;}var m=line.match(/^\s*(\d+)\s+(\/.*)$/);if(!m)return;var path=canonical(m[2]);if(path===canonical(cfg.expectedExecutable))out.processEvidence.expectedExtensionObserved=true;else if(/\/MarkdownPreview.appex\/Contents\/MacOS\/MarkdownPreview$/.test(path))out.processEvidence.otherExtensionObserved=true;if(path==='/System/Library/CoreServices/Finder.app/Contents/MacOS/Finder')out.processEvidence.finderObserved=true;if(/\/QuickLookUIService.xpc\/Contents\/MacOS\/QuickLookUIService$/.test(path))out.processEvidence.quickLookHostObserved=true;});}
    out.environment={};
    ['version','build','macOS','architecture'].forEach(function(k){var v=cfg[k];if(typeof v==='string'&&/^(\d+(\.\d+){0,3}|arm64|x86_64)$/.test(v))out.environment[k]=v;});
    return JSON.stringify(out,null,2);
}
JXA
}
if [ "${1:-}" = --summarize ]; then [ "$#" = 3 ] || exit 2; summarize "$2" "$3"; exit; fi
if [ "${1:-}" = --help ]; then
cat <<'HELP'
Usage: bash diagnose-quicklook-session.sh [--duration 90] [--app /Applications/FluxMarkdown.app] [--output DIR]
Capture starts before one self-test and one Finder preview. Return to this Terminal
and choose 1 rendered / 2 plain text / 3 blank / 4 error / 5 not checked.
Ctrl+C or the time limit preserves partial results. Share only shareable.zip after
inspection. Raw logs stay private locally; never upload the entire session folder.
No sudo, Python, Node, repair, installation, editor changes or automatic upload.
Advanced: --no-ui skips self-test and Finder reveal; --observed VALUE records an
explicit supplied outcome. --duration is 1–300 seconds of Finder observation;
setup/self-test/packaging are separately bounded. Output directory must exist.
HELP
exit
fi
app=/Applications/FluxMarkdown.app
parent=.
duration=90
observed=not-reported
no_ui=false
while [ "$#" -gt 0 ]; do
 case "$1" in
 --app|--output|--duration|--observed)
  [ "$#" -ge 2 ] || { echo 'Missing option value; use --help.' >&2; exit 2; }
  case "$1" in --app) app=$2;; --output) parent=$2;; --duration) duration=$2;; --observed) observed=$2;; esac
  shift 2;;
 --no-ui) no_ui=true;shift;;
 *) echo 'Unknown option; use --help.' >&2;exit 2;;
 esac
done
case "$duration" in ''|*[!0-9]*) echo 'Duration must be 1–300 seconds.' >&2;exit 2;; esac
[ "${#duration}" -le 3 ] || { echo 'Duration must be 1–300 seconds.' >&2;exit 2; }
# B17-20: Normalize leading zeros in base 10 so 08/09 do not trigger octal syntax errors and 010 is 10s!
duration=$((10#$duration))
[ "$duration" -ge 1 ] && [ "$duration" -le 300 ] || { echo 'Duration must be 1–300 seconds.' >&2;exit 2; }
case "$observed" in not-reported|rendered|plain-text|blank|error|not-checked) :;; *) echo 'Invalid observed outcome; use --help.' >&2;exit 2;; esac
[ -d "$app" ] && [ -d "$parent" ] || { echo 'Choose an existing app and output folder with --app / --output.' >&2;exit 2; }
# B34-09, B34-25 & B35-22: Physically resolve BOTH --app and --output preserving any trailing
# line feeds via a sentinel, verify BOTH requested-to-resolved identities match, and refuse
# writing diagnostic sessions inside the inspected app bundle!
app_orig="$app"
parent_orig="$parent"
app_sent=$(cd -P -- "$app" && pwd -P && printf 'x') || { echo 'Cannot physically resolve application directory.' >&2; exit 2; }
app="${app_sent%$'\nx'}"
parent_sent=$(cd -P -- "$parent" && pwd -P && printf 'x') || { echo 'Cannot physically resolve output directory.' >&2; exit 2; }
parent="${parent_sent%$'\nx'}"
/usr/bin/perl -MFile::Basename=dirname -e '
  my ($app_orig, $app_real, $out_orig, $out_real) = @ARGV;
  my @orig_st = stat($app_orig) or die "Cannot stat requested application: $app_orig\n";
  my @app_st = stat($app_real) or die "Cannot stat resolved application: $app_real\n";
  if ("$orig_st[0]:$orig_st[1]" ne "$app_st[0]:$app_st[1]") {
    die "Resolved application ($app_real) does not match requested path ($app_orig).\n";
  }
  my @out_orig_st = stat($out_orig) or die "Cannot stat requested output directory: $out_orig\n";
  my @out_real_st = stat($out_real) or die "Cannot stat resolved output directory: $out_real\n";
  if ("$out_orig_st[0]:$out_orig_st[1]" ne "$out_real_st[0]:$out_real_st[1]") {
    die "Resolved output directory ($out_real) does not match requested path ($out_orig).\n";
  }
  my $app_id = "$app_st[0]:$app_st[1]";
  my $probe = $out_real;
  while (1) {
    if (my @pst = stat($probe)) {
      if ("$pst[0]:$pst[1]" eq $app_id) {
        die "Refusing --output directory inside the inspected application bundle ($out_real). Choose a separate writable folder.\n";
      }
    }
    my ($al, $pl) = (lc($app_real), lc($probe));
    if ($pl eq $al || index($pl, "$al/") == 0) {
      die "Refusing --output directory inside the inspected application bundle ($out_real). Choose a separate writable folder.\n";
    }
    my $par = dirname($probe);
    last if $par eq $probe;
    $probe = $par;
  }
' -- "$app_orig" "$app" "$parent_orig" "$parent" || exit 2
bundle=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Contents/Info.plist" 2>/dev/null)
[ "$bundle" = com.xykong.Markdown ] || { echo 'Choose the FluxMarkdown application with --app.' >&2;exit 2; }
exe="$app/Contents/MacOS/FluxMarkdown"
ext="$app/Contents/PlugIns/MarkdownPreview.appex/Contents/MacOS/MarkdownPreview"
[ -x "$exe" ] && [ -x "$ext" ] || { echo 'Application is incomplete; install the current DMG before this diagnostic.' >&2;exit 2; }
output=$(/usr/bin/mktemp -d "$parent/flux-quicklook-session.XXXXXX") || { echo 'Cannot create session folder; choose another --output directory.' >&2;exit 1; }
output_sent=$(cd -P -- "$output" && pwd -P && printf 'x') || { echo 'Cannot physically resolve created session folder.' >&2; exit 1; }
output="${output_sent%$'\nx'}"
raw="$output/raw";safe="$output/shareable"
mkdir "$raw" "$safe" || exit 1
uuidgen_bin="${FLUX_UUIDGEN_BIN:-/usr/bin/uuidgen}"
generate_valid_uuid() {
 local val=""
 val=$("$uuidgen_bin" 2>/dev/null || true)
 [[ "$val" =~ ^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$ ]] || return 1
 # R62 B-F24: Canonicalize generated UUIDs to uppercase once so shell and JXA summarizer agree.
 printf '%s' "$val" | /usr/bin/tr 'a-f' 'A-F'
}
self_token=$(generate_valid_uuid) || { echo 'Cannot generate diagnostic self-test token; verify /usr/bin/uuidgen or retry.' >&2; exit 1; }
finder_token=$(generate_valid_uuid) || { echo 'Cannot generate diagnostic Finder token; verify /usr/bin/uuidgen or retry.' >&2; exit 1; }
if [ "$self_token" = "$finder_token" ]; then
 echo 'Diagnostic UUID generator returned identical self and Finder tokens; verify /usr/bin/uuidgen or retry.' >&2
 exit 1
fi
finder_nonce=$(generate_valid_uuid) || { echo 'Cannot generate diagnostic nonce; verify /usr/bin/uuidgen or retry.' >&2; exit 1; }
# Use the same nonce-bearing filename and comment convention as QuickLookSelfTest so
# PreviewViewController actually verifies the rendered fixture DOM before logging `rendered` (B11-25).
fixture="$output/flux-quicklook-probe-$finder_token--$finder_nonce.md"
fixture_body=$(printf '# FluxMarkdown Quick Look Test\n\n**Rendered Markdown** is an observation only (another provider can render the same heading and bold text); matching stage and nonce log evidence is required to confirm which provider rendered it.\n\nThis temporary document contains no personal data.\n\n<!-- flux-probe-nonce:%s -->\n' "$finder_nonce")
if ! printf '%s\n' "$fixture_body" > "$fixture" 2>/dev/null \
 || [ ! -s "$fixture" ] \
 || ! /usr/bin/grep -Fq "<!-- flux-probe-nonce:$finder_nonce -->" "$fixture" 2>/dev/null; then
 /bin/rm -f "$fixture" 2>/dev/null || true
 echo 'Cannot create diagnostic test document; free disk space or supply a writable --output directory.' >&2
 exit 1
fi
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/PlugIns/MarkdownPreview.appex/Contents/Info.plist" 2>/dev/null || echo unknown)
build=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$app/Contents/PlugIns/MarkdownPreview.appex/Contents/Info.plist" 2>/dev/null || echo unknown)
stream_state=unavailable;self_state=skipped;baseline_state=not-run;baseline_exit=""
stream_pid=;stream_lstart=
samples_pid=;samples_lstart=
capture_pid=;capture_lstart=
watchdog_pid=;watchdog_lstart=
declare -a unresolved_captures=()
finished=0;stop_reason=duration;archive_failed=0
in_prompt_read=0;interrupted_rc=0

PS_BIN="${FLUX_PS_BIN:-/bin/ps}"
PGREP_BIN="${FLUX_PGREP_BIN:-/usr/bin/pgrep}"
mono_now_ms(){
 if [ -n "${FLUX_DIAG_MONO_NOW_CMD:-}" ]; then
  "$FLUX_DIAG_MONO_NOW_CMD"
  return
 fi
 /usr/bin/perl -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC -e 'print int(clock_gettime(CLOCK_MONOTONIC) * 1000)'
}
# B14-15 & B15-25: Bound EVERY ps/pgrep query with ONE CLOCK_MONOTONIC deadline, own process group
# (setpgid), non-blocking pipe drain (select + sysread) with 64 KiB cap, and immediate SIGINT/SIGTERM!
PID_LSTART=""
PID_PPID=""
_BOUNDED_OUT=""
_run_bounded_inspect(){
 local budget_ms=$1; shift
 _BOUNDED_OUT=""
 local rc=0
 _BOUNDED_OUT=$(/usr/bin/perl -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC,sleep -MPOSIX=:sys_wait_h,:errno_h -MFcntl=F_GETFL,F_SETFL,O_NONBLOCK -e '
  my ($budget_ms, $bin, @args) = @ARGV;
  $budget_ms = 400 unless defined $budget_ms && $budget_ms =~ /^\d+$/ && $budget_ms > 0;
  my $int_hit = 0;
  my $cpid;
  my $kill_grp = sub {
   return unless defined $cpid;
   kill("KILL", -$cpid);
   kill("KILL", $cpid);
  };
  $SIG{INT}  = sub { $int_hit = 130; $kill_grp->(); };
  $SIG{TERM} = sub { $int_hit = 143; $kill_grp->(); };
  pipe(my $r, my $w) or exit 1;
  $cpid = fork();
  if (!defined $cpid) { close($r); close($w); exit 1; }
  if ($cpid == 0) {
   close($r);
   POSIX::setpgid(0, 0);
   open(STDOUT, ">&", $w) or exit 127;
   open(STDERR, ">", "/dev/null");
   exec { $bin } ($bin, @args);
   exit 127;
  }
  close($w);
  POSIX::setpgid($cpid, $cpid);
  my $fl = fcntl($r, F_GETFL, 0);
  fcntl($r, F_SETFL, $fl | O_NONBLOCK) if defined $fl;
  my $dl = clock_gettime(CLOCK_MONOTONIC) + ($budget_ms / 1000.0);
  my ($reaped, $eof, $status, $out, $max_bytes) = (0, 0, 0, "", 65536);
  while (!$reaped || !$eof) {
   last if $int_hit;
   my $rem = $dl - clock_gettime(CLOCK_MONOTONIC);
   last if $rem <= 0;
   if (!$eof) {
    my $rin = "";
    vec($rin, fileno($r), 1) = 1;
    my $sl = $rem < 0.02 ? $rem : 0.02;
    if (select($rin, undef, undef, $sl) > 0) {
     my $buf = "";
     my $n = sysread($r, $buf, 4096);
     if (!defined $n) { if ($! != EAGAIN && $! != EINTR) { $eof = 1; } }
     elsif ($n == 0) { $eof = 1; }
     else {
      my $room = $max_bytes - length($out);
      $out .= substr($buf, 0, $room) if $room > 0;
      last if length($out) >= $max_bytes;
     }
    }
   } else {
    my $sl = $rem < 0.01 ? $rem : 0.01;
    sleep($sl) if $sl > 0;
   }
   if (!$reaped) {
    my $wp = waitpid($cpid, WNOHANG);
    if ($wp == $cpid) { $status = $?; $reaped = 1; }
    elsif ($wp < 0) { $status = 1 << 8; $reaped = 1; }
   }
  }
  my $group_alive = sub {
   my ($pg) = @_;
   $! = 0;
   return kill(0, -$pg) > 0 || $! == POSIX::EPERM;
  };
  if (!$reaped || !$eof || $int_hit || $group_alive->($cpid)) {
   $kill_grp->();
   close($r);
   my $kd = clock_gettime(CLOCK_MONOTONIC) + 0.25;
   while ((!$reaped || $group_alive->($cpid)) && clock_gettime(CLOCK_MONOTONIC) < $kd) {
    if (!$reaped) {
     my $wp = waitpid($cpid, WNOHANG);
     if ($wp == $cpid || $wp < 0) { $reaped = 1; }
    }
    last if $reaped && !$group_alive->($cpid);
    sleep 0.01;
   }
   exit($int_hit) if $int_hit;
   exit 125 if !$reaped || $group_alive->($cpid);
   exit 124 if !$eof;
   exit 1 if $status != 0;
   print $out;
   exit 0;
  }
  close($r);
  exit 1 if $status != 0;
  print $out;
  exit 0;
 ' -- "$budget_ms" "$@" 2>/dev/null) || rc=$?
 if [ "$rc" -eq 130 ] && [ "$finished" = 0 ]; then stop_reason=interrupted; finish; exit 130; fi
 return "$rc"
}
read_pid_lstart(){
 local pid=$1 budget_ms=${2:-400}
 PID_LSTART=""
 _run_bounded_inspect "$budget_ms" "${PS_BIN:-/bin/ps}" -p "$pid" -o lstart= || return 0
 set -f
 # shellcheck disable=SC2086
 set -- $_BOUNDED_OUT
 set +f
 PID_LSTART="$*"
}
read_pid_lstart_retry(){
 local pid=$1 total_budget_ms=${2:-600} i=0 now_ms rem_ms call_ms dl_ms
 PID_LSTART=""
 [ "$total_budget_ms" -gt 0 ] 2>/dev/null || return 0
 dl_ms=$(( $(mono_now_ms) + total_budget_ms ))
 while [ "$i" -lt 4 ]; do
  now_ms=$(mono_now_ms)
  rem_ms=$(( dl_ms - now_ms ))
  [ "$rem_ms" -gt 0 ] || break
  call_ms=$(( rem_ms < 250 ? rem_ms : 250 ))
  read_pid_lstart "$pid" "$call_ms"
  [ -n "$PID_LSTART" ] && return 0
  kill -0 "$pid" 2>/dev/null || return 0
  now_ms=$(mono_now_ms)
  rem_ms=$(( dl_ms - now_ms ))
  [ "$rem_ms" -gt 50 ] || break
  sleep 0.05
  i=$((i+1))
 done
}
read_pid_ppid(){
 local pid=$1 budget_ms=${2:-400}
 PID_PPID=""
 _run_bounded_inspect "$budget_ms" "${PS_BIN:-/bin/ps}" -p "$pid" -o ppid= || return 0
 PID_PPID="${_BOUNDED_OUT//[[:space:]]/}"
}
pid_lstart(){ read_pid_lstart "$1" "${2:-400}"; printf '%s' "$PID_LSTART"; }
WAIT_TIMED_OUT=0
WAIT_EXIT_CODE=0
active_wait_pid=
# B13-32 & B14-15: Absolute CLOCK_MONOTONIC deadline bounding BOTH ps queries AND sleeps by remaining budget,
# while preserving immediate SIGINT (130) and SIGTERM (143) responsiveness.
wait_bounded_ms(){
 local pid=$1 budget_ms=$2
 WAIT_TIMED_OUT=0
 WAIT_EXIT_CODE=0
 [ -n "$pid" ] || return 0
 if ! [[ "$budget_ms" =~ ^[0-9]+$ ]] || [ "$budget_ms" -le 0 ]; then
  if kill -0 "$pid" 2>/dev/null; then
   WAIT_TIMED_OUT=1
   WAIT_EXIT_CODE=124
   return 124
  fi
  local fast_rc=0
  wait "$pid" 2>/dev/null || fast_rc=$?
  if [ "$fast_rc" -eq 130 ] && [ "$finished" = 0 ]; then stop_reason=interrupted; finish; exit 130; fi
  WAIT_EXIT_CODE=$fast_rc
  return 0
 fi
 local poll_rc=0
 /usr/bin/perl -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC,sleep -MPOSIX=:sys_wait_h,:errno_h -MFcntl=F_GETFL,F_SETFL,O_NONBLOCK -e '
  my ($pid, $budget_ms, $ps_bin) = @ARGV;
  my $int_hit = 0;
  my $ps_pid;
  my $kill_ps = sub {
   return unless defined $ps_pid;
   kill("KILL", -$ps_pid);
   kill("KILL", $ps_pid);
  };
  $SIG{INT}  = sub { $int_hit = 130; $kill_ps->(); };
  $SIG{TERM} = sub { $int_hit = 143; $kill_ps->(); };
  my $deadline = clock_gettime(CLOCK_MONOTONIC) + ($budget_ms / 1000.0);
  while (kill(0, $pid)) {
   exit $int_hit if $int_hit;
   my $rem = $deadline - clock_gettime(CLOCK_MONOTONIC);
   exit 124 if $rem <= 0;
   my $ps_budget = $rem < 0.4 ? $rem : 0.4;
   my $stat = "";
   if (pipe(my $r, my $w)) {
    $ps_pid = fork();
    if (defined $ps_pid && $ps_pid == 0) {
     close($r);
     POSIX::setpgid(0, 0);
     open(STDOUT, ">&", $w) or exit 127;
     open(STDERR, ">", "/dev/null");
     exec { $ps_bin } ($ps_bin, "-p", $pid, "-o", "stat=");
     exit 127;
    }
    close($w);
    if (defined $ps_pid) {
     POSIX::setpgid($ps_pid, $ps_pid);
     my $fl = fcntl($r, F_GETFL, 0);
     fcntl($r, F_SETFL, $fl | O_NONBLOCK) if defined $fl;
     my $ps_dl = clock_gettime(CLOCK_MONOTONIC) + $ps_budget;
     my ($reaped, $eof, $out, $ps_status, $truncated) = (0, 0, "", 1 << 8, 0);
     my $group_alive = sub {
      my ($pg) = @_;
      $! = 0;
      return kill(0, -$pg) > 0 || $! == POSIX::EPERM;
     };
     while (!$reaped || !$eof) {
      last if $int_hit;
      my $ps_rem = $ps_dl - clock_gettime(CLOCK_MONOTONIC);
      last if $ps_rem <= 0;
      if (!$eof) {
       my $rin = "";
       vec($rin, fileno($r), 1) = 1;
       my $sl = $ps_rem < 0.02 ? $ps_rem : 0.02;
       if (select($rin, undef, undef, $sl) > 0) {
        my $buf = "";
        my $n = sysread($r, $buf, 1024);
        if (!defined $n) { if ($! != EAGAIN && $! != EINTR) { $eof = 1; } }
        elsif ($n == 0) { $eof = 1; }
        else {
         if (length($out) + length($buf) > 256) {
          $truncated = 1;
          my $room = 256 - length($out);
          $out .= substr($buf, 0, $room) if $room > 0;
         } else {
          $out .= $buf;
         }
        }
       }
      } else {
       sleep($ps_rem < 0.01 ? $ps_rem : 0.01);
      }
      if (!$reaped) {
       my $wp = waitpid($ps_pid, WNOHANG);
       if ($wp == $ps_pid) { $ps_status = $?; $reaped = 1; }
       elsif ($wp < 0) { $ps_status = 1 << 8; $reaped = 1; }
      }
     }
     my $ps_group_unresolved = 0;
     if (!$reaped || !$eof || $int_hit || $group_alive->($ps_pid)) {
      $kill_grp->();
      my $kd = clock_gettime(CLOCK_MONOTONIC) + 0.25;
      while ((!$reaped || $group_alive->($ps_pid)) && clock_gettime(CLOCK_MONOTONIC) < $kd) {
       if (!$reaped) {
        my $wp = waitpid($ps_pid, WNOHANG);
        if ($wp == $ps_pid || $wp < 0) { $reaped = 1; }
       }
       last if $reaped && !$group_alive->($ps_pid);
       sleep 0.01;
      }
      $ps_group_unresolved = 1 if !$reaped || $group_alive->($ps_pid);
     }
     if ($ps_group_unresolved && !$int_hit) {
      $ps_pid = undef;
      close($r);
      exit 125;
     }
     if ($reaped && $eof && !$int_hit && $ps_status == 0 && !$truncated) {
      # B22-41 & B28-29: Accept zombie state ONLY from one complete, untruncated ps status row
      # matching exact macOS BSD stat flags (rejecting multi-line rows like `Z\nS` and words like `Zombie`).
      $stat = $1 if $out =~ /\A[ \t]*(Z[+<NLWsEXAV>]{0,12})[ \t]*\r?\n?\z/;
     }
    }
    $ps_pid = undef;
    close($r);
   }
   exit $int_hit if $int_hit;
   exit 0 if length($stat);
   $rem = $deadline - clock_gettime(CLOCK_MONOTONIC);
   exit 124 if $rem <= 0;
   my $sl = $rem < 0.2 ? $rem : 0.2;
   sleep($sl) if $sl > 0;
  }
  exit 0;
 ' -- "$pid" "$budget_ms" "${PS_BIN:-/bin/ps}" &
 active_wait_pid=$!
 wait "$active_wait_pid" || poll_rc=$?
 active_wait_pid=
 if [ "$poll_rc" -eq 130 ] && [ "$finished" = 0 ]; then stop_reason=interrupted; finish; exit 130; fi
 # B15-22: ONLY fall through to blocking `wait "$pid"` on poll_rc == 0 (confirmed exit/zombie)!
 if [ "$poll_rc" -ne 0 ]; then
  WAIT_TIMED_OUT=1
  WAIT_EXIT_CODE="$poll_rc"
  return "$poll_rc"
 fi
 # B28-29: Retain an independent bounded deadline around final `wait "$pid"` so even a misleading
 # status provider cannot wedge the shell indefinitely!
 local rc=0 _wait_reap_to=0 _wait_alrm_pid=""
 trap '_wait_reap_to=1' ALRM
 /usr/bin/perl -MTime::HiRes=sleep -e 'my ($p,$s)=@ARGV; sleep($s); kill("ALRM",$p);' -- "$$" "${FLUX_WAIT_REAP_DEADLINE_SEC:-2.0}" &
 _wait_alrm_pid=$!
 wait "$pid" 2>/dev/null || rc=$?
 kill -KILL "$_wait_alrm_pid" 2>/dev/null || :
 wait "$_wait_alrm_pid" 2>/dev/null || :
 trap '' ALRM
 if [ "$_wait_reap_to" -eq 1 ] && kill -0 "$pid" 2>/dev/null; then
  WAIT_TIMED_OUT=1
  WAIT_EXIT_CODE=124
  return 124
 fi
 if [ "$rc" -eq 130 ] && [ "$finished" = 0 ]; then stop_reason=interrupted; finish; exit 130; fi
 WAIT_EXIT_CODE=$rc
 return 0
}
wait_bounded(){
 local pid=$1 max_ticks=$2
 wait_bounded_ms "$pid" $(( max_ticks * 200 ))
}
_stop_remaining_ms(){
 local dl_ms=${1:-0} now_ms rem_ms
 if [ "$dl_ms" -le 0 ] 2>/dev/null; then printf '300'; return 0; fi
 now_ms=$(mono_now_ms)
 rem_ms=$(( dl_ms - now_ms ))
 if [ "$rem_ms" -le 0 ]; then printf '0'; return 1; fi
 if [ "$rem_ms" -gt 300 ]; then rem_ms=300; fi
 printf '%s' "$rem_ms"
 return 0
}
stop_tree(){
 local pid=$1 expected_lstart=${2:-} expected_ppid=${3:-} stop_dl_ms=${4:-0} cur_lstart cur_ppid child child_lstart children="" q_ms
 local health_file="${CAPTURE_HEALTH_LOG:-${safe:+$safe/collection-health.txt}}"
 [ -n "$pid" ] && [ -n "$expected_lstart" ] || return 0
 if [ "$stop_dl_ms" -le 0 ] 2>/dev/null; then
  stop_dl_ms=$(( $(mono_now_ms) + 1500 ))
 fi
 q_ms=$(_stop_remaining_ms "$stop_dl_ms") || return 0
 read_pid_lstart "$pid" "$q_ms"; cur_lstart="$PID_LSTART"
 if [ -z "$cur_lstart" ]; then
  return 0
 fi
 if [ "$cur_lstart" != "$expected_lstart" ]; then
  [ -n "$health_file" ] && [ -d "$(/usr/bin/dirname "$health_file")" ] && printf 'cleanup-identity-mismatch=yes\n' >> "$health_file"
  return 0
 fi
 if [ -n "$expected_ppid" ]; then
  q_ms=$(_stop_remaining_ms "$stop_dl_ms") || return 0
  read_pid_ppid "$pid" "$q_ms"; cur_ppid="$PID_PPID"
  [ -n "$cur_ppid" ] || return 0
  if [ "$cur_ppid" != "$expected_ppid" ]; then
   [ -n "$health_file" ] && [ -d "$(/usr/bin/dirname "$health_file")" ] && printf 'cleanup-identity-mismatch=yes\n' >> "$health_file"
   return 0
  fi
 fi
 q_ms=$(_stop_remaining_ms "$stop_dl_ms") || return 0
 if _run_bounded_inspect "$q_ms" "${PGREP_BIN:-/usr/bin/pgrep}" -P "$pid"; then
  children="$_BOUNDED_OUT"
 fi
 for child in $children; do
  q_ms=$(_stop_remaining_ms "$stop_dl_ms") || break
  read_pid_lstart "$child" "$q_ms"; child_lstart="$PID_LSTART"
  [ -n "$child_lstart" ] && stop_tree "$child" "$child_lstart" "$pid" "$stop_dl_ms"
 done
 q_ms=$(_stop_remaining_ms "$stop_dl_ms") || return 0
 read_pid_lstart "$pid" "$q_ms"; cur_lstart="$PID_LSTART"
 if [ -z "$cur_lstart" ]; then
  return 0
 fi
 if [ "$cur_lstart" != "$expected_lstart" ]; then
  [ -n "$health_file" ] && [ -d "$(/usr/bin/dirname "$health_file")" ] && printf 'cleanup-identity-mismatch=yes\n' >> "$health_file"
  return 0
 fi
 if [ -n "$expected_ppid" ]; then
  q_ms=$(_stop_remaining_ms "$stop_dl_ms") || return 0
  read_pid_ppid "$pid" "$q_ms"; cur_ppid="$PID_PPID"
  [ -n "$cur_ppid" ] || return 0
  if [ "$cur_ppid" != "$expected_ppid" ]; then
   [ -n "$health_file" ] && [ -d "$(/usr/bin/dirname "$health_file")" ] && printf 'cleanup-identity-mismatch=yes\n' >> "$health_file"
   return 0
  fi
 fi
 if kill -TERM "$pid" 2>/dev/null; then
  local term_sleep_rc=0
  sleep 0.1 || term_sleep_rc=$?
  if [ "$term_sleep_rc" -eq 130 ] && [ "$finished" = 0 ]; then stop_reason=interrupted; finish; exit 130; fi
  # Re-verify BOTH lstart and parent PID after sleep before escalating to SIGKILL (B11-24).
  q_ms=$(_stop_remaining_ms "$stop_dl_ms") || return 0
  read_pid_lstart "$pid" "$q_ms"
  if [ "$PID_LSTART" = "$expected_lstart" ]; then
   if [ -z "$expected_ppid" ]; then
    kill -KILL "$pid" 2>/dev/null || :
   else
    q_ms=$(_stop_remaining_ms "$stop_dl_ms") || return 0
    read_pid_ppid "$pid" "$q_ms"
    if [ "$PID_PPID" = "$expected_ppid" ]; then
     kill -KILL "$pid" 2>/dev/null || :
    elif [ -n "$PID_PPID" ]; then
     [ -n "$health_file" ] && [ -d "$(/usr/bin/dirname "$health_file")" ] && printf 'cleanup-identity-mismatch=yes\n' >> "$health_file"
    fi
   fi
  fi
 fi
}
capture(){
 local name=$1 limit=$2 health_file="${CAPTURE_HEALTH_LOG:-$safe/collection-health.txt}";shift 2
 local status=0 self_pid="" self_rc=0 timed_out=no forced_cleanup=no out_lim=no wait_timed_out=0
 local cap_budget_ms=$(( limit * 1000 )) cap_deadline_ms rem_ms id_budget_ms watch_sec wait_ms
 self_pid=$(exec /bin/sh -c 'echo $PPID') || self_rc=$?
 if [ "$self_rc" -eq 130 ] && [ "$finished" = 0 ]; then stop_reason=interrupted; finish; exit 130; fi
 [ -n "$self_pid" ] || self_pid="$$"
 /bin/rm -f "$raw/$name.timeout" "$raw/$name.forced-cleanup"
 # B14-15, B16-12, B21-19, B21-20, B33-30: Start ONE CLOCK_MONOTONIC capture deadline BEFORE
 # launch, pass that exact absolute deadline into the process-group supervisor, drain descendants
 # on every leader exit, and track forced descendant cleanup (exit 123) separately from ok/timeout/unresolved!
 cap_deadline_ms=$(( $(mono_now_ms) + cap_budget_ms ))
 /usr/bin/perl -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC,sleep -MPOSIX=:sys_wait_h -e '
  my ($deadline_ms, $out_file, $err_file, $timeout_marker, $forced_marker, @cmd) = @ARGV;
  my $dl = $deadline_ms / 1000.0;
  if (clock_gettime(CLOCK_MONOTONIC) >= $dl) {
   if (defined $timeout_marker && length($timeout_marker)) {
    if (open(my $tf, ">", $timeout_marker)) { close($tf); }
   }
   exit 124;
  }
  my $stop_sig = 0;
  $SIG{HUP}  = sub { $stop_sig ||= 1; };
  $SIG{INT}  = sub { $stop_sig ||= 2; };
  $SIG{TERM} = sub { $stop_sig ||= 15; };
  my $cpid = fork();
  exit 1 unless defined $cpid;
  if ($cpid == 0) {
   POSIX::setpgid(0, 0);
   open(STDOUT, ">", $out_file) or exit 127;
   open(STDERR, ">", $err_file) or exit 127;
   exec("/bin/sh", "-c", "ulimit -f 128; exec \"\$@\"", "--", @cmd);
   exit 127;
  }
  POSIX::setpgid($cpid, $cpid);
  my ($reaped, $st, $timed_out, $reap_time) = (0, 0, 0, 0);
  while (!$reaped) {
   my $wp = waitpid($cpid, WNOHANG);
   if ($wp == $cpid) { $st = $?; $reaped = 1; $reap_time = clock_gettime(CLOCK_MONOTONIC); last; }
   if ($wp < 0) { $st = 1 << 8; $reaped = 1; $reap_time = clock_gettime(CLOCK_MONOTONIC); last; }
   if ($stop_sig) { last; }
   if (clock_gettime(CLOCK_MONOTONIC) >= $dl) { $timed_out = 1; last; }
   sleep 0.02;
  }
  if (!$reaped) {
   if ($timed_out && defined $timeout_marker && length($timeout_marker)) {
    if (open(my $tf, ">", $timeout_marker)) { close($tf); }
   }
   kill("TERM", -$cpid); kill("TERM", $cpid);
   my $td = clock_gettime(CLOCK_MONOTONIC) + 0.5;
   while ((!$reaped || kill(0, -$cpid)) && clock_gettime(CLOCK_MONOTONIC) < $td) {
    if (!$reaped) {
     my $wp = waitpid($cpid, WNOHANG);
     if ($wp == $cpid || $wp < 0) { $st = $?; $reaped = 1; }
    }
    last if $reaped && !kill(0, -$cpid);
    sleep 0.02;
   }
   if (!$reaped || kill(0, -$cpid)) {
    kill("KILL", -$cpid); kill("KILL", $cpid);
    my $kd = clock_gettime(CLOCK_MONOTONIC) + 1.0;
    while ((!$reaped || kill(0, -$cpid)) && clock_gettime(CLOCK_MONOTONIC) < $kd) {
     if (!$reaped) {
      my $wp = waitpid($cpid, WNOHANG);
      if ($wp == $cpid || $wp < 0) { $st = $?; $reaped = 1; }
     }
     last if $reaped && !kill(0, -$cpid);
     sleep 0.02;
    }
   }
   exit 125 if !$reaped || kill(0, -$cpid);
   exit 124 if $timed_out;
   exit(128 + ($stop_sig || 15));
  }
  my $forced = 0;
  if (kill(0, -$cpid)) {
   my $now = clock_gettime(CLOCK_MONOTONIC);
   my $rem = $dl - $now;
   my $nat_dl = $now + ($rem > 0 ? ($rem < 0.15 ? $rem : 0.15) : 0);
   while (kill(0, -$cpid) && clock_gettime(CLOCK_MONOTONIC) < $nat_dl) { sleep 0.02; }
   if (kill(0, -$cpid)) {
    $forced = 1;
    if (defined $forced_marker && length($forced_marker)) {
     if (open(my $ff, ">", $forced_marker)) { print $ff "forced-cleanup=yes\n"; close($ff); }
    }
    kill("TERM", -$cpid);
    my $td = clock_gettime(CLOCK_MONOTONIC) + 0.5;
    while (kill(0, -$cpid) && clock_gettime(CLOCK_MONOTONIC) < $td) { sleep 0.02; }
   }
   if (kill(0, -$cpid)) {
    kill("KILL", -$cpid);
    my $kd = clock_gettime(CLOCK_MONOTONIC) + 1.0;
    while (kill(0, -$cpid) && clock_gettime(CLOCK_MONOTONIC) < $kd) { sleep 0.02; }
   }
   exit 125 if kill(0, -$cpid);
  }
  if ($reap_time > $dl || clock_gettime(CLOCK_MONOTONIC) > $dl) {
   if (defined $timeout_marker && length($timeout_marker)) {
    if (open(my $tf, ">", $timeout_marker)) { close($tf); }
   }
   exit 124;
  }
  exit 123 if $forced;
  exit(($st & 127) ? (128 + ($st & 127)) : ($st >> 8));
 ' -- "$cap_deadline_ms" "$raw/$name.txt" "$raw/$name.stderr" "$raw/$name.timeout" "$raw/$name.forced-cleanup" "$@" </dev/null >/dev/null 2>&1 & capture_pid=$!
 local fast_ms=$(( cap_budget_ms < 80 ? cap_budget_ms : 80 ))
 local unresolved_owner=0
 wait_bounded_ms "$capture_pid" "$fast_ms" || :
 if [ "$WAIT_TIMED_OUT" -eq 0 ]; then
  local completed_ms
  completed_ms=$(mono_now_ms)
  if [ "$WAIT_EXIT_CODE" -eq 125 ]; then
   unresolved_owner=1
  fi
  if [ -f "$raw/$name.forced-cleanup" ] || [ "$WAIT_EXIT_CODE" -eq 123 ]; then
   forced_cleanup=yes
  fi
  if [ "$completed_ms" -gt "$cap_deadline_ms" ] || [ -f "$raw/$name.timeout" ] || [ "$WAIT_EXIT_CODE" -eq 124 ]; then
   wait_timed_out=1
   touch "$raw/$name.timeout"
  fi
  status="$WAIT_EXIT_CODE"
 else
 capture_lstart=""
 rem_ms=$(( cap_deadline_ms - $(mono_now_ms) ))
 if [ "$rem_ms" -gt 0 ]; then
  id_budget_ms=$(( rem_ms < 400 ? rem_ms : 400 ))
  read_pid_lstart_retry "$capture_pid" "$id_budget_ms"; capture_lstart="$PID_LSTART"
 fi
 if [ -n "$capture_lstart" ]; then
  rem_ms=$(( cap_deadline_ms - $(mono_now_ms) ))
  [ "$rem_ms" -gt 0 ] || rem_ms=0
  watch_sec=$(/usr/bin/perl -e 'my $ms = shift; printf "%.3f", ($ms > 0 ? $ms / 1000.0 : 0);' "$rem_ms")
  (trap - INT TERM; /usr/bin/perl -MTime::HiRes=sleep -e 'my $b = shift; sleep($b) if defined $b && $b > 0;' "$watch_sec"; if [ "$(pid_lstart "$capture_pid" 400)" = "$capture_lstart" ] && [ "$(read_pid_ppid "$capture_pid" 400; printf '%s' "$PID_PPID")" = "$self_pid" ]; then touch "$raw/$name.timeout";stop_tree "$capture_pid" "$capture_lstart" "$self_pid";fi) </dev/null >/dev/null 2>&1 & watchdog_pid=$!
  watchdog_lstart=""
  rem_ms=$(( cap_deadline_ms - $(mono_now_ms) ))
  if [ "$rem_ms" -gt 0 ]; then
   id_budget_ms=$(( rem_ms < 300 ? rem_ms : 300 ))
   read_pid_lstart_retry "$watchdog_pid" "$id_budget_ms"; watchdog_lstart="$PID_LSTART"
  fi
  rem_ms=$(( cap_deadline_ms - $(mono_now_ms) ))
  wait_ms=$(( (rem_ms > 0 ? rem_ms : 0) + 2000 ))
  wait_bounded_ms "$capture_pid" "$wait_ms" || :
  local completed_ms
  completed_ms=$(mono_now_ms)
  if [ "$WAIT_TIMED_OUT" -eq 1 ]; then
   wait_timed_out=1
   touch "$raw/$name.timeout"
   # B14-16: Retain timed-out capture identity for final cleanup instead of forgetting it!
   unresolved_captures+=("${capture_pid}|${capture_lstart}|${self_pid}|${name}")
  else
   if [ "$WAIT_EXIT_CODE" -eq 125 ]; then
    unresolved_owner=1
   fi
   if [ -f "$raw/$name.forced-cleanup" ] || [ "$WAIT_EXIT_CODE" -eq 123 ]; then
    forced_cleanup=yes
   fi
   if [ "$completed_ms" -gt "$cap_deadline_ms" ] || [ -f "$raw/$name.timeout" ] || [ "$WAIT_EXIT_CODE" -eq 124 ]; then
    # B15-23 & B23-28: Record timeout independently without hiding exit 125 unresolved ownership!
    wait_timed_out=1
    touch "$raw/$name.timeout"
   fi
   status="$WAIT_EXIT_CODE"
  fi
  stop_tree "$watchdog_pid" "$watchdog_lstart" "$self_pid"
  wait_bounded "$watchdog_pid" 10 || :
  if [ "$WAIT_TIMED_OUT" -eq 1 ]; then
   unresolved_captures+=("${watchdog_pid}|${watchdog_lstart}|${self_pid}|watchdog-${name}")
  fi
 else
  # Process identity unavailable: never signal an unverified PID, while the supervisor owns and
  # reaps its child process group independently at the exact monotonic deadline (B7-29, B14-15, B16-12, B21-20)!
  rem_ms=$(( cap_deadline_ms - $(mono_now_ms) ))
  wait_ms=$(( (rem_ms > 0 ? rem_ms : 0) + 1800 ))
  wait_bounded_ms "$capture_pid" "$wait_ms" || :
  local completed_ms
  completed_ms=$(mono_now_ms)
  if [ "$WAIT_TIMED_OUT" -eq 1 ]; then
   wait_timed_out=1
   touch "$raw/$name.timeout"
   printf '%s identity-unverified-timeout=yes\n' "$name" >> "$health_file"
   unresolved_captures+=("${capture_pid}||${self_pid}|${name}")
  else
   if [ "$WAIT_EXIT_CODE" -eq 125 ]; then
    unresolved_owner=1
   fi
   if [ -f "$raw/$name.forced-cleanup" ] || [ "$WAIT_EXIT_CODE" -eq 123 ]; then
    forced_cleanup=yes
   fi
   if [ "$completed_ms" -gt "$cap_deadline_ms" ] || [ -f "$raw/$name.timeout" ] || [ "$WAIT_EXIT_CODE" -eq 124 ]; then
    wait_timed_out=1
    touch "$raw/$name.timeout"
    printf '%s identity-unverified-timeout=yes\n' "$name" >> "$health_file"
   fi
   status="$WAIT_EXIT_CODE"
  fi
 fi
 fi
 # B14-16, B23-28 & B33-30: Track timeout, forced descendant cleanup (123), and unresolved worker
 # ownership (125) independently, prioritizing 125 > 124 > 123 while preserving EVERY health signal!
 if [ -f "$raw/$name.timeout" ] || [ "$wait_timed_out" -eq 1 ] || [ "$status" -eq 124 ]; then
  timed_out=yes
 fi
 if [ -f "$raw/$name.forced-cleanup" ] || [ "$status" -eq 123 ]; then
  forced_cleanup=yes
 fi
 if [ "$unresolved_owner" -eq 1 ]; then
  status=125
  printf '%s unresolved-owner=yes\n' "$name" >> "$health_file"
 elif [ "$timed_out" = yes ]; then
  status=124
 elif [ "$forced_cleanup" = yes ]; then
  status=123
 fi
 if [ "$forced_cleanup" = yes ]; then
  printf '%s forced-cleanup=yes\n' "$name" >> "$health_file"
 fi
 if [ "$status" = 153 ]; then out_lim=yes; fi
 capture_pid=;capture_lstart=;watchdog_pid=;watchdog_lstart=
 if [ "$name" = baseline ]; then
  baseline_exit="$status"
  if [ "$unresolved_owner" -eq 1 ]; then
   baseline_state=unresolved
  elif [ "$timed_out" = yes ] || [ "$status" -eq 124 ]; then
   baseline_state=timed-out
  elif [ "$forced_cleanup" = yes ] || [ "$status" -eq 123 ]; then
   baseline_state=forced-cleanup
  elif [ "$status" -eq 0 ]; then
   baseline_state=ok
  else
   baseline_state=failed
  fi
 fi
 printf '%s exit=%s timeout=%s forced-cleanup=%s unresolved-owner=%s output-limit=%s\n' "$name" "$status" "$timed_out" "$forced_cleanup" "$([ "$unresolved_owner" -eq 1 ] && echo yes || echo no)" "$out_lim" >> "$health_file"
 return "$status"
}
# B15-21: Parent-owned supervisor for open-ended stream & sampler loops with stop channel + lifetime cap!
start_supervised_bg(){
 local stop_file=$1 max_life_sec=$2 out_file=$3 err_file=$4
 shift 4
 /usr/bin/perl -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC,sleep -MPOSIX=:sys_wait_h -e '
  my ($stop_file, $max_life, $out_file, $err_file, @cmd) = @ARGV;
  $max_life = 180 unless defined $max_life && $max_life =~ /^\d+$/ && $max_life > 0;
  my $orig_ppid = getppid();
  my $stop_sig = 0;
  $SIG{HUP}  = sub { $stop_sig ||= 1; };
  $SIG{INT}  = sub { $stop_sig ||= 2; };
  $SIG{TERM} = sub { $stop_sig ||= 15; };
  my $cpid = fork();
  exit 1 unless defined $cpid;
  if ($cpid == 0) {
   POSIX::setpgid(0, 0);
   open(STDOUT, ">", $out_file) or exit 127;
   open(STDERR, ">", $err_file) or exit 127;
   exec { $cmd[0] } @cmd;
   exit 127;
  }
  POSIX::setpgid($cpid, $cpid);
  my $dl = clock_gettime(CLOCK_MONOTONIC) + $max_life;
  my $quiesced_file = $stop_file . ".quiesced";
  my ($reaped, $st, $stop_trigger) = (0, 0, "");
  while (!$reaped) {
   my $wp = waitpid($cpid, WNOHANG);
   if ($wp == $cpid) { $st = $?; $reaped = 1; last; }
   if ($wp < 0) { $st = 1 << 8; $reaped = 1; last; }
   # B26-21: Always evaluate a latched interruption signal BEFORE a stop file so an interrupted
   # stream can NEVER be reclassified as a clean ordinary stop!
   if ($stop_sig) { $stop_trigger = "signal"; last; }
   if (-e $stop_file) { $stop_trigger = "stop-file"; last; }
   if (getppid() != $orig_ppid) { $stop_trigger = "parent-lost"; last; }
   if (clock_gettime(CLOCK_MONOTONIC) >= $dl) { $stop_trigger = "timeout"; last; }
   sleep 0.05;
  }
  my $write_quiesced = sub {
   if (open(my $qfh, ">", $quiesced_file)) {
    print $qfh "quiesced=true\n";
    close($qfh);
   }
  };
  if (!$reaped) {
   my ($sent_term, $sent_kill) = (0, 0);
   $sent_term = 1;
   kill("TERM", -$cpid); kill("TERM", $cpid);
   my $td = clock_gettime(CLOCK_MONOTONIC) + 1.0;
   while ((!$reaped || kill(0, -$cpid)) && clock_gettime(CLOCK_MONOTONIC) < $td) {
    if (!$reaped) {
     my $wp = waitpid($cpid, WNOHANG);
     if ($wp == $cpid || $wp < 0) { $st = $?; $reaped = 1; }
    }
    last if $reaped && !kill(0, -$cpid);
    sleep 0.05;
   }
   if (!$reaped || kill(0, -$cpid)) {
    $sent_kill = 1;
    kill("KILL", -$cpid); kill("KILL", $cpid);
    my $kd = clock_gettime(CLOCK_MONOTONIC) + 1.5;
    while ((!$reaped || kill(0, -$cpid)) && clock_gettime(CLOCK_MONOTONIC) < $kd) {
     if (!$reaped) {
      my $wp = waitpid($cpid, WNOHANG);
      if ($wp == $cpid || $wp < 0) { $st = $?; $reaped = 1; }
     }
     last if $reaped && !kill(0, -$cpid);
     sleep 0.05;
    }
   }
   exit 125 if !$reaped || kill(0, -$cpid);
   $write_quiesced->();
   # B23-29, B25-33, B26-21: Always report a latched interruption signal (128 + first signal)
   # before classifying stop-file shutdown as clean; on stop-file without signal inspect actual
   # wait status!
   exit(128 + $stop_sig) if $stop_sig;
   if ($stop_trigger eq "stop-file") {
    my $sig = $st & 127;
    if ($sig == 0) {
     exit($st >> 8);
    }
    if (($sig == 15 && $sent_term) || ($sig == 9 && $sent_kill)) {
     exit 0;
    }
    exit(128 + $sig);
   }
   exit 124 if $stop_trigger eq "timeout";
   exit(128 + ($stop_sig || 15)) if $stop_trigger eq "signal";
   exit 143;
  }
  # B21-19: Always check same-group descendants after leader exits early, draining with bounded
  # TERM -> KILL waits and exiting 125 if cleanup cannot confirm group quiescence!
  if (kill(0, -$cpid)) {
   my $nat_dl = clock_gettime(CLOCK_MONOTONIC) + 0.15;
   while (kill(0, -$cpid) && clock_gettime(CLOCK_MONOTONIC) < $nat_dl) { sleep 0.02; }
   if (kill(0, -$cpid)) {
    kill("TERM", -$cpid);
    my $td = clock_gettime(CLOCK_MONOTONIC) + 0.5;
    while (kill(0, -$cpid) && clock_gettime(CLOCK_MONOTONIC) < $td) { sleep 0.02; }
   }
   if (kill(0, -$cpid)) {
    kill("KILL", -$cpid);
    my $kd = clock_gettime(CLOCK_MONOTONIC) + 1.0;
    while (kill(0, -$cpid) && clock_gettime(CLOCK_MONOTONIC) < $kd) { sleep 0.02; }
   }
   exit 125 if kill(0, -$cpid);
  }
  $write_quiesced->();
  # B27-27: Never drop a latched interruption signal received while draining descendants!
  exit(128 + $stop_sig) if $stop_sig;
  exit(($st & 127) ? (128 + ($st & 127)) : ($st >> 8));
 ' -- "$stop_file" "$max_life_sec" "$out_file" "$err_file" "$@" &
}
# B15-26, B20-15, B25-32: Bounded process-group packaging/verification step under ONE shared
# ABSOLUTE monotonic deadline (`dl_ms`), rechecking before fork, after launch, and after reaping,
# and preserving exit 125 when the process group survives KILL escalation!
run_packaging_step_bounded(){
 local dl_ms=$1 out_file=$2
 shift 2
 [ "$(mono_now_ms)" -lt "$dl_ms" ] || return 124
 /usr/bin/perl -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC,sleep -MPOSIX=:sys_wait_h -e '
  my ($deadline_ms, $out_file, @cmd) = @ARGV;
  my $dl = $deadline_ms / 1000.0;
  exit 124 if clock_gettime(CLOCK_MONOTONIC) >= $dl;
  my $cpid = fork();
  exit 1 unless defined $cpid;
  if ($cpid == 0) {
   POSIX::setpgid(0, 0);
   if (defined $out_file && length($out_file)) {
    open(STDOUT, ">", $out_file) or exit 127;
   } else {
    open(STDOUT, ">", "/dev/null");
   }
   open(STDERR, ">", "/dev/null");
   exec { $cmd[0] } @cmd;
   exit 127;
  }
  POSIX::setpgid($cpid, $cpid);
  my ($reaped, $st, $timed_out) = (0, 0, 0);
  while (1) {
   if (clock_gettime(CLOCK_MONOTONIC) >= $dl) {
    my $wp = waitpid($cpid, WNOHANG);
    if ($wp == $cpid) { $st = $?; $reaped = 1; }
    elsif ($wp < 0) { $st = 1 << 8; $reaped = 1; }
    $timed_out = 1;
    last;
   }
   my $wp = waitpid($cpid, WNOHANG);
   if ($wp == $cpid) { $st = $?; $reaped = 1; last; }
   if ($wp < 0) { $st = 1 << 8; $reaped = 1; last; }
   sleep 0.02;
  }
  if (!$reaped) {
   kill("TERM", -$cpid); kill("TERM", $cpid);
   my $td = clock_gettime(CLOCK_MONOTONIC) + 0.5;
   while ((!$reaped || kill(0, -$cpid)) && clock_gettime(CLOCK_MONOTONIC) < $td) {
    if (!$reaped) {
     my $wp = waitpid($cpid, WNOHANG);
     if ($wp == $cpid || $wp < 0) { $reaped = 1; }
    }
    last if $reaped && !kill(0, -$cpid);
    sleep 0.02;
   }
   if (!$reaped || kill(0, -$cpid)) {
    kill("KILL", -$cpid); kill("KILL", $cpid);
    my $kd = clock_gettime(CLOCK_MONOTONIC) + 1.0;
    while ((!$reaped || kill(0, -$cpid)) && clock_gettime(CLOCK_MONOTONIC) < $kd) {
     if (!$reaped) {
      my $wp = waitpid($cpid, WNOHANG);
      if ($wp == $cpid || $wp < 0) { $reaped = 1; }
     }
     last if $reaped && !kill(0, -$cpid);
     sleep 0.02;
    }
   }
   if (!$reaped || kill(0, -$cpid)) {
    if (defined $ENV{FLUX_PKG_UNRESOLVED_PGID_FILE} && length $ENV{FLUX_PKG_UNRESOLVED_PGID_FILE}) {
     if (open(my $ufh, ">>", $ENV{FLUX_PKG_UNRESOLVED_PGID_FILE})) { print $ufh "$cpid\n"; close($ufh); }
    }
    exit 125;
   }
   exit 124;
  }
  my $forced_cleanup = 0;
  if (kill(0, -$cpid)) {
   my $now = clock_gettime(CLOCK_MONOTONIC);
   my $rem = $dl - $now;
   my $nat_dl = $now + ($rem > 0 ? ($rem < 0.15 ? $rem : 0.15) : 0);
   while (kill(0, -$cpid) && clock_gettime(CLOCK_MONOTONIC) < $nat_dl) { sleep 0.02; }
   if (kill(0, -$cpid)) {
    $forced_cleanup = 1;
    kill("TERM", -$cpid);
    $now = clock_gettime(CLOCK_MONOTONIC);
    $rem = $dl - $now;
    my $t_wait = $rem > 0 ? ($rem < 0.5 ? $rem : 0.5) : 0.1;
    my $td = $now + $t_wait;
    while (kill(0, -$cpid) && clock_gettime(CLOCK_MONOTONIC) < $td) { sleep 0.02; }
   }
   if (kill(0, -$cpid)) {
    $forced_cleanup = 1;
    kill("KILL", -$cpid);
    my $kd = clock_gettime(CLOCK_MONOTONIC) + 1.0;
    while (kill(0, -$cpid) && clock_gettime(CLOCK_MONOTONIC) < $kd) { sleep 0.02; }
   }
   if (kill(0, -$cpid)) {
    if (defined $ENV{FLUX_PKG_UNRESOLVED_PGID_FILE} && length $ENV{FLUX_PKG_UNRESOLVED_PGID_FILE}) {
     if (open(my $ufh, ">>", $ENV{FLUX_PKG_UNRESOLVED_PGID_FILE})) { print $ufh "$cpid\n"; close($ufh); }
    }
    exit 125;
   }
  }
  exit 124 if $timed_out || clock_gettime(CLOCK_MONOTONIC) > $dl;
  # B35-23: Never return leader exit 0 after forcibly signaling surviving same-group workers!
  exit 123 if $forced_cleanup;
  exit(($st & 127) ? (128 + ($st & 127)) : ($st >> 8));
 ' -- "$dl_ms" "$out_file" "$@"
}
drain_unresolved_captures(){
 local health_out="${1:-$safe/collection-health.txt}"
 if [ "${#unresolved_captures[@]}" -eq 0 ]; then return 0; fi
 local urec upid ustart uppid uname urest
 for urec in "${unresolved_captures[@]}"; do
  upid="${urec%%|*}"
  urest="${urec#*|}"
  ustart="${urest%%|*}"
  urest="${urest#*|}"
  uppid="${urest%%|*}"
  uname="${urest#*|}"
  [ -n "$upid" ] || continue
  if kill -0 "$upid" 2>/dev/null; then
   if [ -n "$ustart" ]; then
    stop_tree "$upid" "$ustart" "$uppid"
    wait_bounded "$upid" 10 || :
   else
    wait_bounded "$upid" 5 || :
   fi
   if [ "$WAIT_TIMED_OUT" -eq 1 ] || kill -0 "$upid" 2>/dev/null; then
    printf '%s cleanup-survivor=yes\n' "$uname" >> "$health_out"
   fi
  else
   wait "$upid" 2>/dev/null || :
  fi
 done
 unresolved_captures=()
}
resolve_packaging_timeout_ms(){
 local raw="${FLUX_PACKAGING_TIMEOUT_MS:-}" fallback=12000 health_out="${1:-}"
 if [ -z "$raw" ]; then
  printf '%s' "$fallback"
  return 0
 fi
 if [[ "$raw" =~ ^[0-9]{1,9}$ ]] && [ "$((10#$raw))" -ge 1 ] && [ "$((10#$raw))" -le 600000 ]; then
  printf '%s' "$((10#$raw))"
  return 0
 fi
 printf 'WARN: invalid FLUX_PACKAGING_TIMEOUT_MS=%s; falling back to %s ms\n' "$raw" "$fallback" >&2
 if [ -n "$health_out" ]; then
  printf 'packaging-timeout-invalid=yes fallback-ms=%s\n' "$fallback" >> "$health_out"
 fi
 printf '%s' "$fallback"
}
verify_shareable_zip(){
 local z=$1 dl_ms=${2:-0} members name step_rc=0
 if ! [[ "$dl_ms" =~ ^[0-9]{1,15}$ ]] || [ "$((10#$dl_ms))" -le 0 ]; then
  local fallback_budget_ms
  fallback_budget_ms="$(resolve_packaging_timeout_ms "$safe/collection-health.txt")"
  dl_ms=$(( $(mono_now_ms) + fallback_budget_ms ))
 fi
 local members_raw="$raw/zip-members.raw" members_sorted="$raw/zip-members.sorted" extracted="$raw/zip-member.tmp"
 step_rc=0; run_packaging_step_bounded "$dl_ms" "" "${FLUX_ZIP_BIN:-/usr/bin/zip}" -T "$z" || step_rc=$?
 if [ "$step_rc" -ne 0 ]; then printf 'archive-failed-stage=zip-test exit=%s\n' "$step_rc" >> "$raw/archive-health.txt"; [ "$step_rc" -eq 123 ] && printf 'archive-forced-cleanup=yes\n' >> "$raw/archive-health.txt"; [ "$step_rc" -eq 125 ] && printf 'archive-unresolved-owner=yes\n' >> "$raw/archive-health.txt"; return "$step_rc"; fi
 step_rc=0; run_packaging_step_bounded "$dl_ms" "$members_raw" "${FLUX_UNZIP_BIN:-/usr/bin/unzip}" -Z1 "$z" || step_rc=$?
 if [ "$step_rc" -ne 0 ]; then printf 'archive-failed-stage=unzip-list exit=%s\n' "$step_rc" >> "$raw/archive-health.txt"; [ "$step_rc" -eq 123 ] && printf 'archive-forced-cleanup=yes\n' >> "$raw/archive-health.txt"; [ "$step_rc" -eq 125 ] && printf 'archive-unresolved-owner=yes\n' >> "$raw/archive-health.txt"; return "$step_rc"; fi
 step_rc=0; run_packaging_step_bounded "$dl_ms" "$members_sorted" /usr/bin/sort "$members_raw" || step_rc=$?
 if [ "$step_rc" -ne 0 ]; then printf 'archive-failed-stage=sort-members exit=%s\n' "$step_rc" >> "$raw/archive-health.txt"; [ "$step_rc" -eq 123 ] && printf 'archive-forced-cleanup=yes\n' >> "$raw/archive-health.txt"; [ "$step_rc" -eq 125 ] && printf 'archive-unresolved-owner=yes\n' >> "$raw/archive-health.txt"; return "$step_rc"; fi
 members=$(cat "$members_sorted" 2>/dev/null || true)
 [ "$members" = "$(printf 'README.txt\ncollection-health.txt\nreport.json')" ] || { printf 'archive-failed-stage=member-set\n' >> "$raw/archive-health.txt"; return 1; }
 for name in README.txt collection-health.txt report.json; do
  step_rc=0; run_packaging_step_bounded "$dl_ms" "$extracted" "${FLUX_UNZIP_BIN:-/usr/bin/unzip}" -p "$z" "$name" || step_rc=$?
  if [ "$step_rc" -ne 0 ]; then printf 'archive-failed-stage=extract-%s exit=%s\n' "$name" "$step_rc" >> "$raw/archive-health.txt"; [ "$step_rc" -eq 123 ] && printf 'archive-forced-cleanup=yes\n' >> "$raw/archive-health.txt"; [ "$step_rc" -eq 125 ] && printf 'archive-unresolved-owner=yes\n' >> "$raw/archive-health.txt"; return "$step_rc"; fi
  step_rc=0; run_packaging_step_bounded "$dl_ms" "" /usr/bin/cmp -s "$extracted" "$safe/$name" || step_rc=$?
  if [ "$step_rc" -ne 0 ]; then printf 'archive-failed-stage=compare-%s exit=%s\n' "$name" "$step_rc" >> "$raw/archive-health.txt"; [ "$step_rc" -eq 123 ] && printf 'archive-forced-cleanup=yes\n' >> "$raw/archive-health.txt"; [ "$step_rc" -eq 125 ] && printf 'archive-unresolved-owner=yes\n' >> "$raw/archive-health.txt"; return "$step_rc"; fi
 done
 /bin/rm -f "$members_raw" "$members_sorted" "$extracted"
 # B25-32: Recheck shared monotonic deadline immediately before declaring verification passed!
 if [ "$(mono_now_ms)" -gt "$dl_ms" ]; then
  printf 'archive-failed-stage=deadline exit=124\n' >> "$raw/archive-health.txt"
  return 124
 fi
 return 0
}
finish(){
 [ "$finished" = 0 ] || return;finished=1
 trap '' INT TERM
 if [ -n "$active_wait_pid" ];then kill -TERM "$active_wait_pid" 2>/dev/null || :; wait "$active_wait_pid" 2>/dev/null || :; active_wait_pid=; fi
 if [ -n "$capture_pid" ];then
  if [ -z "$capture_lstart" ];then read_pid_ppid "$capture_pid" 400; if [ "$PID_PPID" = "$$" ];then read_pid_lstart "$capture_pid" 400; capture_lstart="$PID_LSTART"; fi; fi
  stop_tree "$capture_pid" "$capture_lstart" "$$";wait_bounded "$capture_pid" 15 || :;[ "$WAIT_TIMED_OUT" -eq 0 ] || printf 'capture-cleanup-timeout=yes\n' >> "$safe/collection-health.txt";capture_pid=;capture_lstart=;fi
 if [ -n "$watchdog_pid" ];then
  if [ -z "$watchdog_lstart" ];then read_pid_ppid "$watchdog_pid" 400; if [ "$PID_PPID" = "$$" ];then read_pid_lstart "$watchdog_pid" 400; watchdog_lstart="$PID_LSTART"; fi; fi
  stop_tree "$watchdog_pid" "$watchdog_lstart" "$$";wait_bounded "$watchdog_pid" 15 || :;[ "$WAIT_TIMED_OUT" -eq 0 ] || printf 'watchdog-cleanup-timeout=yes\n' >> "$safe/collection-health.txt";watchdog_pid=;watchdog_lstart=;fi
 # B14-16 & B15-20: Drain retained timed-out captures before stopping collectors.
 drain_unresolved_captures "$safe/collection-health.txt"
 if [ -n "$samples_pid" ];then
  sample_state=stopped;kill -0 "$samples_pid" 2>/dev/null || sample_state=exited-early
  : > "$raw/samples.stop"
  # B22-40: Wait the supervisor's full drain window (TERM 1.0s + KILL 1.5s + margin = 3.5s) before
  # escalating to stop_tree so the supervisor finishes draining its owned process group!
  wait_bounded_ms "$samples_pid" 3500 || :
  if [ "$WAIT_TIMED_OUT" -eq 1 ]; then
   [ -n "$samples_lstart" ] && stop_tree "$samples_pid" "$samples_lstart" "$$"
   wait_bounded_ms "$samples_pid" 1500 || :
  fi
  # B8-12 & B24-20: Record sampling exit code & quiescence unconditionally and classify ANY
  # unexpected nonzero exit independently of the earlier liveness snapshot, keeping 124 and 125 distinct!
  local sample_exit="$WAIT_EXIT_CODE" sample_quiesced="no"
  if [ "$WAIT_TIMED_OUT" -eq 1 ]; then
   sample_exit=124
   sample_state=cleanup-timeout
   sample_quiesced="no"
   printf 'samples-cleanup-unresolved=yes\n' >> "$safe/collection-health.txt"
  elif [ ! -f "$raw/samples.stop.quiesced" ] || [ "$sample_exit" -eq 125 ]; then
   sample_state=cleanup-unresolved
   sample_quiesced="no"
   printf 'samples-cleanup-unresolved=yes\n' >> "$safe/collection-health.txt"
  else
   sample_quiesced="yes"
   if [ "$sample_exit" -eq 124 ]; then
    sample_state=timeout
   elif [ "$sample_exit" -ne 0 ]; then
    sample_state=exited-error
   fi
  fi
  samples_pid=;samples_lstart=
  printf 'process-sampling=%s\nprocess-sampling exit=%s quiesced=%s\n' "$sample_state" "$sample_exit" "$sample_quiesced" >> "$safe/collection-health.txt"
 fi
 local stream_exit="" stream_quiesced="no"
 if [ -n "$stream_pid" ];then
  if kill -0 "$stream_pid" 2>/dev/null;then
   : > "$raw/stream.stop"
   stream_state=stopped
  else
   stream_state=exited-early
  fi
  # B22-40: Give the supervisor its full group drain window (3.5s) before stop_tree escalation!
  wait_bounded_ms "$stream_pid" 3500 || :
  if [ "$WAIT_TIMED_OUT" -eq 1 ]; then
   [ -n "$stream_lstart" ] && stop_tree "$stream_pid" "$stream_lstart" "$$"
   wait_bounded_ms "$stream_pid" 1500 || :
  fi
  stream_exit="$WAIT_EXIT_CODE"
  if [ "$WAIT_TIMED_OUT" -eq 1 ]; then
   stream_exit=124
   stream_state=unavailable
   stream_quiesced="no"
   printf 'stream-cleanup-timeout=yes\nstream-cleanup-unresolved=yes\n' >> "$safe/collection-health.txt"
  elif [ -f "$raw/stream.stop.quiesced" ] && [ "$stream_exit" != 125 ]; then
   stream_quiesced="yes"
  else
   stream_quiesced="no"
   stream_state=unavailable
   printf 'stream-cleanup-unresolved=yes\n' >> "$safe/collection-health.txt"
  fi
  stream_pid=;stream_lstart=
  # B22-42: Require confirmed zero supervisor exit AND quiescence receipt for complete capture;
  # propagate nonzero supervisor exits (e.g. 125, 124, 143, or child failure) into stream_state & config!
  if [ "$stream_exit" = 153 ]; then
   stream_state=output-limit
  elif [ "$stream_exit" != 0 ]; then
   stream_state=unavailable
  fi
  printf 'stream exit=%s quiesced=%s\n' "$stream_exit" "$stream_quiesced" >> "$safe/collection-health.txt"
 fi
 [ -f "$raw/events.jsonl" ] || : > "$raw/events.jsonl"
 bytes=$(/usr/bin/stat -f %z "$raw/events.jsonl" 2>/dev/null || echo 0)
 [ "$bytes" -lt 4194304 ] || stream_state=output-limit
 local config_rc=0
 capture config 8 /usr/bin/osascript -l JavaScript -e 'function run(a){return JSON.stringify({expectedExecutable:a[0],version:a[1],build:a[2],selfToken:a[3],finderToken:a[4],observed:a[5],stream:a[6],selfTest:a[7],baselinePath:a[8],samplesPath:a[9],macOS:a[10],architecture:a[11],baselineState:a[12],baselineExit:a[13],streamExit:a[14],streamQuiesced:a[15]});}' "$ext" "$version" "$build" "$self_token" "$finder_token" "$observed" "$stream_state" "$self_state" "$raw/baseline.txt" "$raw/processes.txt" "$(/usr/bin/sw_vers -productVersion)" "$(/usr/bin/uname -m)" "$baseline_state" "$baseline_exit" "$stream_exit" "$stream_quiesced" || config_rc=$?
 # B26-22, R45 F-10 & R62 B-F10: Start the shared finalization deadline & unresolved PGID ledger
 # BEFORE summary production/copy/validation, and NEVER summarize a failed/timed-out config capture!
 local zip_tmp="$output/shareable.zip.tmp"
 local pkg_pgid_file="$raw/packaging-unresolved-pgids.txt"
 local pkg_budget_ms
 pkg_budget_ms="$(resolve_packaging_timeout_ms "$safe/collection-health.txt")"
 local pkg_dl_ms=$(( $(mono_now_ms) + pkg_budget_ms ))
 local zip_create_rc=0 zip_verify_rc=0 zip_unresolved=0
 /bin/rm -f "$zip_tmp" "$pkg_pgid_file"
 export FLUX_PKG_UNRESOLVED_PGID_FILE="$pkg_pgid_file"
 local report_tmp="$raw/report.json.staged.$$"
 local unavail_tmp="$raw/report.unavail.staged.$$"
 local summary_ready=0
 local summary_unavail_stage=""
 local sum_prod_rc=0 sum_cp_rc=0 sum_cmp_rc=0 sum_val_rc=0
 /bin/rm -f "$report_tmp" "$unavail_tmp"
 if [ "${config_rc:-0}" -ne 0 ]; then
  summary_unavail_stage="config-capture"
  printf 'config-capture-failed=yes\nconfig-capture-exit=%s\n' "${config_rc:-0}" >> "$safe/collection-health.txt"
  if [ "${config_rc:-0}" -eq 123 ]; then
   printf 'archive-forced-cleanup=yes stage=config-capture\n' >> "$raw/archive-health.txt"
   printf 'config-capture-forced-cleanup=yes\n' >> "$safe/collection-health.txt"
  elif [ "${config_rc:-0}" -eq 124 ]; then
   printf 'config-capture-timeout=yes\n' >> "$safe/collection-health.txt"
  elif [ "${config_rc:-0}" -eq 125 ]; then
   zip_unresolved=1
   printf 'archive-unresolved-owner=yes stage=config-capture\n' >> "$raw/archive-health.txt"
   printf 'config-capture-unresolved=yes\n' >> "$safe/collection-health.txt"
  fi
 else
 run_packaging_step_bounded "$pkg_dl_ms" "$raw/summary.txt" /bin/bash "$0" --summarize "$raw/events.jsonl" "$raw/config.txt" || sum_prod_rc=$?
 if [ "$sum_prod_rc" -eq 123 ]; then
  printf 'archive-forced-cleanup=yes stage=summary-produce\n' >> "$raw/archive-health.txt"
 fi
 if [ "$sum_prod_rc" -eq 125 ]; then
  zip_unresolved=1
  printf 'archive-unresolved-owner=yes stage=summary-produce\n' >> "$raw/archive-health.txt"
  printf 'summary-producer-unresolved=yes\n' >> "$safe/collection-health.txt"
 fi
 if [ "$sum_prod_rc" -eq 0 ]; then
  run_packaging_step_bounded "$pkg_dl_ms" "" "${FLUX_CP_BIN:-/bin/cp}" "$raw/summary.txt" "$report_tmp" || sum_cp_rc=$?
  if [ "$sum_cp_rc" -eq 123 ]; then printf 'archive-forced-cleanup=yes stage=summary-copy\n' >> "$raw/archive-health.txt"; fi
  if [ "$sum_cp_rc" -eq 125 ]; then
   zip_unresolved=1
   printf 'archive-unresolved-owner=yes stage=summary-copy\n' >> "$raw/archive-health.txt"
   printf 'summary-stage-unresolved=yes\n' >> "$safe/collection-health.txt"
  elif [ "$sum_cp_rc" -eq 0 ] && [ -s "$report_tmp" ]; then
   run_packaging_step_bounded "$pkg_dl_ms" "" /usr/bin/cmp -s "$raw/summary.txt" "$report_tmp" || sum_cmp_rc=$?
   if [ "$sum_cmp_rc" -eq 123 ]; then printf 'archive-forced-cleanup=yes stage=summary-cmp\n' >> "$raw/archive-health.txt"; fi
   if [ "$sum_cmp_rc" -eq 125 ]; then
    zip_unresolved=1
    printf 'archive-unresolved-owner=yes stage=summary-cmp\n' >> "$raw/archive-health.txt"
    printf 'summary-stage-unresolved=yes\n' >> "$safe/collection-health.txt"
   elif [ "$sum_cmp_rc" -eq 0 ]; then
    run_packaging_step_bounded "$pkg_dl_ms" "" /usr/bin/osascript -l JavaScript -e 'ObjC.import("Foundation"); function run(a){ var d=$.NSData.dataWithContentsOfFile(a[0]); if(!d||d.isNil()) throw new Error("read"); var s=$.NSString.alloc.initWithDataEncoding(d,$.NSUTF8StringEncoding); if(!s||s.isNil()) throw new Error("utf8"); var o=JSON.parse(ObjC.unwrap(s)); if(!o||typeof o!=="object"||Array.isArray(o)) throw new Error("obj"); return "ok"; }' "$report_tmp" || sum_val_rc=$?
    if [ "$sum_val_rc" -eq 123 ]; then printf 'archive-forced-cleanup=yes stage=summary-validate\n' >> "$raw/archive-health.txt"; fi
    if [ "$sum_val_rc" -eq 125 ]; then
     zip_unresolved=1
     printf 'archive-unresolved-owner=yes stage=summary-validate\n' >> "$raw/archive-health.txt"
     printf 'summary-stage-unresolved=yes\n' >> "$safe/collection-health.txt"
    elif [ "$sum_val_rc" -eq 0 ] && /bin/mv -f "$report_tmp" "$safe/report.json"; then
     summary_ready=1
    fi
   fi
  fi
  if [ "$summary_ready" -ne 1 ]; then
   summary_unavail_stage="summary-stage"
   if [ "$sum_cp_rc" -ne 125 ] && [ "$sum_cmp_rc" -ne 125 ] && [ "$sum_val_rc" -ne 125 ]; then
    /bin/rm -f "$report_tmp"
   fi
   if [ "$sum_cp_rc" -eq 124 ] || [ "$sum_cmp_rc" -eq 124 ] || [ "$sum_val_rc" -eq 124 ]; then
    printf 'summary-stage-timeout=yes\n' >> "$safe/collection-health.txt"
   fi
   printf 'summary-stage-failed=yes\n' >> "$safe/collection-health.txt"
  fi
 else
  summary_unavail_stage="summary-produce"
  if [ "$sum_prod_rc" -eq 124 ]; then
   printf 'summary-producer-timeout=yes\n' >> "$safe/collection-health.txt"
  fi
  printf 'summary-producer-failed=yes\n' >> "$safe/collection-health.txt"
 fi
 fi
 if [ "$summary_ready" -ne 1 ]; then
  if [ "$summary_unavail_stage" = "config-capture" ]; then
   printf '{"schema":1,"status":"summary-unavailable","stage":"config-capture","exitCode":%s,"absenceIsNotProof":true}\n' "${config_rc:-0}" > "$unavail_tmp" \
    && /bin/mv -f "$unavail_tmp" "$safe/report.json" \
    || { /bin/rm -f "$unavail_tmp" "$safe/report.json"; archive_failed=1; }
  else
   printf '{"schema":1,"status":"summary-unavailable","absenceIsNotProof":true}\n' > "$unavail_tmp" \
    && /bin/mv -f "$unavail_tmp" "$safe/report.json" \
    || { /bin/rm -f "$unavail_tmp" "$safe/report.json"; archive_failed=1; }
  fi
  printf 'summary-unavailable=yes\n' >> "$safe/collection-health.txt"
  [ -n "$summary_unavail_stage" ] && printf 'summary-unavailable-stage=%s\n' "$summary_unavail_stage" >> "$safe/collection-health.txt"
  echo 'Summary failed; retain this folder. You can share collection-health.txt or rerun the tool.' >&2
 fi
 # B15-20: Drain ANY timed-out captures from config/summary BEFORE freezing shareable/!
 drain_unresolved_captures "$safe/collection-health.txt"
 printf 'stop=%s\nstream=%s\n' "$stop_reason" "$stream_state" >> "$safe/collection-health.txt"
 cat > "$safe/README.txt" <<'TXT'
Review report.json and collection-health.txt before sharing this archive in your existing GitHub issue.
This archive contains allowlisted environment, registration, process-presence and UUID-correlated stage evidence only.
Self-test and the intended Finder fixture are independent. The fixture UUID does not identify its host: Finder may invoke a compact preview before Space. Inspect each attempt/context separately. Rendered Markdown formatting alone is an observation (another provider can render the same heading and bold text); matching stage and nonce log evidence is required for provider attribution. Process presence and absent logs do not establish provider selection or root cause.
A rendered stage verifies fixture DOM, not physical screen presentation; the observed outcome is recorded separately.
Raw logs, paths, document content and credentials are excluded. Raw evidence remains in the local raw folder; do not upload it.
No report has been sent. GitHub requires sign-in and a final user submission. Keep this folder if upload fails and retry attaching the same ZIP.
TXT
 # B9-55, B15-20, B15-26, B25-32, B34-10: Supervise BOTH zip creation and full verification under ONE shared
 # absolute monotonic deadline, preserving temp archive/work files whenever worker ownership is unresolved!
 run_packaging_step_bounded "$pkg_dl_ms" "" "${FLUX_ZIP_BIN:-/usr/bin/zip}" -q -X -j "$zip_tmp" "$safe/report.json" "$safe/collection-health.txt" "$safe/README.txt" || zip_create_rc=$?
 if [ "$zip_create_rc" -eq 123 ]; then
  printf 'archive-forced-cleanup=yes stage=zip-create\n' >> "$raw/archive-health.txt"
 fi
 if [ "$zip_create_rc" -eq 125 ]; then
  zip_unresolved=1
  printf 'archive-unresolved-owner=yes stage=zip-create\n' >> "$raw/archive-health.txt"
 fi
 if [ "$zip_create_rc" -eq 0 ]; then
  verify_shareable_zip "$zip_tmp" "$pkg_dl_ms" || zip_verify_rc=$?
  [ "$zip_verify_rc" -eq 125 ] && zip_unresolved=1
 fi
 unset FLUX_PKG_UNRESOLVED_PGID_FILE
 # R46 F-23: Run the bounded packaging ownership recheck on BOTH fallback ZIP success and failure
 # outcomes (mirroring diagnose-update.sh) so an unresolved summary/packaging worker PGID ledger
 # and preserved work path are never deleted when a fallback ZIP succeeds!
 local zip_cleanup_safe=1
 if [ "$zip_unresolved" -eq 1 ]; then
  if ! /usr/bin/perl -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC,sleep -MPOSIX=:errno_h -e '
    my ($pf) = @ARGV;
    open(my $fh, "<", $pf) or exit 1;
    my @pgids = grep { /^\d+$/ && $_ > 0 } map { s/^\s+|\s+$//gr } <$fh>;
    close($fh);
    exit 1 unless @pgids;
    my $dl = clock_gettime(CLOCK_MONOTONIC) + 0.5;
    while (1) {
      my $any = 0;
      for my $pg (@pgids) {
        $! = 0;
        if (kill(0, -$pg) > 0 || $! == POSIX::EPERM) { $any = 1; last; }
      }
      exit 0 unless $any;
      exit 1 if clock_gettime(CLOCK_MONOTONIC) >= $dl;
      sleep 0.02;
    }
  ' -- "$pkg_pgid_file"; then
   zip_cleanup_safe=0
  fi
 fi
 if [ "$zip_create_rc" -eq 0 ] && [ "$zip_verify_rc" -eq 0 ] && [ "$(mono_now_ms)" -le "$pkg_dl_ms" ] && /bin/mv -f "$zip_tmp" "$output/shareable.zip";then
  if [ "$zip_cleanup_safe" -eq 1 ]; then
   /bin/rm -f "$pkg_pgid_file"
  else
   printf 'archive-preserved-pgids=%s\n' "$pkg_pgid_file" >> "$raw/archive-health.txt"
   printf '\nSummary/packaging worker ownership remains unresolved; preserved %s (see %s).\n' "$pkg_pgid_file" "$raw/archive-health.txt" >&2
  fi
  drain_unresolved_captures "$raw/archive-health.txt"
  printf '\nPrepared, not sent: %s/shareable.zip\nInspect %s/shareable before attaching it. Do not upload raw/.\n' "$output" "$output"
 else
  drain_unresolved_captures "$raw/archive-health.txt"
  archive_failed=1
  /bin/rm -f "$output/shareable.zip"
  if [ "$zip_cleanup_safe" -eq 1 ]; then
   /bin/rm -f "$zip_tmp" "$pkg_pgid_file"
  else
   printf 'archive-preserved-temp-zip=%s\narchive-preserved-pgids=%s\n' "$zip_tmp" "$pkg_pgid_file" >> "$raw/archive-health.txt"
   printf '\nZIP packaging worker ownership remains unresolved; withheld shareable.zip and preserved %s (see %s).\n' "$zip_tmp" "$raw/archive-health.txt" >&2
  fi
  printf '\nZIP creation failed. Share the inspected files in %s instead; the report is preserved.\n' "$safe" >&2
 fi
}
# In macOS bash 3.2, `read -t 1` leaves SIGALRM armed while a signal trap runs; if `finish`
# takes >=1s inside the INT/TERM trap, SIGALRM siglongjmps out of `finish` back into the loop!
# Defer `finish` until `read` returns and disarms alarm(0) when interrupted during the prompt read.
on_signal(){
 stop_reason=$1
 interrupted_rc=$2
 if [ "$in_prompt_read" = 1 ]; then
  return 0
 fi
 finish
 exit "$interrupted_rc"
}
trap 'on_signal interrupted 130' INT
trap 'on_signal terminated 143' TERM
trap 'finish' EXIT
predicate="(subsystem == 'com.markdownquicklook.app' AND (eventMessage CONTAINS '$self_token' OR eventMessage CONTAINS '$finder_token')) OR ((process == 'pkd' OR process == 'sandboxd' OR process == 'amfid' OR process == 'syspolicyd') AND eventMessage CONTAINS 'com.xykong.Markdown')"
# B15-21: Supervise open-ended stream & process sampler with stop-file channels + independent lifetime ceilings!
start_supervised_bg "$raw/stream.stop" "$((duration + 120))" "$raw/events.jsonl" "$raw/stream.stderr" /bin/bash -c 'ulimit -f 4096; exec /usr/bin/log stream --style ndjson --level debug --predicate "$1"' _ "$predicate"
stream_pid=$!
read_pid_lstart_retry "$stream_pid" 800; stream_lstart="$PID_LSTART"
start_supervised_bg "$raw/samples.stop" "$((duration + 120))" "$raw/processes.txt" "$raw/processes.stderr" /bin/bash -c '
 ulimit -f 1024
 sample=0
 while [ ! -e "$1" ];do
  sample=$((sample+1));printf "sample=%s\n" "$sample"
  for name in MarkdownPreview QuickLookUIService Finder;do
   for pid in $(/usr/bin/pgrep -x "$name" 2>/dev/null);do /bin/ps -p "$pid" -o pid=,comm= 2>/dev/null || :;done
  done
  sleep 2
 done
' _ "$raw/samples.stop"
samples_pid=$!
read_pid_lstart_retry "$samples_pid" 800; samples_lstart="$PID_LSTART"
# B25-31 & B33-30: Preserve status 125 (unresolved owner), 124 (timed-out), and 123 (forced-cleanup)
# in both collection-health.txt and config.txt/report.json so interrupted baselines never claim ok!
if capture baseline 8 "$exe" --quicklook-diagnostics; then
 baseline_state=ok
 baseline_exit=0
else
 baseline_exit=$?
 if [ "$baseline_exit" -eq 125 ]; then
  baseline_state=unresolved
 elif [ -f "$raw/baseline.timeout" ] || [ "$baseline_exit" -eq 124 ]; then
  baseline_state=timed-out
 elif [ -f "$raw/baseline.forced-cleanup" ] || [ "$baseline_exit" -eq 123 ]; then
  baseline_state=forced-cleanup
 else
  baseline_state=failed
 fi
fi
if [ "$baseline_state" != ok ] || ! /usr/bin/grep -qx -- '- diagnosticSessionSchema: 2' "$raw/baseline.txt";then
 echo 'This app does not advertise stage tracing. Missing stages will remain unconfirmed; no repair is needed just to collect.'
fi
printf 'Session ready: %s\nCollection is local. Do not reinstall or repair during this attempt.\n' "$output"
if [ "$no_ui" = false ];then
 echo 'Running one self-test before the Finder comparison...'
 if capture self-test 40 "$exe" --quicklook-self-test --probe-token "$self_token";then
  if /usr/bin/grep -qx 'quicklook_preview=rendered' "$raw/self-test.txt";then self_state=rendered;else self_state=unconfirmed;fi
 else
  self_exit=$?
  self_state=failed
  if [ "$self_exit" -eq 125 ]; then
   self_state=unresolved
  elif [ -f "$raw/self-test.timeout" ] || [ "$self_exit" -eq 124 ]; then
   self_state=timed-out
  elif [ -f "$raw/self-test.forced-cleanup" ] || [ "$self_exit" -eq 123 ]; then
   self_state=forced-cleanup
  elif /usr/bin/grep -qx 'quicklook_preview=unconfirmed' "$raw/self-test.txt";then
   self_state=unconfirmed
  fi
 fi
 capture reveal 5 /usr/bin/open -R "$fixture" || echo "Finder reveal failed. Select this test file manually: $fixture"
 echo 'In Finder select the revealed test file, press Space ONCE, then return here.'
fi
printf 'Observation: %ss. Choose 1 rendered / 2 plain text / 3 blank / 4 error / 5 not checked (Ctrl+C keeps partial evidence).\n' "$duration"
# B27-46 & B33-43: Bound observation waiting with CLOCK_MONOTONIC (`mono_now_ms`), using a
# millisecond-capable POSIX termios+select reader on TTYs (compatible with macOS Bash 3.2) and
# rechecking the exact monotonic deadline BEFORE accepting any keypress!
read_tty_key_until() {
 local dl_ms=$1
 /usr/bin/perl -MPOSIX -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC -e '
  my ($deadline_ms) = @ARGV;
  my $dl = $deadline_ms / 1000.0;
  exit 124 if clock_gettime(CLOCK_MONOTONIC) >= $dl;
  my $sig_got = 0;
  $SIG{INT}  = sub { $sig_got ||= 2; };
  $SIG{TERM} = sub { $sig_got ||= 15; };
  my $fd = fileno(STDIN);
  my $orig = POSIX::Termios->new();
  my $have_tty = (defined $fd && POSIX::isatty($fd) && $orig->getattr($fd)) ? 1 : 0;
  my $restore = sub {
   if ($have_tty) {
    $orig->setattr($fd, &POSIX::TCSANOW);
   }
  };
  if ($have_tty) {
   my $raw = POSIX::Termios->new();
   $raw->getattr($fd);
   my $lflag = $raw->getlflag();
   $raw->setlflag($lflag & ~(&POSIX::ICANON | &POSIX::ECHO));
   $raw->setcc(&POSIX::VMIN, 1);
   $raw->setcc(&POSIX::VTIME, 0);
   $raw->setattr($fd, &POSIX::TCSANOW);
  }
  my ($rc, $ch) = (124, "");
  while (1) {
   if ($sig_got) { $rc = 128 + $sig_got; last; }
   my $now = clock_gettime(CLOCK_MONOTONIC);
   my $rem = $dl - $now;
   if ($rem <= 0) { $rc = 124; last; }
   my $wait = $rem < 0.25 ? $rem : 0.25;
   my $rin = "";
   vec($rin, $fd, 1) = 1;
   my $n = select($rin, undef, undef, $wait);
   if ($sig_got) { $rc = 128 + $sig_got; last; }
   if ($n < 0) {
    next if $!{EINTR};
    $rc = 2;
    last;
   }
   if ($n > 0) {
    if (clock_gettime(CLOCK_MONOTONIC) > $dl) { $rc = 124; last; }
    my $buf = "";
    my $r = POSIX::read($fd, $buf, 1);
    if ($sig_got) { $rc = 128 + $sig_got; last; }
    if (!defined $r || $r <= 0) { $rc = 2; last; }
    if (clock_gettime(CLOCK_MONOTONIC) > $dl) { $rc = 124; last; }
    $ch = $buf;
    $rc = 0;
    last;
   }
  }
  $restore->();
  print $ch if $rc == 0;
  exit $rc;
 ' -- "$dl_ms"
}
obs_deadline_ms=$(( $(mono_now_ms) + duration * 1000 ))
tty_eof=0
while true;do
 [ "$interrupted_rc" = 0 ] || break
 obs_now_ms=$(mono_now_ms)
 [ "$obs_now_ms" -lt "$obs_deadline_ms" ] || break
 obs_rem_ms=$(( obs_deadline_ms - obs_now_ms ))
 if [ -t 0 ] && [ "$tty_eof" -eq 0 ];then
  in_prompt_read=1
  read_rc=0
  answer=$(read_tty_key_until "$obs_deadline_ms") || read_rc=$?
  in_prompt_read=0
  if [ "$read_rc" -eq 130 ] && [ "$interrupted_rc" = 0 ]; then stop_reason=interrupted; interrupted_rc=130; fi
  if [ "$read_rc" -eq 143 ] && [ "$interrupted_rc" = 0 ]; then stop_reason=terminated; interrupted_rc=143; fi
  [ "$interrupted_rc" = 0 ] || break
  if [ "$read_rc" -eq 124 ]; then
   break
  elif [ "$read_rc" -eq 2 ]; then
   tty_eof=1
   continue
  elif [ "$read_rc" -eq 0 ];then
   [ "$(mono_now_ms)" -le "$obs_deadline_ms" ] || break
   case "$answer" in 1) observed=rendered;;2) observed=plain-text;;3) observed=blank;;4) observed=error;;5) observed=not-checked;;*) continue;;esac
   stop_reason=user-finished;break
  fi
 else
  if [ "$obs_rem_ms" -ge 1000 ]; then
   obs_sleep_sec=1
  else
   obs_sleep_sec=$(/usr/bin/awk -v ms="$obs_rem_ms" 'BEGIN { printf "%.3f", ms / 1000.0 }')
  fi
  sleep "$obs_sleep_sec"
  [ "$interrupted_rc" = 0 ] || break
 fi
done
finish
[ "$interrupted_rc" = 0 ] || exit "$interrupted_rc"
[ "$archive_failed" = 0 ] || exit 1
