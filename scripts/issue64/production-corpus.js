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
await window.renderMarkdown(input.valid,{context:'app',showCopyButtons:true});
await window.waitForExportReady();
assert(root.querySelectorAll('mjx-container').length===12 && !root.querySelector('.math-error'),'Valid mathematical corpus failed');
const reference=root.querySelector('a.math-reference-link');
assert(reference && reference.getAttribute('aria-label')==='(1)','Incorrect reference label');
// B21-25: Independently locate the Pythagorean equation from its source/assistive semantics and
// require the unique decoded reference destination to belong strictly to that equation (not root or a neighbor)!
const pythagoreanContainers=[...root.querySelectorAll('mjx-container')].filter(node=>{
    const math=node.querySelector('mjx-assistive-mml math');
    if(!math)return false;
    const latex=(math.getAttribute('data-latex')||'').replace(/\s+/g,'');
    const text=(math.textContent||'').replace(/\s+/g,'');
    return latex.includes('a^2+b^2=c^2')||(text.includes('a2+b2=c2')&&text.includes('(1)'));
});
assert(pythagoreanContainers.length===1,'Expected unique Pythagorean equation container');
const pythagoreanHost=pythagoreanContainers[0].closest('.flux-math-source')||pythagoreanContainers[0];
const refHref=reference.getAttribute('href')||'';
assert(refHref.startsWith('#')&&refHref.length>1,'Reference link missing fragment target');
const refTargetId=decodeURIComponent(refHref.slice(1));
const refTargets=[...document.querySelectorAll('[id]')].filter(el=>el.id===refTargetId);
assert(refTargets.length===1,'Reference target ID must be unique in document');
const refTarget=refTargets[0];
assert(refTarget!==root&&(refTarget===pythagoreanHost||refTarget===pythagoreanContainers[0]||pythagoreanHost.contains(refTarget)),'Reference target does not belong to the Pythagorean equation');
const html=window.exportHTML();
await window.renderMarkdown(input.invalid,{context:'app'});
let rejected=false;try{await window.waitForExportReady();}catch{rejected=true;}
assert(rejected,'Invalid mathematics falsely allowed successful export');
assert(JSON.stringify(await window.prepareExport())===JSON.stringify({status:'mathematics'}),'Native preparation did not return the closed mathematical blocker');
await window.renderMarkdown(input.valid,{context:'app'});await window.waitForExportReady();
assert(!root.querySelector('.math-error'),'Valid document did not recover after invalid input');
assert(JSON.stringify(await window.prepareExport())===JSON.stringify({status:'ready'}),'Native preparation did not recover');
return {exportPreparation:true,original,validMath:12,invalidExportRejected:rejected,recovery:true,html};
