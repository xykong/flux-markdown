const channel = new MessageChannel();
const yieldTask = () => new Promise(resolve => {channel.port1.onmessage = resolve; channel.port2.postMessage(null);});
for(let i=0;i<100&&typeof window.renderMarkdown!=='function';i++)await new Promise(r=>setTimeout(r,20));
const root=document.getElementById('markdown-preview');
const phaseSnapshot=extra=>{const h1=root.querySelector('h1');return Object.assign({nodes:document.querySelectorAll('*').length,math:root.querySelectorAll('mjx-container,.katex').length,stages:document.querySelectorAll('[data-math-measurement]').length,heading:h1?h1.textContent.trim():''},extra||{});};
const report=(phase,extra)=>console.warn('MEMPHASE '+phase+' '+JSON.stringify(phaseSnapshot(extra)));
const assertCleared=phase=>{const snap=phaseSnapshot();const cleared=snap.heading==='Cleared'&&snap.math===0&&snap.stages===0;snap.cleared=cleared;console.warn('MEMPHASE '+phase+' '+JSON.stringify(snap));if(!cleared)throw Error('Document not cleared at '+phase+': '+JSON.stringify(snap));};
await window.renderMarkdown('# Baseline');report('baseline');await new Promise(r=>setTimeout(r,2000));
const text=Array.from({length:1000},(_,i)=>'$$\n\\frac{x_'+i+'^2+1}{\\sqrt{1+x_'+i+'}}\n$$').join('\n\n');
for(let cycle=0;cycle<1;cycle++) {
 for(let i=0;i<10;i++) {await window.renderMarkdown(text,{context:'quicklook',showCopyButtons:false,showLineNumbers:false});await window.waitForExportReady();if(root.querySelectorAll('mjx-container,.katex').length!==1000)throw Error('Lost math');await yieldTask();}
 report('loaded-'+cycle);await window.renderMarkdown('# Cleared',{showCopyButtons:false,showLineNumbers:false});assertCleared('cleared-'+cycle);
 await new Promise(r=>setTimeout(r,60000));assertCleared('idle-'+cycle);
}
channel.port1.close();channel.port2.close();return {done:true};
