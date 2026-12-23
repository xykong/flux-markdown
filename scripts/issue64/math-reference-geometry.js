for(let i=0;i<150&&typeof window.renderMarkdown!=='function';i++)await new Promise(r=>setTimeout(r,20));
const results=[];
for(const context of ['app','quicklook','finder']) {
 const spacer=Array(35).fill('Spacer paragraph.').join('\n\n');
 await window.renderMarkdown(String.raw`\(\eqref{target}\)`+'\n\n'+spacer+'\n\n'+String.raw`\[a^2+b^2=c^2\tag{1}\label{target}\]`+'\n\n'+spacer,{context,showCopyButtons:false});
 const root=document.getElementById('markdown-preview')||document.body;
 const link=root.querySelector('a.math-reference-link');
 if(!link)throw new Error(JSON.stringify({context,reason:'missing-reference-link'}));
 // B22-54 & B22-55: Independently locate the Pythagorean equation from assistive MathML/data-latex,
 // require a unique fragment ID strictly inside THAT equation (never the reference itself or a neighbor),
 // verify the equation starts off-screen below the viewport, and verify clicking brings IT into view!
 const pythagoreanContainers=[...root.querySelectorAll('mjx-container')].filter(node=>{
  const math=node.querySelector('mjx-assistive-mml math');
  if(!math)return false;
  const latex=(math.getAttribute('data-latex')||'').replace(/\s+/g,'');
  const text=(math.textContent||'').replace(/\s+/g,'');
  return latex.includes('a^2+b^2=c^2')||(text.includes('a2+b2=c2')&&text.includes('(1)'));
 });
 if(pythagoreanContainers.length!==1)throw new Error(JSON.stringify({context,reason:'expected-unique-pythagorean-equation',count:pythagoreanContainers.length}));
 const eqContainer=pythagoreanContainers[0];
 const eqWrapper=eqContainer.closest('.flux-math-source');
 const formula=(eqWrapper && eqWrapper.querySelectorAll('mjx-container').length===1)?eqWrapper:eqContainer;
 const refHref=link.getAttribute('href')||'';
 if(!refHref.startsWith('#')||refHref.length<=1)throw new Error(JSON.stringify({context,reason:'missing-fragment-href',refHref}));
 const refTargetId=decodeURIComponent(refHref.slice(1));
 const refTargets=[...document.querySelectorAll('[id]')].filter(el=>el.id===refTargetId);
 if(refTargets.length!==1)throw new Error(JSON.stringify({context,reason:'non-unique-target-id',refTargetId,count:refTargets.length}));
 const target=refTargets[0];
 const targetNearestContainer=target.closest('mjx-container');
 if(target===root||target===link||link.contains(target)||target.contains(link)||(targetNearestContainer&&targetNearestContainer!==eqContainer)||!(target===formula||target===eqContainer||formula.contains(target))){
  throw new Error(JSON.stringify({context,reason:'target-not-in-pythagorean-equation',refTargetId}));
 }
 const initialTop=formula.getBoundingClientRect().top;
 if(!Number.isFinite(initialTop)||initialTop<=innerHeight){
  throw new Error(JSON.stringify({context,reason:'equation-not-initially-offscreen',initialTop,viewportHeight:innerHeight}));
 }
 link.click();
 let stable=0,previous=Infinity;
 const lastTops=[];
 const until=performance.now()+3000;
 while(stable<5&&performance.now()<until){
  await new Promise(r=>setTimeout(r,30));
  const top=formula.getBoundingClientRect().top;
  lastTops.push(top);
  if(lastTops.length>8)lastTops.shift();
  stable=Number.isFinite(top)&&Math.abs(previous-top)<.5?stable+1:0;
  previous=top;
 }
 if(stable<5)throw new Error(JSON.stringify({context,reason:'unstable-geometry-timeout',stable,lastTops}));
 const rect=formula.getBoundingClientRect();
 const controls=document.getElementById('reading-controls');
 const clearance=controls&&getComputedStyle(controls).display!=='none'?controls.getBoundingClientRect().bottom:0;
 if(!Number.isFinite(rect.top)||!Number.isFinite(rect.bottom)||!Number.isFinite(rect.width)||!Number.isFinite(rect.height)||rect.width<=0||rect.height<=0)
  throw new Error(JSON.stringify({context,reason:'non-positive-or-non-finite-geometry',top:rect.top,bottom:rect.bottom,width:rect.width,height:rect.height}));
 if(rect.top<clearance || rect.bottom>innerHeight)throw new Error(JSON.stringify({context,reason:'out-of-viewport',top:rect.top,bottom:rect.bottom,clearance,height:innerHeight}));
 results.push({context,initialTop,top:rect.top,bottom:rect.bottom,width:rect.width,height:rect.height,stable,toolbarBottom:clearance,viewportHeight:innerHeight});
}
return {cases:results};
