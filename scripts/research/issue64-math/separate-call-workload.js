for(let i=0;i<100&&typeof window.renderMarkdown!=='function';i++)await new Promise(r=>setTimeout(r,20));
const root=document.getElementById('markdown-preview')||document.body;
if(invocation===0||invocation>=31){
  await window.renderMarkdown('# Plain',{showCopyButtons:false});
  const h1=root.querySelector('h1');
  const heading=h1?h1.textContent.trim():'';
  const math=document.querySelectorAll('mjx-container,.katex').length;
  const stages=document.querySelectorAll('[data-math-measurement]').length;
  if(heading!=='Plain'||math!==0||stages!==0){
    throw new Error('Plain render verification failed at invocation '+invocation+': heading='+JSON.stringify(heading)+' math='+math+' stages='+stages);
  }
  return {kind:'plain',invocation,heading,math,stages};
}
const text=Array.from({length:1000},(_,i)=>'\\[\\frac{x_'+i+'^2+1}{\\sqrt{1+x_'+i+'}}\\]').join('\n\n');
await window.renderMarkdown(text,{context:'quicklook',showCopyButtons:false,showLineNumbers:false});await window.waitForExportReady();
const count=document.querySelectorAll('mjx-container').length;if(count!==1000)throw new Error('Lost math');return {kind:'math',invocation,count};
