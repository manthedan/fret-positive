# Council R2 prototype v5
from proto import *
import sys
class Cfg:
    stages=((2048,144),(2048,864),(3072,960))   # (window, postShift)
    guard=256
    gate_db=-10.0
    use_map=True; use_own=True; use_replk=True; use_gate=True; use_lone=True; use_ring=True; use_thump=False; use_defer=True
    late=4096; body_decay_db=-5.0
    plain_min_hz=190.0
    early_score=0.30; early_ratio=1.40; need_ratio=1.25
    map_flat=110.0; map_zero=220.0; map_disc=0.97
    thump_min=0.10; thump_gate=3.0
    dup_ms=90.0
    maxNotes=4
    ton_min=8.0
    smooth=True; smooth_keep=0.30; rem1=0.36; rem2=0.15
    weak_gate=-6.0; weak_score=0.45
    extra_score=0.25
    odf_hm=0.14
    beta=1.0; resid='power'; cplx_sp=1024; fuse_theta=0.7
    replk_gate=-4.0
    min_ioi=0.055
    cold_wait=True
def cents(a,b): return 1200*math.log2(a/b)
class BodyMap:
    """Online map of damped (low-Q) body modes. A mode is CONFIRMED only after >=2 decay-verified observations
       that came from plucks of >=2 different pitches (a body mode is common to every string; a string partial is not)."""
    def __init__(s,cfg): s.modes=[]; s.cfg=cfg; s.nver=0     # mode = [freq, count, lastVer, set(midis)]
    def conf(s,m,n=2): return m[1]>=n and len(m[3])>=2
    def mature(s): return s.nver>=3
    def strong(s): return any(s.conf(m,3) for m in s.modes)
    def w(s,f):
        best=0.0
        for m in s.modes:
            if not s.conf(m): continue
            c=abs(cents(f,m[0]))
            g=1.0 if c<=s.cfg.map_flat else max(0.0,(s.cfg.map_zero-c)/(s.cfg.map_zero-s.cfg.map_flat))
            if g>best: best=g
        return best
    def masked(s,f,W):
        hz=1.6*SR/W
        return any(abs(f-m[0])<hz for m in s.modes if s.conf(m))
    def suspect(s,f,W):
        # near ANY candidate mode (confirmed or not): cannot be trusted as a lone unique fundamental
        hz=1.6*SR/W
        return any(m[1]>0 and (abs(f-m[0])<hz or abs(cents(f,m[0]))<s.cfg.map_zero) for m in s.modes)
    def observe(s,f,is_body,midi):
        for md in s.modes:
            if abs(cents(f,md[0]))<120:
                if is_body: md[0]+=(f-md[0])*0.25; md[1]=min(8,md[1]+1); md[2]=s.nver; md[3].add(midi)
                else: md[1]=max(0,md[1]-0.5)
                return
        if is_body: s.modes.append([f,1,s.nver,{midi}])
    def end_job(s):
        s.nver+=1
        s.modes=[m for m in s.modes if s.conf(m) or (m[1]>0 and s.nver-m[2]<=6)]

