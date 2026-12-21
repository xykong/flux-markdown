import { readingRect } from './reading-geometry';
import { setReadingZoom } from './reading-zoom';
import { feedbackGeneration } from './error-feedback';
import { workflowButton, workflowLabels } from './reading-workflow-ui';
import { isCommandOnly } from './keyboard-shortcuts';
import { revealCollapsedAncestors } from './blockquote-collapse';
import { findSourceLineTarget } from './position-navigation';
import { updateReadingControlsLayout } from './reading-controls';

export interface ReadingState { id: string; hash: string; index: number; top: number; scrollY: number; zoom: number; sourceLine?: number }
let documentId='';
let history: ReadingState[]=[];
let cursor=-1;
let restoring=false;
let rendering=false;
let renderAnchor: ReadingState | undefined;
let saveTimer: ReturnType<typeof setTimeout> | undefined;
let nativeHistory=false;
function blocks(): HTMLElement[] {
    const root=document.getElementById('markdown-preview');
    if(!root)return [];
    if(root.classList.contains('source-mode')){
        const rows=Array.from(root.querySelectorAll<HTMLElement>('.source-diff-line'));
        if(rows.length)return rows;
    }
    return Array.from(root.children).filter((el): el is HTMLElement=>el instanceof HTMLElement);
}
function fingerprint(element: HTMLElement): string {
    let text='';
    const walker=document.createTreeWalker(element,NodeFilter.SHOW_TEXT,{acceptNode:node=>node.parentElement?.closest('style,script,.diagram-tools,.block-copy-tools,.error-feedback-controls')?NodeFilter.FILTER_REJECT:NodeFilter.FILTER_ACCEPT});
    let node:Node | null;
    while(text.length<4096 && (node=walker.nextNode()))text+=' '+node.textContent;
    let value=2166136261;
    for(const c of text.replace(/\s+/g,' ').trim().slice(0,4096))value=Math.imul(value^c.charCodeAt(0),16777619);
    return (value>>>0).toString(16);
}
export function captureReadingState(): ReadingState {
    const root=document.getElementById('markdown-preview');
    const list=blocks();
    const isSource=!!root?.classList.contains('source-mode');
    const rect=root && readingRect(root);
    const top=Math.max(80,document.getElementById('reading-controls')?.getBoundingClientRect().bottom || 0)+8;
    let element=rect && document.elementFromPoint?.(Math.max(2,rect.left)+Math.min(rect.width,innerWidth-Math.max(2,rect.left))/2,Math.min(top,innerHeight-2));
    if(isSource){
        element=element?.closest?.('.source-diff-line') || null;
    }else{
        while(element?.parentElement && element.parentElement!==root)element=element.parentElement;
    }
    const target=list.find(el=>el===element) || list.find(el=>readingRect(el).bottom>top) || list[0];
    const lineNode=target?.hasAttribute('data-source-line') ? target : target?.querySelector<HTMLElement>(':scope > [data-source-line]');
    const parsedLine=Number(lineNode?.getAttribute('data-source-line') || '');
    const sourceLine=Number.isInteger(parsedLine) && parsedLine>0 ? parsedLine : undefined;
    const state: ReadingState={id:target?.id || '',hash:target?fingerprint(target):'',index:Math.max(0,list.indexOf(target)),top:(target && readingRect(target).top) || 0,scrollY:window.scrollY,zoom:parseFloat(root?.style.getPropertyValue('zoom') || '') || 1};
    if(sourceLine!==undefined)state.sourceLine=sourceLine;
    return state;
}
/**
 * A scroll made while Quick Look shows or resizes the preview can reach the page but not
 * the screen: clicks then land a line or two away from the text under the pointer.
 * A real one-pixel scroll and back makes the screen take the page's position again.
 */
