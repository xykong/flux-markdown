const input=JSON.parse(source);
const assert=(condition,message)=>{if(!condition)throw new Error(message);};
for(let i=0;i<150&&typeof window.renderMarkdown!=='function';i++)await new Promise(r=>setTimeout(r,20));
assert(typeof window.renderMarkdown==='function','Renderer handshake did not complete');
await window.renderMarkdown(input.original,{context:'app',showCopyButtons:true,imageData:input.imageData});
const root=document.getElementById('markdown-preview');
const original={math:root.querySelectorAll('mjx-container').length,errors:root.querySelectorAll('.math-error').length,mermaid:root.querySelectorAll('.mermaid svg').length,graphviz:root.querySelectorAll('.graphviz-diagram svg').length,vega:root.querySelectorAll('.vega-diagram svg').length,end:root.textContent.includes('文档结束标记')};
assert(original.math===14 && original.errors===1,'Original formula/expected-error count changed');
assert(original.mermaid===8 && original.graphviz===1 && original.vega===1,'Original diagram output missing');
assert(original.end && !root.querySelector('.render-error,.mermaid-error,.graphviz-error,.vega-error'),'Full original document did not complete');
const matrix=root.querySelector('math[data-latex*="bmatrix"]');
assert(matrix && matrix.querySelectorAll('mtable').length===2 && [...matrix.querySelectorAll('mtable')].every(table=>table.querySelectorAll('mtr').length===2),'Matrix/cases semantic rows are incomplete');
assert(root.textContent.includes('条件概率'),'Chinese mathematical text missing');
// B21-25, B22-55 & B22-56: Reusable full valid-corpus assertion verifying formula count,
// assistive MathML, positive SVG geometry, zero errors, and single-equation Pythagorean reference!
function verifyValidCorpus(stageLabel){
    const containers=[...root.querySelectorAll('mjx-container')];
    const assistive=root.querySelectorAll('mjx-assistive-mml math').length;
    // B29-22: Require EVERY formula container to own exactly one assistive MathML tree in addition
    // to checking the document-wide total (catches missing-on-one + duplicated-on-another!).
    const perContainerAssistiveOk=containers.every(node=>node.querySelectorAll('mjx-assistive-mml math').length===1);
    const errors=root.querySelectorAll('.math-error').length;
    assert(containers.length===12 && assistive===12 && perContainerAssistiveOk && errors===0,`Valid mathematical corpus failed at ${stageLabel} (containers=${containers.length}, assistive=${assistive}, perContainerAssistiveOk=${perContainerAssistiveOk}, errors=${errors})`);
    const positiveGeometry=containers.every(node=>{
        const r=node.querySelector('svg')?.getBoundingClientRect();
        return Boolean(r&&Number.isFinite(r.width)&&Number.isFinite(r.height)&&r.width>0&&r.height>0);
    });
    assert(positiveGeometry,`Valid mathematical corpus has empty formula geometry at ${stageLabel}`);
    const reference=root.querySelector('a.math-reference-link');
    assert(reference && reference.getAttribute('aria-label')==='(1)',`Incorrect reference label at ${stageLabel}`);
    const pythagoreanContainers=containers.filter(node=>{
        const math=node.querySelector('mjx-assistive-mml math');
        if(!math)return false;
        const isDisplay=node.getAttribute('display')==='true'||math.getAttribute('display')==='block';
        if(!isDisplay)return false;
        const latex=(math.getAttribute('data-latex')||'').replace(/\s+/g,'');
        const text=(math.textContent||'').replace(/\s+/g,'');
        const hasNumberOne=text.includes('(1)')||latex.includes('\\tag{1}');
        const hasFormula=latex.includes('a^2+b^2=c^2')||text.includes('a2+b2=c2');
        return hasNumberOne&&hasFormula;
    });
    assert(pythagoreanContainers.length===1,`Expected unique Pythagorean equation container at ${stageLabel}`);
    const eqContainer=pythagoreanContainers[0];
    const rawHost=eqContainer.closest('.flux-math-source');
    const pythagoreanHost=(rawHost && rawHost.querySelectorAll('mjx-container').length===1)?rawHost:eqContainer;
    const refHref=reference.getAttribute('href')||'';
    assert(refHref.startsWith('#')&&refHref.length>1,`Reference link missing fragment target at ${stageLabel}`);
    const refTargetId=decodeURIComponent(refHref.slice(1));
    const refTargets=[...document.querySelectorAll('[id]')].filter(el=>el.id===refTargetId);
    assert(refTargets.length===1,`Reference target ID must be unique in document at ${stageLabel}`);
    const refTarget=refTargets[0];
    const targetNearestContainer=refTarget.closest('mjx-container');
    assert(
        refTarget!==root
        && refTarget!==reference
        && !reference.contains(refTarget)
        && (!targetNearestContainer || targetNearestContainer===eqContainer)
        && (refTarget===pythagoreanHost||refTarget===eqContainer||pythagoreanHost.contains(refTarget)),
        `Reference target does not belong strictly to the Pythagorean equation at ${stageLabel}`
    );
    return {math:containers.length,assistive,errors,positiveGeometry,referenceValid:true};
}
await window.renderMarkdown(input.valid,{context:'app',showCopyButtons:true});
await window.waitForExportReady();
const initialValid=verifyValidCorpus('initial');
const html=window.exportHTML();
await window.renderMarkdown(input.invalid,{context:'app'});
let rejected=false;try{await window.waitForExportReady();}catch{rejected=true;}
assert(rejected,'Invalid mathematics falsely allowed successful export');
assert(JSON.stringify(await window.prepareExport())===JSON.stringify({status:'mathematics'}),'Native preparation did not return the closed mathematical blocker');
await window.renderMarkdown(input.valid,{context:'app'});await window.waitForExportReady();
const recoveryValid=verifyValidCorpus('recovery');
assert(JSON.stringify(await window.prepareExport())===JSON.stringify({status:'ready'}),'Native preparation did not recover');
return {exportPreparation:true,original,validMath:initialValid.math,initialValid,invalidExportRejected:rejected,recovery:true,recoveryValid,html};
