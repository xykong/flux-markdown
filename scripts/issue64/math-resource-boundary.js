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
    // B28-43: Verify the single rendered following formula actually represents `x=1` (using
    // assistive MathML/data-latex/rendered text) AND select the `# After` heading explicitly
    // (`h1, h2, h3`, never matching the inline formula's enclosing `<p>` first!).
    const formulaNode=followingFormulas[0];
    const assistiveMath=typeof formulaNode?.querySelector==='function'
        ? formulaNode.querySelector('mjx-assistive-mml math')
        : null;
    const formulaLatex=String(
        assistiveMath?.getAttribute?.('data-latex')
        || formulaNode?.getAttribute?.('data-latex')
        || ''
    ).replace(/\s+/g,'');
    const formulaText=String(
        assistiveMath?.textContent
        ?? formulaNode?.textContent
        ?? ''
    ).replace(/\s+/g,'');
    assert(
        formulaLatex==='x=1' || formulaText==='x=1',
        `Following formula did not render expected x=1 (latex=${formulaLatex}, text=${formulaText})`
    );
    const headingNode=typeof root.querySelector==='function' ? root.querySelector('h1, h2, h3') : null;
    assert(
        headingNode && String(headingNode.textContent || '').trim()==='After',
        'Following content After was lost'
    );
    if (typeof errorNodes[0]?.compareDocumentPosition==='function' && typeof formulaNode?.compareDocumentPosition==='function') {
        assert((errorNodes[0].compareDocumentPosition(formulaNode) & 4) !== 0, 'Following formula did not follow MathML error node');
        assert((formulaNode.compareDocumentPosition(headingNode) & 4) !== 0, 'Following heading After did not follow x=1 formula');
    }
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
const recoveryRoot=document.getElementById('markdown-preview')||document.body;
assert(!document.querySelector('.math-error'),'Next document did not recover');
// B29-21: Require one newly rendered recovery formula whose assistive MathML / data-latex / text
// matches `y=2` so clearing the preview without rendering `$y=2$` can never pass recovery!
const recoveryFormulas=recoveryRoot.querySelectorAll('mjx-container');
assert(recoveryFormulas.length===1,`Recovery document did not render expected single formula (count=${recoveryFormulas.length})`);
const recoveryNode=recoveryFormulas[0];
const recoveryAssistive=typeof recoveryNode?.querySelector==='function'
    ? recoveryNode.querySelector('mjx-assistive-mml math')
    : null;
const recoveryLatex=String(
    recoveryAssistive?.getAttribute?.('data-latex')
    || recoveryNode?.getAttribute?.('data-latex')
    || ''
).replace(/\s+/g,'');
const recoveryText=String(
    recoveryAssistive?.textContent
    ?? recoveryNode?.textContent
    ?? ''
).replace(/\s+/g,'');
assert(
    recoveryLatex==='y=2' || recoveryText==='y=2',
    `Recovery document did not render expected y=2 (latex=${recoveryLatex}, text=${recoveryText})`
);
return {cases,recovered:true,recoveryFormulaRendered:true,recoveryFormulaText:recoveryLatex||recoveryText};
