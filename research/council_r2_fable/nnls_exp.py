# Q2 experiment: NNLS decomposition  |X_post| ~= beta*|X_pre| + sum_p a_p*T_p + sum_b c_b*B_b   (amplitude domain)
from v5 import *
from scipy.optimize import nnls
K0=int(70/BINHZ); K1=int(2600/BINHZ); KS=np.arange(K0,K1)
def lobe(f,W,width=1.0):
    # Hann main-lobe magnitude (approx. Gaussian) centred at f, on bins KS
    sig=0.72*SR/W/BINHZ*width      # bins
    return np.exp(-0.5*((KS-f/BINHZ)/sig)**2)
_T={}
def templates(W):
    if W in _T: return _T[W]
    cols=[];meta=[]
    for m in range(MINM,MAXM+1):
        f0=MF[m-MINM]
        for p in (0.5,1.5):                      # bright / warm harmonic envelopes
            t=np.zeros(len(KS))
            for h in range(1,13):
                if h*f0>2550: break
                t+=lobe(h*f0,W)/h**p
            cols.append(t/np.linalg.norm(t)); meta.append(m)
    _T[W]=(np.array(cols).T,meta); return _T[W]
def track_nnls(x,noise,W=2048,shift=864,body=(),thr=0.5,use_pre=True):
    y=hpf(x); on=superflux_onsets(y,noise=noise); out=[]
    T,meta=templates(W)
    for (t0,det,st) in on:
        a0=t0+shift
        if a0+W>len(y): break
        post=np.abs(cspec(y,a0,W)); pre=np.abs(cspec(y,t0-256-W,W))
        gdb=10*math.log10((np.maximum(0,post**2-pre**2)[LOB:HIB+1]).sum()/((pre**2)[LOB:HIB+1].sum()+1e-12)+1e-9)
        if gdb<-10: continue
        cols=[T]
        extra=[]
        if use_pre: extra.append(pre[KS]/ (np.linalg.norm(pre[KS])+1e-12))
        for fb in body: extra.append(lobe(fb,W,1.6)/np.linalg.norm(lobe(fb,W,1.6)))
        A=np.column_stack([T]+extra) if extra else T
        act,_=nnls(A,post[KS],maxiter=2000)
        pa=np.zeros(MAXM+1)
        for a,m in zip(act[:len(meta)],meta): pa[m]+=a
        mx=pa.max()
        if mx<=0: continue
        commit=max(det,int(math.ceil((a0+W)/256.0))*256)
        for m in np.argsort(-pa)[:3]:
            if pa[m]>=thr*mx and pa[m]>0: out.append((commit/SR,t0/SR,int(m)))
    return out
if __name__=='__main__':
    for lab,kw in [("NNLS late 2048@864, pre-atom, no body atoms",dict()),
                   ("NNLS late 2048@864, pre-atom + body atoms(98,187)",dict(body=(98.0,187.0))),
                   ("NNLS early 2048@144, pre-atom + body atoms",dict(shift=144,body=(98.0,187.0))),
                   ("NNLS late, NO pre-atom (post only) + body",dict(use_pre=False,body=(98.0,187.0))),
                   ("NNLS late, pre+body, thr=0.8",dict(body=(98.0,187.0),thr=0.8))]:
        print(f"{lab:52s}",end=""); report(lambda x,nz: track_nnls(x,nz,**kw),compact=True)
