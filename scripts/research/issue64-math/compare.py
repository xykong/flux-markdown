import os,pathlib,subprocess,json,time,math
p=pathlib.Path(__file__).parent
EXPECTED_VIEWPORT=[960,900]
EXPECTED_ZOOM=1.0
EXPECTED_THEME='system'
probe_env=dict(os.environ,FLUX_MATH_PROBE_WIDTH=str(EXPECTED_VIEWPORT[0]),FLUX_MATH_PROBE_ZOOM='1',FLUX_MATH_PROBE_THEME=EXPECTED_THEME)
def verify_viewport_and_zoom(payload,label):
    vp=payload.get('viewport')
    zoom=payload.get('zoom')
    theme=payload.get('theme')
    if vp!=EXPECTED_VIEWPORT:
        raise SystemExit(f'Viewport mismatch in {label}: expected {EXPECTED_VIEWPORT!r}, got {vp!r}')
    if not isinstance(zoom,(int,float)) or abs(float(zoom)-EXPECTED_ZOOM)>1e-6:
        raise SystemExit(f'Zoom mismatch in {label}: expected {EXPECTED_ZOOM!r}, got {zoom!r}')
    if theme!=EXPECTED_THEME:
        raise SystemExit(f'Theme mismatch in {label}: expected {EXPECTED_THEME!r}, got {theme!r}')
out={'method':{'coldSamples':20,'warmup':5,'warmSamples':30,'viewport':EXPECTED_VIEWPORT,'zoom':EXPECTED_ZOOM,'theme':EXPECTED_THEME,'fontReadiness':'force layout, await font readiness, reflow and verify no loading fonts; no throttled setTimeout','coldMeaning':'new process and nonpersistent WebKit data store; OS disk cache not flushed'},'engines':{}}
for engine in ['svg','chtml']:
    cold=[]
    for i in range(20):
        t=time.monotonic();r=subprocess.run([str(p/'probe-traced'),f'flux-renderer://bundle/{engine}.html?cold=1',str(p),str(p/'compare.js'),str(p/'cases.json'),'25'],capture_output=True,text=True,check=True,timeout=30,env=probe_env)
        v=json.loads(r.stdout)
        verify_viewport_and_zoom(v,f'{engine} cold run {i}')
        if 'JS: CSP' in r.stderr:
            raise SystemExit(f'Unexpected CSP violation in {engine} cold run {i}')
        if not (v['sample']['assistiveCount']==13 and v['sample']['mathCount']==13 and v['sample']['errors']==1):
            raise SystemExit(f'Unexpected math sample counts in {engine} cold run {i}: {v["sample"]!r}')
        if any(f['status']=='loading' for f in v['sample']['fontStatus']):
            raise SystemExit(f'Fonts still loading in {engine} cold run {i}: {v["sample"]["fontStatus"]!r}')
        assets=[{'bytes':int(line.split(' ',2)[1]),'url':line.split(' ',2)[2]} for line in r.stderr.splitlines() if line.startswith('ASSET ')]
        cold.append({'startupMs':v['startupMs'],'firstMs':v['firstMs'],'processWallMs':round((time.monotonic()-t)*1000,3)})
    r=subprocess.run([str(p/'probe-traced'),f'flux-renderer://bundle/{engine}.html',str(p),str(p/'compare.js'),str(p/'cases.json'),'175'],capture_output=True,text=True,check=True,timeout=180,env=probe_env)
    if 'JS: CSP' in r.stderr:
        raise SystemExit(f'Unexpected CSP violation in {engine} warm run')
    v=json.loads(r.stdout)
    verify_viewport_and_zoom(v,f'{engine} warm run')
    out['engines'][engine]={'cold':cold,'firstRequestAssets':assets,'sample':v['sample'],'warm':v['measurements']}
    print(engine,'complete',flush=True)
(p/'design-comparison.json').write_text(json.dumps(out,indent=2)+'\n')