def identify5(peaks,W,cfg,bmap,active,preamp,tonality,last=False,ctx=None):
    centF=2**(34/1200)-1; winScale=2048.0/W
    wb=[bmap.w(f) if cfg.use_map else 0.0 for f,a in peaks]
    rem=[(f,a*(1-cfg.map_disc*w),w,False) for (f,a),w in zip(peaks,wb)]
    mature=cfg.use_map and bmap.mature()
    results=[]; tot0=0; flags={}
    for it in range(cfg.maxNotes):
        if not rem: break
        tot=sum(a for f,a,w,sh in rem)
        if it==0: tot0=tot
        if tot<=1e-9: break
        if it>0 and tot<(cfg.rem1 if it==1 else cfg.rem2)*tot0: break
        maxRem=max(a for f,a,w,sh in rem)
        best=0;second=0;bestM=-1;bestInfo=None;bestFound=None
        for m in range(MINM,MAXM+1):
            f0=MF[m-MINM]; H=min(12,int(4800.0/f0))
            if H<2: continue
            found=[0.0]*H; fbody=[0.0]*H; fsh=[True]*H; expl=0.0
            for fp,a,w,sh in rem:
                h=int(round(fp/f0))
                if h<1 or h>H: continue
                sig=max(h*f0*centF,3.8*winScale); df=(fp-h*f0)/sig
                if abs(df)>3.5: continue
                ag=a*math.exp(-0.5*df*df); expl+=ag
                if ag>found[h-1]: found[h-1]=ag; fbody[h-1]=w; fsh[h-1]=sh
            ref=max(found)
            if ref<=1e-12: continue
            if it>0 and cfg.smooth:
                # chord member must own an UNSHARED low partial (its fundamental or 2nd harmonic)
                if not ((found[0]>0.14*ref and not fsh[0]) or (H>=2 and found[1]>0.14*ref and not fsh[1])): continue
            # ---- ownership: unique NEW partials w.r.t. simpler hypotheses d*f0 ----
            pen=1.0; ownsNew=True
            if cfg.use_own:
                sf=sum(found)
                for d in (2,3,5):
                    if H<d: continue
                    nU=0; shared=0.0; h1ok=False
                    for hi in range(H):
                        if (hi+1)%d==0: shared+=found[hi]
                        elif found[hi]>0.10*ref and fbody[hi]<0.5:
                            nU+=1
                            if hi==0 and found[0]>=0.5*ref and mature and not bmap.suspect(f0,W): h1ok=True
                    if d in (2,3) and nU<1: ownsNew=False
                    if shared>0.30*sf and nU<2 and not h1ok: pen=0.25; break
            # ---- ring support: a RINGING voice that owns new unique partials may count its already-sounding
            #      low partials as present (they are invisible in the differential spectrum) ----
            ring=[False]*H
            if cfg.use_ring and it==0 and m in active and ownsNew and pen==1.0:
                for hi in range(min(H,4)):
                    if found[hi]<=0.07*ref and preamp((hi+1)*f0)>=0.25*ref: ring[hi]=True
            Hp=min(H,10); hit=0;hit6=0;whs=0;ws=0
            for hi in range(Hp):
                wh=1/math.sqrt(hi+1)
                if hi==0 and f0<140: wh*=0.30
                ws+=wh
                if found[hi]>0.07*ref or ring[hi]:
                    whs+=wh;hit+=1
                    if hi<6: hit6+=1
            explRatio=expl/tot
            has24=(H>=2 and found[1]>=0.07*found[0]) or (H>=4 and found[3]>=0.08*found[0])
            warm=(it==0 and hit>=2 and found[0]>=0.60*maxRem and has24 and explRatio>=0.34)
            lowAnch=(found[0]>0.14*ref) or (H>=2 and found[1]>0.14*ref) or ring[0]
            ok=(hit6>=min(3,Hp)) or (hit>=3 and lowAnch) or warm or (it==0 and hit>=2 and lowAnch and explRatio>=0.50)
            if not ok: continue
            pres=whs/max(ws,1e-9)
            if warm and pres<0.62: pres=0.62+pres*0.30
            sc=explRatio*pres**1.2*pen
            if sc>best: second=best;best=sc;bestM=m;bestInfo=(explRatio,pres,hit6,pen);bestFound=found
            elif sc>second: second=sc
        strum=False
        if bestM>=0:
            bestE,bestP,bestH,_=bestInfo
            strum=(tonality>=7 and bestM<=76 and len(peaks)>=12 and bestH>=4 and bestP>=0.65 and bestE>=0.18)
        if bestM<0 or not(best>=(0.22 if it==0 else cfg.extra_score) or strum):
            if it==0:
                r=fallback5(rem,W,cfg,bmap,active,preamp,tonality,ctx)
                if r: results.append(r)
            break
        ratio=best/(second+1e-9)
        if it>0 and ratio<1.08 and not strum: break
        if any(r[0]==bestM or abs(r[0]-bestM)==12 for r in results): break
        results.append((bestM,min(1.0,best*1.25),ratio,'comb'))
        f0=MF[bestM-MINM]; tolF=6.2*winScale
        if not cfg.smooth:
            rem=[(fp,a,w,sh) for fp,a,w,sh in rem if abs(fp-max(1,int(round(fp/f0)))*f0)>max(0.03*fp,tolF)]
        else:
            # Klapuri-style spectral-smoothness subtraction: remove only what the smooth harmonic envelope of the
            # detected note predicts; a partial that sticks out (shared with another string) leaves a residual.
            nr=[]; Hb=len(bestFound)
            for fp,a,w,sh in rem:
                h=max(1,int(round(fp/f0)))
                if abs(fp-h*f0)>max(0.03*fp,tolF): nr.append((fp,a,w,sh)); continue
                if h==1 or h>Hb: continue
                nb=[bestFound[j] for j in (h-2,h) if 0<=j<Hb and bestFound[j]>0]
                sm=min(a,sum(nb)/len(nb)) if len(nb)==2 else a
                r=a-sm
                if r>=cfg.smooth_keep*a: nr.append((fp,r,w,True))
            rem=nr
    # masked sub-octave ambiguity -> ask for a later (longer / more decayed) window
    defer=False
    if cfg.use_defer and results and not last:
        m=results[0][0]
        for sub in (m-12,m-19):
            if sub in active and sub>=MINM and bmap.masked(MF[sub-MINM],W): defer=True
    return results,defer

