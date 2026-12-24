const assert=(ok,message)=>{if(!ok)throw new Error(message);};
const resourceURL=JSON.parse(source).mathResourceURL || 'issue64-forbidden-math-glyph.svg';
for(let i=0;i<150&&typeof window.renderMarkdown!=='function';i++)await new Promise(r=>setTimeout(r,20));
window.setFeedbackGeneration('math-resource-boundary');
function extractErrorSourceText(errorNode) {
    if (!errorNode) return '';
    if (typeof errorNode.cloneNode === 'function') {
        const clone = errorNode.cloneNode(true);
        if (typeof clone.querySelectorAll === 'function') {
            for (const ctrl of clone.querySelectorAll('.error-feedback-controls')) {
                if (typeof ctrl.remove === 'function') ctrl.remove();
            }
        }
        return String(clone.textContent || '').trim();
    }
    if (errorNode.childNodes && typeof errorNode.childNodes[Symbol.iterator] === 'function') {
        let acc = '';
        for (const child of errorNode.childNodes) {
            if (child && child.classList && typeof child.classList.contains === 'function' && child.classList.contains('error-feedback-controls')) {
                continue;
            }
            acc += String(child?.textContent ?? child?.nodeValue ?? '');
        }
        return acc.trim();
    }
    return String(errorNode.textContent || '').trim();
}
const cases=[];
for(const entry of [
    {id:'mglyph', body:'<mglyph src="issue64-forbidden-math-glyph.svg" width="10px" height="10px"/>'},
    {id:'svg-image', body:'<mtext><svg xmlns="http://www.w3.org/2000/svg"><image href="issue64-forbidden-math-glyph.svg" width="10" height="10"/></svg></mtext>'},
    {id:'html-image', body:'<mtext><img src="issue64-forbidden-math-glyph.svg" alt="glyph"/></mtext>'},
]) {
    const markup=entry.body.split('issue64-forbidden-math-glyph.svg').join(resourceURL);
    const expectedMathML='<math xmlns="http://www.w3.org/1998/Math/MathML">'+markup+'</math>';
    await window.renderMarkdown(expectedMathML+'\n\n$x=1$\n\n# After',{context:'app',uiLanguage:'en'});
    const root=document.getElementById('markdown-preview');
    await new Promise(resolve=>setTimeout(resolve,100));
    const errorNodes=root.querySelectorAll('.math-error');
    assert(errorNodes.length===1,'Resource-bearing MathML appeared successful');
    assert(!root.querySelector('mglyph,svg image,img'),'Resource node survived inside rendered DOM');
    const followingFormulas=root.querySelectorAll('mjx-container');
    assert(followingFormulas.length===1,'Following formula failed to render');
    const followingText=String(followingFormulas[0]?.textContent || root.textContent || '');
    const headingNode=typeof root.querySelector==='function' ? root.querySelector('h1, h2, h3, p') : null;
    const afterPresent=headingNode ? String(headingNode.textContent || '').includes('After') : String(root.textContent || '').includes('After');
    assert(afterPresent,'Following content After was lost');
    const unsupported=root.querySelector('.math-resource-unsupported');
    const inspectButton=root.querySelector('.error-feedback-controls [data-feedback-action="inspect"]');
    assert(unsupported && unsupported.getAttribute('data-math-failure')==='unsupported-resource','Mathematical image error lacks unsupported-resource classification');
    // B26-26: Read the actual source-bearing error element and compare its decoded text strictly
    // against THIS case's exact original MathML (with substituted resourceURL)!
    const observedSource=extractErrorSourceText(unsupported);
    const sourcePreserved=(observedSource===expectedMathML);
    assert(sourcePreserved,`Original MathML source lost or mismatched for ${entry.id}: expected ${expectedMathML}, got ${observedSource}`);
    assert(inspectButton && inspectButton.getAttribute('aria-haspopup')==='dialog','Mathematical image error lacks contextual feedback inspect trigger');
    let rejected=false;try{await window.waitForExportReady();}catch{rejected=true;}
    assert(rejected,'Incomplete mathematics allowed export');
    cases.push({caseId:entry.id,sourcePreserved,observedSource,followingFormulaRendered:true,exportRejected:true,feedbackTriggerPresent:true});
}
await window.renderMarkdown('$y=2$',{context:'app',uiLanguage:'en'});await window.waitForExportReady();
assert(!document.querySelector('.math-error'),'Next document did not recover');
return {cases,recovered:true};
