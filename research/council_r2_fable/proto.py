# Causal Python prototype of PolyphonicGuitarTracker ID stage (onset detector = faithful port in lib.py).
from lib import *
from gtdata import *
import math
NF=16384; BINHZ=SR/NF; LOB=max(2,int(math.floor(70/BINHZ))); HIB=min(NF//2-2,int(math.ceil(5200/BINHZ)))
MINM=40; MAXM=84
MF=[mf(m) for m in range(MINM,MAXM+1)]
_hann={}
def hann(n):
    if n not in _hann: _hann[n]=(0.5*(1-np.cos(2*np.pi*np.arange(n)/n))).astype(np.float32)
    return _hann[n]
def cspec(x,start,W):
    """complex spectrum normalised so a unit sinusoid has |X|=0.5 (matches Swift power scaling)."""
    seg=np.zeros(W,dtype=np.float32)
    a=max(0,start); b=min(len(x),start+W)
    if b>a: seg[a-start:b-start]=x[a:b]
    w=hann(W)
    return np.fft.rfft(seg*w,NF)/max(w.sum(),1.0)
def peaks_from(amp,rel=0.055):
    a=amp[LOB:HIB+1]; mx=a.max()
    if mx<=1e-7: return [],mx
    thr=mx*rel
    k=np.arange(LOB+1,HIB-1)
    y1=amp[k]; y0=amp[k-1]; y2=amp[k+1]
    sel=(y1>thr)&(y1>y0)&(y1>=y2)
    k=k[sel]; y1=y1[sel]; y0=y0[sel]; y2=y2[sel]
    den=y0-2*y1+y2
    off=np.where(np.abs(den)>1e-12,0.5*(y0-y2)/np.where(np.abs(den)>1e-12,den,1),0.0)
    f=(k+np.clip(off,-0.5,0.5))*BINHZ
    return list(zip(f.tolist(),y1.tolist())),mx

# ---------- faithful port of the CURRENT Swift identifyFromDiffPeaks (for parity check) ----------
def identify_base(peaks,winLen,loMidi,maxNotes,tonality):
    remaining=list(peaks); results=[]; tot0=0
    centFactor=2**(34/1200)-1; winScale=2048.0/winLen
    for it in range(maxNotes):
        if not remaining: break
        tot=sum(a for f,a in remaining)
        if it==0: tot0=tot
        minRem=0.36 if it==1 else 0.25
        if it>0 and tot<minRem*tot0: break
        totAbove=sum(a for f,a in remaining if f>=205.0); totBody=tot-totAbove
        lo=max(MINM,loMidi)
        best=0;second=0;bestM=-1;bestE=0;bestP=0;bestH=0
        maxAbove=max([a for f,a in remaining if f>=205.0],default=0.0); maxRem=max(a for f,a in remaining)
        for m in range(lo,MAXM+1):
            f0=MF[m-MINM]; H=min(12,int(4800.0/f0))
            if H<2: continue
            found=[0.0]*H; expl=0;explA=0
            for fp,a in remaining:
                h=int(round(fp/f0))
                if h<1 or h>H: continue
                sig=max(h*f0*centFactor,3.8*winScale); df=(fp-h*f0)/sig
                if abs(df)>3.5: continue
                ag=a*math.exp(-0.5*df*df); expl+=ag
                if fp>=205.0: explA+=ag
                if ag>found[h-1]: found[h-1]=ag
            ref=max(1e-12,max(found)); Hp=min(H,10)
            hit=0;hit6=0;wh_=0;ws=0
            for hi in range(Hp):
                wh=1/math.sqrt(hi+1)
                if hi==0 and f0<140: wh*=0.30
                ws+=wh
                if found[hi]>0.07*ref:
                    wh_+=wh;hit+=1
                    if hi<6: hit6+=1
            effTot=(totAbove+0.18*totBody) if (f0>=205 and totAbove>0.15*tot) else tot
            explRatio=(explA if f0>=205 else expl)/max(effTot,1e-12)
            localMax=maxAbove if (f0>=205 and maxAbove>0) else maxRem
            has24=(H>=2 and found[1]>=0.07*found[0]) or (H>=4 and found[3]>=0.08*found[0])
            warm=(it==0 and hit>=2 and found[0]>=0.60*localMax and has24 and explRatio>=0.34)
            lowAnch=(found[0]>0.14*ref) or (H>=2 and found[1]>0.14*ref)
            ok=(hit6>=min(3,Hp)) or (hit>=3 and lowAnch) or warm or (it==0 and hit>=2 and lowAnch and explRatio>=0.50)
            if not ok: continue
            pres=wh_/max(ws,1e-9)
            if warm and pres<0.62: pres=0.62+pres*0.30
            g=lambda i:(found[i] if H>i else 0.0)
            uo=g(2)+g(4)+g(6); ue=g(1)+g(3)+g(5)
            subOct=(f0<205 and H>=2 and found[1]>=0.55*found[0] and ue>0.10*ref and uo<0.08*ue)
            m3=g(2)+g(5)+g(8)+g(11); nm3=g(3)+g(4)+g(6)+g(7)+g(9)
            sub12=(f0<120 and m3>0.08*ref and nm3<0.10*m3)
            lone=(f0<115 and H>=5 and (found[1]+found[3]+found[4])<0.15*found[0])
            pen=1.0
            if subOct: pen*=0.32
            if sub12: pen*=0.25
            if lone: pen*=0.35
            sc=explRatio*pres**1.2*pen
            if sc>best: second=best;best=sc;bestM=m;bestE=explRatio;bestP=pres;bestH=hit6
            elif sc>second: second=sc
        if bestM<0:
            if it==0 and tonality>=14 and totAbove>0:
                up=[(f,a) for f,a in remaining if 205<=f<=680]
                if up:
                    df_,da=max(up,key=lambda p:p[1])
                    if da>=0.72*totAbove:
                        mF=69+12*math.log2(df_/440); mm=int(round(mF))
                        if mm>=max(MINM,loMidi) and mm<=76 and abs(mF-mm)*100<=32: results.append((mm,0.35,1.5))
            break
        clean=best>=(0.22 if it==0 else 0.25)
        strum=(tonality>=7 and bestM<=76 and len(peaks)>=12 and bestH>=4 and bestP>=0.65 and bestE>=0.18)
        if not(clean or strum): break
        ratio=best/(second+1e-9)
        if it>0 and ratio<1.08 and not strum: break
        if any(r[0]==bestM or abs(r[0]-bestM)==12 for r in results): break
        results.append((bestM,min(1.0,best*1.25),ratio))
        f0=MF[bestM-MINM]; tolF=6.2*winScale
        remaining=[(fp,a) for fp,a in remaining if abs(fp-max(1,int(round(fp/f0)))*f0)>max(0.03*fp,tolF)]
    return results

def track_base(x,noise=0.008):
    """port of current Swift staged pipeline -> list of (commitSec,onsetSec,midi)"""
    y=hpf(x); on=superflux_onsets(y,noise=noise); out=[]
    stages=[(1024,57,1.50,192),(2048,40,1.25,864),(3072,40,0.0,960)]
    for (t0,det,st) in on:
        for si,(W,loM,need,shift) in enumerate(stages):
            a0=t0+shift; a1=a0+W
            if a1>len(y): break
            commit=max(det,int(math.ceil(a1/256.0))*256)
            post=np.abs(cspec(y,a0,W))**2; pre=np.abs(cspec(y,t0-256-W,W))**2
            d=np.sqrt(np.maximum(0,post-pre)); mx=d[LOB:HIB+1].max(); mean=d[LOB:HIB+1].mean()
            ton=mx/max(mean,1e-9)
            pk=peaks_from(d)[0] if ton>=5.0 else []
            hasBass=(si==0) and any(f<212 and a>=mx*0.14 for f,a in pk)
            ms=[] if (hasBass or not pk) else identify_base(pk,W,loM,4,ton)
            s0clean=(si!=0) or (len(ms)==1 and ms[0][1]>=0.42 and ms[0][2]>=need)
            ok=bool(ms) and s0clean and all(m[2]>=need or len(ms)>=2 for m in ms)
            if ok or si==2:
                for m in ms: out.append((commit/SR,t0/SR,m[0]))
                break
    return out

def score(preds,gtl,tol=0.050,opt=(),t0=-1,t1=1e9):
    preds=[p for p in preds if t0<=p[1]<=t1]; gtl=[g for g in gtl if t0<=g[0]<=t1]
    used=set(); tp=0; lats=[]; fps=[]
    for p in preds:
        best=None;bd=tol+1
        for gi,g in enumerate(gtl):
            if gi in used or g[1]!=p[2]: continue
            dt=abs(p[1]-g[0])
            if dt<=tol and dt<bd: bd=dt;best=gi
        if best is not None: used.add(best);tp+=1;lats.append((p[0]-gtl[best][0])*1000)
        elif any(o[1]==p[2] and abs(o[0]-p[1])<=tol for o in opt): pass   # optional (don't-care) note
        else: fps.append(p)
    npred=tp+len(fps); fn=len(gtl)-tp
    P=tp/npred if npred else 0; R=tp/len(gtl) if gtl else 0; F=2*P*R/(P+R) if P+R>0 else 0
    miss=[g for gi,g in enumerate(gtl) if gi not in used]
    return dict(F1=F*100,P=P*100,R=R*100,tp=tp,fp=len(fps),fn=fn,lats=sorted(lats),fps=fps,miss=miss)
SYN=['1_melody','2_gymno','3_triads','4_dwd','5_dwd_room','6_astra']
def report(trackfn,verbose=True,real_noise=0.003,syn_noise=0.008,names=None,compact=False):
    res={}; line=[]
    for n in (names or SYN):
        if n not in SYN: continue
        pr=trackfn(load(n),syn_noise); g=gt(n)
        s50=score(pr,g,0.050); s25=score(pr,g,0.025); L=s50['lats']
        med=L[len(L)//2] if L else 0; p90=L[min(len(L)-1,int(len(L)*0.9))] if L else 0
        res[n]=(s50,s25,med,p90); line.append(f"{s50['F1']:.0f}")
        if compact: continue
        print(f"{n:11s} F1@50={s50['F1']:5.1f} (P={s50['P']:5.1f} R={s50['R']:5.1f} TP={s50['tp']} FP={s50['fp']} FN={s50['fn']}) F1@25={s25['F1']:5.1f} lat med={med:.0f} p90={p90:.0f}")
        if verbose and (s50['fp'] or s50['fn']):
            print("      FP:"," ".join(f"{nn(p[2])}@{p[1]:.2f}" for p in s50['fps']),"| MISS:"," ".join(f"{nn(m)}@{t:.2f}" for t,m in s50['miss']))
    for n,g,opt,wins in [('solo',SOLO_GT,SOLO_OPT,[(0,10),(10,28.2)]),('memo',MEMO_GT,MEMO_OPT,[(2.0,7.5)])]:
        if names and n not in names: continue
        pr=trackfn(load(n),real_noise)
        for (a,b) in wins:
            s=score(pr,g,0.050,opt,a,b); L=s['lats']; med=L[len(L)//2] if L else 0; p90=L[min(len(L)-1,int(len(L)*0.9))] if L else 0
            line.append(f"{s['tp']}/{s['tp']+s['fn']}+{s['fp']}fp@{med:.0f}ms")
            if compact: continue
            print(f"{n:5s}[{a:g}-{b:g}s] recall {s['tp']}/{s['tp']+s['fn']}  false {s['fp']}  purity {s['P']:.1f}%  lat med={med:.0f} p90={p90:.0f}")
            if verbose and (s['fp'] or s['fn']):
                print("      FP:"," ".join(f"{nn(p[2])}@{p[1]:.2f}" for p in s['fps']),"| MISS:"," ".join(f"{nn(m)}@{t:.2f}" for t,m in s['miss']))
        res[n]=pr
    if compact: print("  mel/gym/tri/dwd/room/astra F1: "+"/".join(line[:6])+" | solo0-10 "+line[6]+" | solo10-28 "+line[7]+" | memo "+line[8])
    return res
if __name__=='__main__':
    report(track_base)
