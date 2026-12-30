const assert=(condition,message)=>{if(!condition)throw new Error(message);};
const root=document.querySelector('.markdown-body');
assert(root,'Standalone document root missing');root.getBoundingClientRect();await document.fonts.ready;
const formulas=[...root.querySelectorAll('mjx-container')];
// B29-22: Require EVERY formula container to own exactly one assistive MathML tree in addition to
// checking the document-wide count (catches missing-on-one + duplicated-on-another!).
assert(formulas.length===12 && root.querySelectorAll('mjx-assistive-mml math').length===12 && formulas.every(node=>node.querySelectorAll('mjx-assistive-mml math').length===1),'Offline mathematics/semantics missing');
assert(formulas.every(node=>{const r=node.querySelector('svg')?.getBoundingClientRect();return r&&r.width>0&&r.height>0;}),'Offline formula has empty geometry');
assert(!document.querySelector('script,.block-copy-tools,.error-feedback-controls'),'Runtime/UI controls leaked into export');
const links=[...root.querySelectorAll('a[href^="#"]')];
assert(links.length===1,'Expected single offline reference link');
// B21-25: Independently locate the Pythagorean equation from assistive MathML/data-latex and
// verify the sole offline fragment link resolves uniquely inside that exact equation!
const pythagoreanContainers=formulas.filter(node=>{
    const math=node.querySelector('mjx-assistive-mml math');
    if(!math)return false;
    const isDisplay=node.getAttribute?.('display')==='true'||math.getAttribute?.('display')==='block';
    if(!isDisplay)return false;
    const latex=(math.getAttribute('data-latex')||'').replace(/\s+/g,'');
    const text=(math.textContent||'').replace(/\s+/g,'');
    const hasNumberOne=text.includes('(1)')||latex.includes('\\tag{1}');
    const hasFormula=latex.includes('a^2+b^2=c^2')||text.includes('a2+b2=c2');
    return hasNumberOne&&hasFormula;
});
assert(pythagoreanContainers.length===1,'Offline export missing unique Pythagorean equation container');
const eqContainer=pythagoreanContainers[0];
const rawHost=eqContainer.closest('.flux-math-source');
const pythagoreanHost=(rawHost && rawHost.querySelectorAll('mjx-container').length===1)?rawHost:eqContainer;
const refHref=links[0].getAttribute('href')||'';
assert(refHref.startsWith('#')&&refHref.length>1,'Offline reference missing fragment href');
const refTargetId=decodeURIComponent(refHref.slice(1));
const refTargets=[...document.querySelectorAll('[id]')].filter(el=>el.id===refTargetId);
assert(refTargets.length===1,'Offline reference target ID must be unique');
const refTarget=refTargets[0];
const targetNearestContainer=refTarget.closest('mjx-container');
assert(refTarget!==root&&refTarget!==links[0]&&!links[0].contains(refTarget)&&(!targetNearestContainer||targetNearestContainer===eqContainer)&&(refTarget===pythagoreanHost||refTarget===eqContainer||pythagoreanHost.contains(refTarget)),'Offline reference target does not belong to Pythagorean equation');
assert(links.every(link=>!link.closest('[aria-hidden="true"]')),'Offline navigation hidden from accessibility');
return {formulas:formulas.length,assistive:12,validReferenceTargets:links.length,scripts:document.scripts.length};
