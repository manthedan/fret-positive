import numpy as np, soundfile as sf, os
from scipy.signal import lfilter
SR=48000
# Synthetic fixture dir (*.f32 + *.gt.csv); memo.wav lives in its parent.
FX=os.environ.get('COUNCIL_FX_DIR', os.path.join(os.path.dirname(os.path.abspath(__file__)), 'fx'))
SP=os.path.dirname(FX)
REAL={
 'solo':os.path.expanduser('~/Documents/LiveJamSessions/solo_20261124_001256/mic_dry.wav'),
 'memo':SP+'/memo.wav',
 'jam2206':os.path.expanduser('~/Documents/LiveJamSessions/jam_20261123_220611/mic_dry.wav'),
 'jam2230':os.path.expanduser('~/Documents/LiveJamSessions/jam_20261123_223004/mic_dry.wav'),
}
NAMES=["C","C#","D","Eb","E","F","F#","G","Ab","A","Bb","B"]
def nn(m): return f"{NAMES[m%12]}{m//12-1}"
def mf(m): return 440.0*2**((m-69)/12)
def load(name):
    if name in REAL:
        x,sr=sf.read(REAL[name],dtype='float32')
        if x.ndim>1: x=x.mean(1)
        assert sr==SR,sr
        return x
    return np.fromfile(f'{FX}/{name}.f32',dtype=np.float32)
def gt(name):
    a=np.loadtxt(f'{FX}/{name}.gt.csv',delimiter=',')
    return [(r[0],int(r[2])) for r in a]
def hpf(x,fc=62.0):
    w=2*np.pi*fc/SR; c=np.cos(w); al=np.sin(w)/np.sqrt(2); a0=1+al
    b=[(1+c)/2/a0,-(1+c)/a0,(1+c)/2/a0]; a=[1,-2*c/a0,(1-al)/a0]
    return lfilter(b,a,x).astype(np.float32)
def superflux_onsets(x,noise=0.008,ret_odf=False,min_ioi=0.055,hm=0.14):
    """Faithful port of the Swift onset detector. Returns list of (t0Sample, detectedAtSample, strength)."""
    H=256;N=1024;mu=3
    hann=0.5*(1-np.cos(2*np.pi*np.arange(N)/N))
    nh=len(x)//H
    lo=max(1,int(np.floor(70/(SR/N)))); hi=min(N//2-1,int(np.ceil(6000/(SR/N))))
    logs=[];odf=[];out=[];last=-100000
    minIOI=int(round(min_ioi*SR))
    for i in range(nh):
        tot=(i+1)*H
        hop=x[i*H:tot]; rms=np.sqrt(np.mean(hop**2)+1e-12)
        if tot<N: continue
        mag=np.abs(np.fft.rfft(x[tot-N:tot]*hann))*(1.0/N)  # zrip 2x * 2/N * 0.5 -> matches? vDSP zrip = 2*DFT; *2/N => 4/N*|DFT|/... keep approx
        mag=mag*4.0
        L=np.log1p(2000*mag); logs.append(L)
        v=0.0
        if len(logs)>mu:
            P=logs[-1-mu]
            pm=np.maximum(np.maximum(P[lo-1:hi],P[lo:hi+1]),P[lo+1:hi+2])
            d=L[lo:hi+1]-pm; v=float(d[d>0].sum())
        odf.append(v)
        n=len(odf)
        qf=max(noise*0.70,0.0022)
        if n>=5 and rms>=qf:
            vc=odf[-2];vp=odf[-3];vn=odf[-1]
            if vc>vp and vc>=vn:
                hist=odf[max(0,n-2-min(40,n-2)-1+1-1):n-3] if False else odf[max(0,(n-2)-1-min(40,min(64,n)-2)):(n-2)-1]
                # Swift: histLen=min(40,odfCount-2); values at idxC-2-j, j=0..histLen-1  => odf[n-4-j]
                hl=min(40,min(64,n)-2)
                hist=[odf[n-4-j] for j in range(hl) if n-4-j>=0]
                # (swift ring would read zeros/garbage for negative idx; ignore)
                hs=sorted(hist+[0.0]*(hl-len(hist)))
                med=hs[hl//2] if hl>0 else 0; hmax=max(hs) if hs else 0
                thr=med*1.55+0.45+max(0,(noise-0.008)*35)+hm*hmax
                if vc>thr:
                    ce=tot-H
                    if ce-last>=minIOI:
                        last=ce
                        t0=max(0,ce-int(round(0.012*SR)))
                        out.append((t0,tot,min(1.0,max(0.22,vc/max(thr*2.4,3.5)))))
    if ret_odf: return out,np.array(odf)
    return out
