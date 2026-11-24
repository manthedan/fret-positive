# Q1: quantitative comparison of body-vs-string discriminators
from lib import *
from gtdata import *
from mkgt2 import env
def collect(name,gtl,targets,nf,T=0.024):
    """targets: fn(midi)->list of (label,freq). returns dict label-> list of (early_dB, late_dB)"""
    x=hpf(load(name)).astype(np.float64); on=superflux_onsets(x.astype(np.float32),noise=nf)
    cache={}; out={}
    for (s0,_,st) in on:
        t=s0/SR; g=[m for (tg,m) in gtl if abs(tg-t)<0.045]
        if not g: continue
        nxt=min([o[0] for o in on if o[0]>s0+2000]+[10**12])
        for lab,f in targets(g[0]):
            if f not in cache: cache[f]=env(x,f,T=T)
            e,H=cache[f]
            def lv(ms0,ms1):
                a=int((s0+ms0*48)/H); b=int((s0+ms1*48)/H); return 20*np.log10(e[a:b+1].mean()+1e-9)
            pre=lv(-40,-15); a=lv(8,16); b=lv(32,42); pk=lv(8,40)
            if pk-pre<6: continue                      # partial must actually be NEW at this onset
            late=lv(100,140) if nxt>s0+int(0.150*SR) else None
            out.setdefault(lab,[]).append((b-a, None if late is None else late-pk))
    return out
def auc(pos,neg):   # P(pos < neg): body should have LOWER (more negative) values than strings
    pos=np.array(pos); neg=np.array(neg)
    return np.mean([(p<n)+0.5*(p==n) for p in pos for n in neg])
body={};strg={}
def add(d,res):
    for k,v in res.items(): d.setdefault(k,[]).extend(v)
for name,g in [('solo',SOLO_GT),('memo',MEMO_GT)]:
    # body modes measured on D4/F#4 plucks only (A3's fundamental sits 33 Hz from T11)
    add(body,collect(name,g,lambda m: [('A0 ~98Hz',98.0),('T(1,1) ~187Hz',187.0)] if m in (62,66) else [('A0 ~98Hz',98.0)],0.003))
    add(strg,collect(name,g,lambda m: [('real treble string h1-h2',mf(m)*h) for h in (1,2)] if m in (62,66) else [('real treble string h1-h2',mf(m)*2)],0.003))
for name in ['2_gymno','4_dwd','1_melody','6_astra']:
    g=gt(name)
    add(strg,collect(name,g,lambda m: [('bass string (<=E3) h1',mf(m))] if m<=52 else [],0.008))
    add(strg,collect(name,g,lambda m: [('bass string (<=E3) h2-h4',mf(m)*h) for h in (2,3,4)] if m<=52 else [],0.008))
print(f"{'class':28s} {'n':>4s} | decay inside commit window (32-42ms vs 8-16ms) dB p10/med/p90 | delayed decay (100-140ms vs 8-40ms) dB p10/med/p90")
allb_e=[];allb_l=[];alls_e=[];alls_l=[]
for d,isb in ((body,True),(strg,False)):
    for k,v in d.items():
        e=[a for a,b in v]; l=[b for a,b in v if b is not None]
        (allb_e if isb else alls_e).extend(e); (allb_l if isb else alls_l).extend(l)
        q=lambda z: "/".join(f"{p:+.1f}" for p in np.percentile(z,[10,50,90])) if len(z) else "n/a"
        print(f"{k:28s} {len(v):4d} | {q(e):>30s} | {q(l):>26s} (n={len(l)})")
print(f"AUC body-vs-string: in-window decay {auc(allb_e,alls_e):.2f} ; delayed decay {auc(allb_l,alls_l):.2f}")
for thr in (-3,-4,-5,-6):
    print(f"  delayed-decay threshold {thr} dB: body flagged {np.mean(np.array(allb_l)<=thr)*100:.0f}% | string partials wrongly flagged {np.mean(np.array(alls_l)<=thr)*100:.0f}%")
for thr in (-2,-3,-4):
    print(f"  in-window decay threshold {thr} dB: body flagged {np.mean(np.array(allb_e)<=thr)*100:.0f}% | string partials wrongly flagged {np.mean(np.array(alls_e)<=thr)*100:.0f}%")