export function resyncScrollPosition(): void {
    const y=window.scrollY, x=window.scrollX;
    window.scrollTo({top:y>0?y-1:y+1,left:x,behavior:'instant' as ScrollBehavior});
    requestAnimationFrame(()=>window.scrollTo({top:y,left:x,behavior:'instant' as ScrollBehavior}));
}
export function restoreReadingState(state: ReadingState): boolean {
    if(!state || !Number.isFinite(state.zoom) || !Number.isFinite(state.top) || !Number.isInteger(state.index))return false;
    restoring=true;
    setReadingZoom(state.zoom);
    const root=document.getElementById('markdown-preview'), list=blocks();
    const byID=state.id?document.getElementById(state.id):null;
    let target: HTMLElement | undefined = byID && root?.contains(byID) ? byID : undefined;
    if(!target && root && typeof state.sourceLine==='number' && Number.isInteger(state.sourceLine) && state.sourceLine>0){
        const byLine=findSourceLineTarget(root,state.sourceLine);
        if(byLine && root.contains(byLine))target=byLine;
    }
    if(!target) {
        const matches=list.filter(el=>fingerprint(el)===state.hash);
        matches.sort((a,b)=>Math.abs(list.indexOf(a)-state.index)-Math.abs(list.indexOf(b)-state.index));
        target=matches[0] || list[Math.max(0,Math.min(list.length-1,state.index))];
    }
    if(target)window.scrollBy({top:readingRect(target).top-state.top,left:0,behavior:'instant' as ScrollBehavior});
    else window.scrollTo({top:state.scrollY || 0,left:0,behavior:'instant' as ScrollBehavior});
    restoring=false;
    requestAnimationFrame(()=>requestAnimationFrame(resyncScrollPosition));
    window.dispatchEvent(new Event('scroll'));
    saveReadingState();return true;
}
function post(action: string, extra: Record<string,unknown>={}): boolean {
    const bridge=window.webkit?.messageHandlers.readingJourney;
    if(!bridge || !documentId)return false;
    bridge.postMessage({action,generation:feedbackGeneration(),documentId,...extra});return true;
}
export function saveReadingState(): void {
    if(!restoring && !rendering && !document.getElementById('diagram-focus') && document.getElementById('markdown-preview')?.childElementCount)post('save',{state:captureReadingState()});
}
window.addEventListener('scroll',()=>{clearTimeout(saveTimer);saveTimer=setTimeout(saveReadingState,200);},{passive:true});
window.addEventListener('pagehide',saveReadingState);
window.addEventListener('readingZoomChanged',()=>{clearTimeout(saveTimer);saveTimer=setTimeout(saveReadingState,200);});
export function beginReadingRender(nextId?: string): ReadingState | undefined {
    const sameDocument=!!nextId && nextId===documentId;
    // A superseded render has only a partial tree. Carry the last completed
    // reading anchor through it instead of replacing durable state with its top.
    if(!sameDocument)renderAnchor=undefined;
    else if(!rendering && blocks().length)renderAnchor=captureReadingState();
    if(nextId && !sameDocument){history=[];cursor=-1;window.scrollTo({top:0,left:0,behavior:'instant' as ScrollBehavior});}
    documentId=nextId || '';
    rendering=true;
    return renderAnchor;
}
export function abortReadingRender(): void {
    rendering=false;
}
export function finishReadingRender(saved?: ReadingState, preserved?: ReadingState): void {
    rendering=false;renderAnchor=undefined;
    const nextState=preserved || saved;
    if(nextState)restoreReadingState(nextState);
    installNavigation();saveReadingState();
}
function same(a: ReadingState,b: ReadingState): boolean {return a.id===b.id && a.hash===b.hash && a.zoom===b.zoom && Math.abs(a.top-b.top)<3;}
export function recordReadingJump(before: ReadingState, after: ReadingState): void {
    if(same(before,after))return;
    if(post('jump',{before,after}))return;
    if(cursor<0){history=[before];cursor=0;}else history[cursor]=before;
    history.splice(cursor+1);history.push(after);if(history.length>100)history.shift();cursor=history.length-1;updateNavigation();
}
export function jumpToReadingTarget(target: Element): boolean {
    revealCollapsedAncestors(target,{focus:false});
    const root=document.getElementById('markdown-preview');
    const hasLayout=(root?.getBoundingClientRect().height || 0)>0;
    if(hasLayout && typeof target.getClientRects==='function' && target.getClientRects().length===0)return false;
    const before=captureReadingState();
    const list=blocks();
    let block:Element=target;
    if(!root?.classList.contains('source-mode')){
        while(block.parentElement && block.parentElement.id!=='markdown-preview')block=block.parentElement;
    }
    const zoom=before.zoom;
    const margin=(parseFloat(getComputedStyle(target).scrollMarginTop) || 0)*zoom;
    const delta=readingRect(target).top-margin;
    const parsedLine=Number(block.getAttribute('data-source-line') || '');
    const after:ReadingState={id:block.id,hash:fingerprint(block as HTMLElement),index:Math.max(0,list.indexOf(block as HTMLElement)),top:readingRect(block).top-delta,scrollY:Math.max(0,window.scrollY+delta),zoom};
    if(Number.isInteger(parsedLine) && parsedLine>0)after.sourceLine=parsedLine;
    const reduced=window.matchMedia?.('(prefers-reduced-motion: reduce)').matches;
    target.scrollIntoView({behavior:reduced?'auto':'smooth',block:'start'});
    recordReadingJump(before,after);
    return true;
}
export function navigateReadingHistory(direction: number): void {
    if(post('navigate',{direction,state:captureReadingState()}))return;
    const next=cursor+(direction<0?-1:1);
    if(next<0 || next>=history.length)return;
    history[cursor]=captureReadingState();cursor=next;restoreReadingState(history[cursor]);updateNavigation();
}
let navContainer: HTMLElement | null = null;
let navBackButton: HTMLButtonElement | null = null;
let navForwardButton: HTMLButtonElement | null = null;