def fallback5(rem,W,cfg,bmap,active,preamp,tonality,ctx=None):
    tot=sum(a for f,a,w,sh in rem)
    if tot<=1e-9: return None
    mx=max(a for f,a,w,sh in rem)
    plucked=ctx is None or ctx.get('thump',0)>=cfg.thump_min or ctx.get('gdb',0)>=cfg.replk_gate
    if cfg.use_replk and active and plucked:
        best=None
        for m in active:
            f0=MF[m-MINM]; e=0.0; n=0
            for fp,a,w,sh in rem:
                h=int(round(fp/f0))
                if h<1 or h>12: continue
                if abs(cents(fp,h*f0))<=30 and a>=0.10*mx: e+=a; n+=1
            ring=max(preamp(f0),preamp(2*f0))
            if n>=1 and e>=0.50*tot and ring>=0.125*mx:
                if best is None or e>best[1]: best=(m,e)
        if best: return (best[0],0.30,1.5,'replk')
    if cfg.use_lone and tonality>=14:
        cand=[(f,a) for f,a,w,sh in rem if cfg.plain_min_hz<=f<=680]
        if cand:
            f,a=max(cand,key=lambda p:p[1])
            if a>=0.72*sum(a2 for f2,a2,w2,s2 in rem if f2>=cfg.plain_min_hz) and a>=0.5*mx:
                mF=69+12*math.log2(f/440); m=int(round(mF))
                if MINM<=m<=76 and abs(mF-m)*100<=32: return (m,0.35,1.5,'lone')
    return None

