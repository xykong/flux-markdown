const input = JSON.parse(source);
const assert = (ok, message) => { if (!ok) throw new Error(message); };
for (let i=0; i<150 && typeof window.renderMarkdown !== 'function'; i++) await new Promise(r=>setTimeout(r,20));
const root = document.getElementById('markdown-preview');
const wide = '$$\n' + Array.from({length:40},(_,i)=>'x_{'+i+'}').join('+') + '\n$$';
const results = [];
window.setFeedbackGeneration("issue64-layout");
// B17-24: Verify effective native zoom, frame width, and native appearance (including prefers-color-scheme)
// match the requested matrix row instead of silently repeating default settings!
assert(Math.abs(effectiveZoom - requestedZoom) < 0.001, `Effective zoom (${effectiveZoom}) disagrees with requested (${requestedZoom})`);
assert(Math.abs(effectiveWidth - requestedWidth) < 0.5, `Effective width (${effectiveWidth}) disagrees with requested (${requestedWidth})`);
assert(Math.abs(window.innerWidth * effectiveZoom - requestedWidth) <= 2.5, `CSS viewport innerWidth (${window.innerWidth}) * zoom (${effectiveZoom}) disagrees with requestedWidth (${requestedWidth})`);
const prefersDarkMedia = window.matchMedia('(prefers-color-scheme: dark)').matches;
const theme = requestedTheme === 'system' ? effectiveAppearance : requestedTheme;
if (requestedTheme !== 'system') {
    assert(effectiveAppearance === requestedTheme, `Native effectiveAppearance (${effectiveAppearance}) disagrees with requestedTheme (${requestedTheme})`);
    assert(prefersDarkMedia === (requestedTheme === 'dark'), `WebKit prefers-color-scheme (${prefersDarkMedia ? 'dark' : 'light'}) disagrees with requestedTheme (${requestedTheme})`);
}
for (const context of ['app','quicklook','finder']) for (const uiLanguage of ['en','ar']) {
    await window.renderMarkdown(input.valid + '\n\n' + wide, {context,uiLanguage,theme:'system',showCopyButtons:true});
    const expectedDirection = uiLanguage === 'ar' ? 'rtl' : 'ltr';
    root.setAttribute('dir', expectedDirection);
    await window.waitForExportReady();
    // B20-20: Assert and record the actual COMPUTED containing-block direction after rendering
    // and settling, not merely the reflected `root.dir` attribute!
    const computedDirection = getComputedStyle(root).direction;
    assert(
        computedDirection === expectedDirection,
        `Containing block computed direction (${computedDirection}) disagrees with expected ${expectedDirection} for uiLanguage=${uiLanguage}`
    );
    const background=getComputedStyle(root).backgroundColor;
    const rgb=background.match(/\d+/g).slice(0,3).map(Number);
    assert(theme==='dark' ? Math.max(...rgb)<100 : Math.min(...rgb)>200,'Native appearance and mathematical document colors disagree');
    const formulas = [...root.querySelectorAll('.flux-math-source')];
    assert(formulas.length===13 && root.querySelectorAll('mjx-container').length===13 && !root.querySelector('.math-error'), 'Mathematical layout lost output');
    assert(formulas.every(node=>getComputedStyle(node).direction==='ltr'), 'Math inherited RTL ordering');
    assert(document.documentElement.scrollWidth <= window.innerWidth+1, 'Mathematics causes whole-page horizontal overflow: '+JSON.stringify({width:innerWidth,scroll:document.documentElement.scrollWidth,uiLanguage,theme,zoom:probeZoom}));
    const last=formulas[formulas.length-1];
    const scrolling=[last,...last.querySelectorAll('mjx-container')].filter(node=>node.scrollWidth>node.clientWidth+1 && ['auto','scroll'].includes(getComputedStyle(node).overflowX));
    assert(scrolling.length>0,'Wide formula has no local scrolling surface');
    assert(scrolling.every(node=>node.tabIndex===0),'Wide display scroll surface is not keyboard reachable');
    const link=root.querySelector('a.math-reference-link');
    assert(link && link.getAttribute('aria-label')==='(1)', 'Numbered reference lost (1) label');
    const pythagoreanContainers=[...root.querySelectorAll('mjx-container')].filter(node=>{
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
    assert(pythagoreanContainers.length===1,'Expected unique Pythagorean equation container');
    const eqContainer=pythagoreanContainers[0];
    const rawHost=eqContainer.closest('.flux-math-source');
    const pythagoreanHost=(rawHost && rawHost.querySelectorAll('mjx-container').length===1)?rawHost:eqContainer;
    const refHref=link.getAttribute('href')||'';
    assert(refHref.startsWith('#')&&refHref.length>1,'Numbered reference missing fragment href');
    const refTargetId=decodeURIComponent(refHref.slice(1));
    const refTargets=[...document.querySelectorAll('[id]')].filter(el=>el.id===refTargetId);
    assert(refTargets.length===1,'Numbered reference target ID must be unique');
    const refTarget=refTargets[0];
    const targetNearestContainer=refTarget.closest('mjx-container');
    assert(refTarget!==root&&refTarget!==link&&!link.contains(refTarget)&&(!targetNearestContainer||targetNearestContainer===eqContainer)&&(refTarget===pythagoreanHost||refTarget===eqContainer||pythagoreanHost.contains(refTarget)),'Numbered reference points outside Pythagorean equation');
    for(const formula of formulas) {
        const svg=formula.querySelector('svg');
        const rect=svg.getBoundingClientRect();
        assert(rect.width>0 && rect.height>0,'Invisible mathematical output');
        assert(getComputedStyle(svg).color===getComputedStyle(svg.closest('a') || root).color,'Formula color does not follow document appearance');
    }
    const firstWidth=formulas[0].querySelector('svg').getBoundingClientRect().width;
    const buttons=[...root.querySelectorAll('.block-copy-tools > button')];
    assert(buttons.length===(context==='finder'?0:13),'Incorrect mathematical copy controls for '+context);
    for(const button of buttons){button.focus();const rect=button.getBoundingClientRect();assert(rect.width>=20 && rect.left>=-1 && rect.right<=innerWidth+1,'Copy action escaped the viewport');}
    results.push({
        context,
        viewportPoints: innerWidth * effectiveZoom,
        width: innerWidth,
        requestedWidth,
        effectiveWidth,
        requestedZoom,
        effectiveZoom,
        requestedTheme: theme,
        effectiveAppearance,
        prefersDarkMedia,
        uiLanguage,
        theme,
        zoom: effectiveZoom,
        formulas: 13,
        localScroll: true,
        referenceValid: true,
        copyControls: buttons.length,
        firstFormulaWidth: firstWidth,
        documentDirection: computedDirection,
        computedDirection,
    });
}
return {cases:results};