function resolveShellNavigation(): { nav: HTMLElement; back: HTMLButtonElement; forward: HTMLButtonElement } | null {
    const preview = document.getElementById('markdown-preview');
    if (navContainer && navBackButton && navForwardButton && navContainer.isConnected && (!preview || !preview.contains(navContainer))) {
        return { nav: navContainer, back: navBackButton, forward: navForwardButton };
    }
    const shell = document.getElementById('reading-toolbar') || document.getElementById('reading-controls');
    const candidate = shell?.querySelector<HTMLElement>(':scope > #reading-navigation')
        ?? document.getElementById('reading-navigation');
    if (candidate && (!preview || !preview.contains(candidate))) {
        const buttons = candidate.querySelectorAll<HTMLButtonElement>('button');
        if (buttons.length >= 2) {
            navContainer = candidate;
            navBackButton = buttons[0];
            navForwardButton = buttons[1];
            return { nav: navContainer, back: navBackButton, forward: navForwardButton };
        }
    }
    navContainer = null;
    navBackButton = null;
    navForwardButton = null;
    return null;
}

export function updateNavigation(back?: boolean, forward?: boolean): void {
    if(back!==undefined)nativeHistory=true;
    const resolved = resolveShellNavigation();
    if(resolved){
        resolved.back.disabled=back===undefined ? cursor<=0 : !back;
        resolved.forward.disabled=forward===undefined ? cursor<0 || cursor>=history.length-1 : !forward;
    }
    updateReadingControlsLayout();
}
function installNavigation(): void {
    if(document.documentElement.dataset.context!=='app')return;
    let resolved = resolveShellNavigation();
    const s=workflowLabels();
    if(!resolved){
        const shell = document.getElementById('reading-toolbar') || document.getElementById('reading-controls');
        if (shell) {
            const nav=document.createElement('span');
            nav.id='reading-navigation';
            const backBtn = workflowButton('←',()=>navigateReadingHistory(-1));
            const forwardBtn = workflowButton('→',()=>navigateReadingHistory(1));
            nav.append(backBtn, forwardBtn);
            shell.prepend(nav);
            navContainer = nav;
            navBackButton = backBtn;
            navForwardButton = forwardBtn;
            resolved = { nav, back: backBtn, forward: forwardBtn };
        }
    }
    if(resolved){
        resolved.back.title=s.back; resolved.back.setAttribute('aria-label',s.back);
        resolved.forward.title=s.forward; resolved.forward.setAttribute('aria-label',s.forward);
    }
    if(!nativeHistory)updateNavigation();post('availability');
}
document.addEventListener('keydown',event=>{
    if(document.documentElement.dataset.context==='app' && isCommandOnly(event) && ['[',']'].includes(event.key)){
        event.preventDefault();navigateReadingHistory(event.key==='['?-1:1);
    }
});