def track5(x,noise=0.008,cfg=Cfg,ret_dbg=False):
    y=hpf(x); on=superflux_onsets(y,noise=noise,min_ioi=0.0,hm=cfg.odf_hm); out=[]; dbg=[]
    lastOn=-10**9; lastValid=True; valid_on=[]; minIOI=int(round(cfg.min_ioi*SR))
    bmap=BodyMap(cfg); voices={}; pend=[]; lastc={}
    nst=len(cfg.stages)
    for oi,(t0,det,st) in enumerate(on):
        info=dict(t=t0/SR,st=st,stages=[]); final=None
        if t0-lastOn<minIOI and lastValid: continue
        lastOn=t0; lastValid=True
        for si,(W,shift) in enumerate(cfg.stages):
            a0=t0+shift; a1=a0+W
            if a1>len(y): break
            commit=max(det,int(math.ceil(a1/256.0))*256)
            for job in [j for j in pend if j['done']<=commit]:
                pend.remove(job)
                if any(job['a0']<tv<job['a0']+cfg.late+job['W']//2 for tv in valid_on): continue   # a new pluck landed inside the late window
                Wl=job['W']; L=np.abs(cspec(y,job['a0']+cfg.late,Wl))
                def at(S,f):
                    k=int(round(f/BINHZ)); return S[max(1,k-2):k+3].max()
                own=20*math.log10((at(L,job['f0'])+1e-12)/(job['own']+1e-12))
                if own>=-9.0:
                    for f,a in job['sub']:
                        dec=20*math.log10((at(L,f)+1e-12)/(a+1e-12))
                        rel=dec-min(0.0,own)
                        if dec<=cfg.body_decay_db or rel<=cfg.body_decay_db: bmap.observe(f,True,job['midi'])
                        elif dec>-2.5: bmap.observe(f,False,job['midi'])
                    bmap.end_job()
                info.setdefault('jobs',[]).append((round(job['f0']),round(own,1)))
            Xpost=cspec(y,a0,W); Xpre=cspec(y,t0-cfg.guard-W,W)
            post=np.abs(Xpost)**2; pre=np.abs(Xpre)**2
            d=np.sqrt(np.maximum(0,post-cfg.beta*pre)); sl=slice(LOB,HIB+1)
            if cfg.resid!='power':
                # complex-domain spectral prediction: phase-vocoder extrapolation of the pre window to the post window
                sp=cfg.cplx_sp; p0=t0-cfg.guard-W; Xp2=cspec(y,p0-sp,W)
                k=np.arange(len(Xpre)); expd=2*np.pi*k*sp/NF
                dphi=expd+np.angle(np.exp(1j*(np.angle(Xpre*np.conj(Xp2))-expd)))
                ampr=np.minimum(1.0,np.abs(Xpre)/(np.abs(Xp2)+1e-12)); hops=(a0-p0)/sp
                R=np.abs(Xpost-Xpre*np.exp(1j*dphi*hops)*ampr**hops)
                if cfg.resid=='cplx': d=R
                else:   # 'fuse': trust the complex residual only where prediction clearly fails on a ringing bin
                    use=(R>=cfg.fuse_theta*np.abs(Xpre))&(np.abs(Xpre)**2>=0.5*post)
                    d=np.where(use,np.maximum(d,R),d)
            mx=d[sl].max(); ton=mx/max(d[sl].mean(),1e-9)
            gdb=10*math.log10((np.maximum(0,post-pre)[sl]).sum()/(pre[sl].sum()+1e-12)+1e-9)
            pk,_=peaks_from(d) if ton>=cfg.ton_min else ([],0)
            if si==0:
                # onset-level validity (decided ONCE, at the first stage)
                info['gdb']=gdb
                valid=(not cfg.use_gate) or gdb>=cfg.gate_db
                if valid and cfg.use_map and bmap.strong() and pk:
                    # pluck-impulse evidence: share of new peak amplitude sitting on confirmed body modes
                    share=sum(a*bmap.w(f) for f,a in pk)/max(1e-12,sum(a for f,a in pk))
                    info['thump']=share
                    if cfg.use_thump and share<cfg.thump_min and gdb<cfg.thump_gate: valid=False
                if not valid: info['rej']=True; lastValid=False; break
            ms=[]; defer=False
            if pk:
                preA=np.sqrt(pre)
                def preamp(f):
                    k=int(round(f/BINHZ)); return float(preA[max(1,k-2):k+3].max()) if k<len(preA)-3 else 0.0
                act={m for m,s0 in voices.items() if t0-s0<2.5*SR}
                ms,defer=identify5(pk,W,cfg,bmap,act,preamp,ton,last=(si==nst-1),ctx=info)
            info['stages'].append(dict(si=si,gdb=gdb,ton=ton,ms=ms,defer=defer,pk=sorted(pk,key=lambda p:-p[1])[:8]))
            if ms and info.get('gdb',0)<cfg.weak_gate and info.get('thump',0)<cfg.thump_min and ms[0][1]<cfg.weak_score: ms=[]
            last=(si==nst-1)
            if si==0:
                ok=bool(ms) and not defer and all(m[3]=='comb' for m in ms) and ms[0][1]>=cfg.early_score and ms[0][2]>=cfg.early_ratio and (bmap.mature() or not (cfg.cold_wait and cfg.use_map))
            else:
                ok=bool(ms) and not defer and all(m[2]>=cfg.need_ratio or len(ms)>=2 for m in ms)
            if ok or last:
                final=(commit,ms,si,Xpost,pk,mx,a0,W); break
        info['modes']=[(round(m[0],1),m[1],len(m[3])) for m in bmap.modes]
        if final:
            commit,ms,si,Xpost,pk,mx,a0,W=final
            info['final']=(si,ms)
            if cfg.use_map and len(ms)==1 and ms[0][3] in('comb','lone'):
                f0=MF[ms[0][0]-MINM]
                done=a0+cfg.late+W; A=np.abs(Xpost)
                def atp(f):
                    k=int(round(f/BINHZ)); return float(A[max(1,k-2):k+3].max())
                sub=[(f,atp(f)) for f,a in pk if f<0.92*f0 and a>=0.20*mx and f<600]
                if done<=len(y):
                    hb=max(range(1,7),key=lambda h: atp(h*f0))
                    pend.append(dict(done=done,a0=a0,W=W,f0=hb*f0,own=atp(hb*f0),sub=sub,midi=ms[0][0]))
            if ms: valid_on.append(t0)
            for m in ms:
                if m[0] in lastc and (t0-lastc[m[0]])<cfg.dup_ms*SR/1000: continue
                out.append((commit/SR,t0/SR,m[0])); voices[m[0]]=t0; lastc[m[0]]=t0
        dbg.append(info)
    return (out,dbg) if ret_dbg else out
def mkcfg(args):
    class C(Cfg): pass
    for a in args:
        k,v=a.split('=',1); setattr(C,k,eval(v))
    return C
if __name__=='__main__':
    C=mkcfg(sys.argv[1:]); report(lambda x,nz: track5(x,nz,C))
