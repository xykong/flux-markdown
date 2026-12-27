await MathJax.startup.promise;
const startupMs=performance.now();
const cases=JSON.parse(source),root=document.getElementById('root'),engine=MathJax.config.startup.output;
function normalizeFontFamily(raw) {
  return String(raw || '').trim().replace(/^["']+|["']+$/g, '').toLowerCase();
}
function isExpectedMathFontFamily(normFamily) {
  if (!normFamily) return false;
  return /^(?:mjx|mathjax|katex|stix|newcm|computer\s*modern)/.test(normFamily)
    || /mjx|mathjax|newcm/.test(normFamily);
}
const GENERIC_FONT_FAMILIES = new Set([
  'serif', 'sans-serif', 'monospace', 'cursive', 'fantasy', 'system-ui',
  'ui-serif', 'ui-sans-serif', 'ui-monospace', 'ui-rounded', 'math', 'emoji', 'fangsong',
]);
function isVisibleRenderedElement(el, container) {
  // B28-58: Walk BOTH `el`, `container` itself, AND every rendered ancestor up to the document
  // root so opacity:0 / display:none / visibility:hidden on the benchmark root or its parent
  // never passes as visible math-font evidence!
  let cur = el;
  while (cur) {
    if (cur.nodeType !== undefined && cur.nodeType !== 1) break;
    const cs = getComputedStyle(cur);
    if (cs) {
      if (cs.display === 'none' || cs.visibility === 'hidden' || cs.visibility === 'collapse') return false;
      if (cs.opacity !== undefined && cs.opacity !== '' && parseFloat(cs.opacity) === 0) return false;
    }
    cur = cur.parentElement || null;
  }
  if (typeof el.getBoundingClientRect === 'function') {
    const rect = el.getBoundingClientRect();
    if (rect && rect.width === 0 && rect.height === 0) return false;
  }
  return true;
}
function hasRenderedDirectText(el) {
  if (Array.isArray(el.childNodes) || (el.childNodes && typeof el.childNodes[Symbol.iterator] === 'function')) {
    for (const node of el.childNodes) {
      if (node && node.nodeType === 3 && /\S/.test(String(node.nodeValue || ''))) {
        return true;
      }
    }
    return false;
  }
  // Minimal unit-test mock elements without childNodes may expose direct textContent on leaf nodes
  return !el.children?.length && /\S/.test(String(el.textContent || ''));
}
function hasGeneratedGlyphContent(pseudoStyle) {
  if (!pseudoStyle || typeof pseudoStyle.content !== 'string') return false;
  // R43 F-20: Verify the pseudo-element itself is actually visible before crediting generated glyphs!
  if (pseudoStyle.display === 'none' || pseudoStyle.visibility === 'hidden' || pseudoStyle.visibility === 'collapse') return false;
  if (pseudoStyle.opacity !== undefined && pseudoStyle.opacity !== '' && parseFloat(pseudoStyle.opacity) === 0) return false;
  const raw = pseudoStyle.content.trim();
  if (!raw || raw === 'none' || raw === 'normal' || raw === '""' || raw === "''") return false;
  const unquoted = raw.replace(/^["']|["']$/g, '');
  return /\S/.test(unquoted);
}
function selectPrimaryFamily(fontFamilyRaw, loadedSet, unloadedMathSet) {
  const parts = String(fontFamilyRaw || '').split(',').map(normalizeFontFamily).filter(Boolean);
  if (parts.length === 0) return null;
  // B28-57: NEVER skip past an earlier unverified local/system font family (e.g. `Helvetica, MJX-A`)
  // to credit a trailing fallback math font! Only skip an explicitly registered `unloaded` MathJax
  // spacer webfont (e.g. `MJXZERO` in `MJXZERO, MJXTEX`); any other leading family stays primary.
  for (const part of parts) {
    if (GENERIC_FONT_FAMILIES.has(part)) {
      return part;
    }
    if (loadedSet && loadedSet.has(part)) {
      return part;
    }
    if (unloadedMathSet && unloadedMathSet.has(part) && isExpectedMathFontFamily(part)) {
      continue;
    }
    return part;
  }
  return parts[0];
}
function collectUsedFontFamilies(container, loadedFamilySet, unloadedMathFamilySet) {
  // B26-27: Collect font evidence strictly from visible, glyph-bearing nodes (direct non-whitespace
  // text or non-empty generated ::before/::after glyph content), excluding hidden/empty elements
  // and distinguishing a selected face from trailing unreachable fallback names!
  const used = new Set();
  for (const el of container.querySelectorAll('mjx-container, mjx-container *')) {
    if (typeof el.closest === 'function' && el.closest('mjx-assistive-mml')) continue;
    if (!isVisibleRenderedElement(el, container)) continue;
    const cs = getComputedStyle(el);
    if (hasRenderedDirectText(el)) {
      const selected = selectPrimaryFamily(cs?.fontFamily, loadedFamilySet, unloadedMathFamilySet);
      if (selected) used.add(selected);
    }
    for (const pseudo of ['::before', '::after']) {
      let pcs = null;
      try {
        pcs = getComputedStyle(el, pseudo);
      } catch {
        pcs = null;
      }
      if (hasGeneratedGlyphContent(pcs)) {
        const selected = selectPrimaryFamily(pcs.fontFamily || cs?.fontFamily, loadedFamilySet, unloadedMathFamilySet);
        if (selected) used.add(selected);
      }
    }
  }
  return used;
}
function inspectFonts(container) {
  const faces = [...document.fonts];
  const loadedFaceFamilies = new Set(
    faces
      .filter(f => f && f.status === 'loaded')
      .map(f => normalizeFontFamily(f.family))
      .filter(Boolean)
  );
  const unloadedMathFaceFamilies = new Set(
    faces
      .filter(f => f && f.status === 'unloaded')
      .map(f => normalizeFontFamily(f.family))
      .filter(fam => fam && !loadedFaceFamilies.has(fam) && isExpectedMathFontFamily(fam))
  );
  const usedFamilies = collectUsedFontFamilies(container, loadedFaceFamilies, unloadedMathFaceFamilies);
  const validStatuses = new Set(['loaded', 'unloaded', 'loading', 'error']);
  const statusByFamily = new Map();
  const records = faces.map(f => {
    const status = typeof f.status === 'string' ? f.status : '';
    const normFamily = normalizeFontFamily(f.family);
    const used = usedFamilies.has(normFamily);
    if (!statusByFamily.has(normFamily)) statusByFamily.set(normFamily, []);
    statusByFamily.get(normFamily).push(status);
    return { family: String(f.family || ''), status, used };
  });
  for (const rec of records) {
    if (!validStatuses.has(rec.status)) {
      throw new Error(`Malformed FontFace status for ${rec.family}: ${rec.status}`);
    }
    if (rec.status === 'loading') {
      throw new Error(`Font loading did not settle for ${rec.family}`);
    }
    if (rec.status === 'error') {
      throw new Error(`Font failed to load: ${rec.family}`);
    }
  }
  for (const [normFamily, statuses] of statusByFamily.entries()) {
    if (usedFamilies.has(normFamily) && !statuses.includes('loaded')) {
      throw new Error(`Referenced font family did not load: ${normFamily}`);
    }
  }
  const usedFamilyList = [...usedFamilies].sort();
  if (engine === 'chtml') {
    // B24-37 & B25-39: CHTML comparison MUST verify at least one expected math font family
    // (e.g. MJX/MathJax/NewCM) is BOTH referenced in visible glyph runs AND loaded in document.fonts,
    // rejecting fallback-only font evidence!
    const usedMathFamilies = usedFamilyList.filter(isExpectedMathFontFamily);
    if (usedMathFamilies.length === 0) {
      throw new Error(`CHTML render referenced zero expected math font families (usedFamilies=${JSON.stringify(usedFamilyList)})`);
    }
    const loadedMathFamilies = new Set(
      records
        .filter(r => r.used && r.status === 'loaded')
        .map(r => normalizeFontFamily(r.family))
        .filter(isExpectedMathFontFamily)
    );
    if (loadedMathFamilies.size === 0) {
      throw new Error(`CHTML render loaded zero expected math font faces (usedMathFamilies=${JSON.stringify(usedMathFamilies)}, faces=${JSON.stringify(records)})`);
    }
    for (const fam of usedMathFamilies) {
      if (!loadedMathFamilies.has(fam)) {
        throw new Error(`Expected CHTML math font family did not load: ${fam}`);
      }
    }
  }
  return { fontStatus: records, usedFontFamilies: usedFamilyList };
}
async function render(items) {
  MathJax.typesetClear([root]); MathJax.texReset(); root.replaceChildren();
  for(const item of items){const el=document.createElement('section');el.id=item.id;if(item.kind==='mathml')el.innerHTML=item.tex;else el.textContent=(item.display?'\\[':'\\(')+item.tex+(item.display?'\\]':'\\)');root.append(el);}
  const start=performance.now();await MathJax.typesetPromise([root]); for(let pass=0;pass<6;pass++){root.getBoundingClientRect();await document.fonts.ready;root.getBoundingClientRect();if(![...document.fonts].some(f=>f.status==='loading'))break;}
  // R43 F-21: Freeze typesetting elapsed timestamp immediately after layout & font readiness
  // BEFORE evidence collection (`inspectFonts`) so DOM-depth inspection cost is never charged to typesetting!
  const elapsed=performance.now()-start;
  const inspectStart=performance.now();
  const fontCheck=inspectFonts(root);
  const inspectionMs=performance.now()-inspectStart;
  if(root.querySelectorAll('mjx-container').length!==items.length)throw new Error('Mathematical items were lost during benchmarking');
  if(root.querySelectorAll('mjx-assistive-mml math').length!==items.length)throw new Error('Assistive MathML was lost during benchmarking');
  const errors=root.querySelectorAll('[data-mml-node="merror"],mjx-merror').length;
  if(errors!==items.filter(item=>item.expect==='error').length)throw new Error('Unexpected math error count during benchmarking');
  return {elapsed,inspectionMs,fontStatus:fontCheck.fontStatus,usedFontFamilies:fontCheck.usedFontFamilies};
}
const firstRender=await render(cases);
const firstMs=firstRender.elapsed;
const sample={domBytes:new TextEncoder().encode(root.innerHTML).length,assistiveCount:root.querySelectorAll('mjx-assistive-mml math').length,mathCount:root.querySelectorAll('mjx-container').length,errors:root.querySelectorAll('[data-mml-node="merror"],mjx-merror').length,fontStatus:firstRender.fontStatus,usedFontFamilies:firstRender.usedFontFamilies,glyphUses:root.querySelectorAll('use').length,refs:[...root.querySelectorAll('a[data-mjx-href],a[href]')].map(a=>Object.fromEntries([...a.attributes].map(v=>[v.name,v.value])))};
const measurements={};
if(!location.search.includes('cold')) {
 for(const size of [13,100,1000]) {
  const items=size===13?cases:Array.from({length:size},(_,i)=>({id:'stress-'+i,tex:'\\frac{x_'+i+'^2+1}{\\sqrt{1+x_'+i+'}}',display:true}));
  for(let i=0;i<5;i++) await render(items);
  const samples=[];let lastFonts=[];let lastUsed=[];for(let i=0;i<30;i++){const r=await render(items);samples.push(r.elapsed);lastFonts=r.fontStatus;lastUsed=r.usedFontFamilies;}
  measurements[size]={samplesMs:samples,domBytes:new TextEncoder().encode(root.innerHTML).length,fontStatus:lastFonts,usedFontFamilies:lastUsed};
 }
}
return {engine,version:MathJax.version,viewport:[probeWidth,probeHeight],zoom:probeZoom,theme:probeTheme,startupMs,firstMs,sample,measurements,workerEnabled:MathJax.startup.document.options.enableSpeech,assistiveEnabled:MathJax.startup.document.options.enableAssistiveMml};
