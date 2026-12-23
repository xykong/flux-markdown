const fs=require('node:fs'),vm=require('node:vm'),assert=require('node:assert/strict');
const script=fs.readFileSync(__dirname+'/redirect.js','utf8');
function runRedirect(code,search){
 const calls=[];
 vm.runInNewContext(code,{URLSearchParams,location:{search,replace:v=>calls.push(v)}});
 return calls;
}
for(const [search,expected] of [
 ['?u=1001',['https://t.xykong.cc/p/1001']],
 ['?u=9999',[]],
 ['?u=1001&u=1001',[]],
 ['?u=https://evil.test',[]],
 ['?u=1001&next=https://evil.test',['https://t.xykong.cc/p/1001']],
]) {
 assert.deepEqual(runRedirect(script,search),expected,`unexpected replace() calls for ${search}`);
}
// B20-27: Negative controls proving the harness distinguishes no call from a null call or duplicate call!
assert.throws(
 ()=>assert.deepEqual(runRedirect('location.replace(null);','?u=9999'),[]),
 assert.AssertionError,
 'Harness must reject location.replace(null) on unrecognized identifier'
);
assert.throws(
 ()=>assert.deepEqual(runRedirect("location.replace('https://t.xykong.cc/p/1001');location.replace('https://t.xykong.cc/p/1001');",'?u=1001'),['https://t.xykong.cc/p/1001']),
 assert.AssertionError,
 'Harness must reject duplicate location.replace calls'
);
console.log('PASS: fixed numeric mapping, unknown/duplicate rejection, no open redirect, exact call-list verification');
