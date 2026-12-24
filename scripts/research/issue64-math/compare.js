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
function collectUsedFontFamilies(container) {
  const used = new Set();
  for (const el of container.querySelectorAll('mjx-container, mjx-container *')) {
    if (el.closest('mjx-assistive-mml')) continue;
    const ff = getComputedStyle(el).fontFamily || '';
    for (const part of ff.split(',')) {
      const norm = normalizeFontFamily(part);
      if (norm) used.add(norm);
    }
  }
  return used;
}
function inspectFonts(container) {
  const usedFamilies = collectUsedFontFamilies(container);
  const faces = [...document.fonts];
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
  const fontCheck=inspectFonts(root);
  const elapsed=performance.now()-start;
  if(root.querySelectorAll('mjx-container').length!==items.length)throw new Error('Mathematical items were lost during benchmarking');
  if(root.querySelectorAll('mjx-assistive-mml math').length!==items.length)throw new Error('Assistive MathML was lost during benchmarking');
  const errors=root.querySelectorAll('[data-mml-node="merror"],mjx-merror').length;
  if(errors!==items.filter(item=>item.expect==='error').length)throw new Error('Unexpected math error count during benchmarking');
  return {elapsed,fontStatus:fontCheck.fontStatus,usedFontFamilies:fontCheck.usedFontFamilies};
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
