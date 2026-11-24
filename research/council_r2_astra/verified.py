from model import *
from probe import attack
N=1856
win=np.hanning(N)
def spectrum(x,j,n):
 return np.fft.rfft(x[np.clip(np.arange(j,j+n),0,len(x)-1)]*np.hanning(n),F)[:K]

from scipy.optimize import nnls
from functools import lru_cache
@lru_cache(None)
def bank():
 h=np.arange(1,15)
 # several plausible guitar envelopes inc weak bass fundamental, pluck-position comb
 env=np.array([h**-1.3,h**-.6, h**-.4*np.exp(-.5*((np.log2(h)-1.45)/1.1)**2), (h%2)*h**-.8, np.abs(np.sin(.20*np.pi*h))*h**-.9, np.r_[1,.08,.08,.23,.20,.05,.07,np.ones(7)*.025]])
 D=[]
 for f0 in fs:
  fr=f0*h; delta=freq[:,None]-fr
  # tapered Hann peak, allow increasing bandwidth with partial number
  kernel=np.exp(-.5*(delta/np.hypot(14,.008*fr))**2)
  D.extend((kernel@env.T).T)
 return np.array(D),len(env)
def fit(i,mode):
 x=sosfilt(butter(2,62,fs=48000,btype='highpass',output='sos'),np.fromfile(d/(i+'.f32'),np.float32))
 # Peak selection uses ten 128-sample hops of lookahead.
 hop=128; L=1024
 frames=np.lib.stride_tricks.sliding_window_view(x,L)[::hop]
 spec=np.log1p(abs(np.fft.rfft(frames*np.hanning(L)))[:,8:120]*40)
 val=np.r_[np.zeros(5),np.maximum(0,spec[5:]-maximum_filter1d(spec[:-5],3,axis=1)).sum(1)]
 pk=np.where((val[1:-1]>val[:-2]) & (val[1:-1]>=val[2:]) & (val[1:-1]>2.7))[0]+1
 times=[]
 for z in pk:
  if z+10>=len(val) or val[z]<max(val[max(0,z-10):z+11]):continue
  hist=val[max(0,z-80):max(1,z-3)]
  if val[z]<1.30*np.median(hist)+.8+.03*np.max(hist):continue
  times.append((z*hop+384)/48000)

 D0,ne=bank();D=np.insert(D0.reshape(len(mid),ne,K),ne,0.,axis=1).reshape(-1,K);ne+=1; out=[];last=-1; body=np.zeros(K);pending=[]
 barrier=0
 for t in times:
  if t-last<.085:continue
  N=1856
  j=round(t*48000);z=(j-384)//hop;k=j+192;b=j-256-N
  onset=attack(x,j)
  if onset<3.4:continue
  y=spectrum(x,k,N);pre=spectrum(x,b,N)
  attackamp=np.maximum(0,abs(y)-abs(pre))
  pp=find_peaks(attackamp)[0]
  if sum(attackamp[pp]>.045*max(attackamp))>=11:
   N=2048;k=j+256;b=j-256-N;y=spectrum(x,k,N);pre=spectrum(x,b,N)
  old=spectrum(x,b-256,N)
  w=2*np.pi*freq/48000;dw=np.angle(pre*old.conj()*np.exp(-1j*w*256))/256
  pred=pre*np.clip(abs(pre)/(abs(old)+1e-7),.93,1)**((k-b)/256)*np.exp(1j*(w+dw)*(k-b))
  yp=abs(y);bp=abs(pre)
  if mode.startswith('pow') and not mode.endswith('gate'): amp=np.maximum(0,yp**2-float(mode[3:])*bp**2)**.5
  else:amp=np.minimum(yp,abs(y-pred))*np.clip((yp+.01)/(bp+.01)-.8,.03,1)**.65
  if mode=='nobody':body.fill(0)
  if mode in ("pow1gate","pow07gate"):
   beta=1. if mode=="pow1gate" else .7
   amp=np.maximum(0,yp**2-beta*bp**2)**.5*np.clip((yp+.01)/(bp+.01)-.8,.03,1)**.65
  while pending and pending[0][0]+pending[0][4]<=k+N:
   idx,v,early,back,prevN=pending.pop(0);late=abs(spectrum(x,idx,prevN)); mask=np.clip(1-2*late/(v+.005),0,1)*np.clip(v/(v.max()*.14+.005),0,1);body=.78*body+.22*mask
   # self-label after 150 ms using a 4096-sample sustain FFT ending at idx+2048
   jj=idx+prevN-4096
   late=abs(np.fft.rfft(np.hanning(4096)*x[np.clip(np.arange(jj,jj+4096),0,len(x)-1)],F)[:K])
   a=np.maximum(0,late-1.2*back)
   pk=find_peaks(a)[0]; pk=pk[(a[pk]>max(.025,.017*a.max())) & (freq[pk]>70)]
   if len(pk)>1:
    f=freq[pk];hh=np.maximum(1,np.rint(f[None,:]/fs[:,None]))
    sim=np.exp(-.5*((f[None,:]-hh*fs[:,None])/np.hypot(3,.010*f))**2)*(hh<=15)
    ev=(a[pk]*np.clip(f/360,.25,3))**.75
    scores=(sim/np.sqrt(hh))@ev
    m=scores.argmax()
    if scores[m]>1.12*np.partition(scores,-2)[-2]:
     freqh=np.rint(freq/fs[m]); harm=np.exp(-.5*((freq-freqh*fs[m])/np.hypot(16,.012*freq))**2)*(freqh>=1)*(freqh<=15)
     spec=early*harm
     ix=m*ne+ne-1;D[ix]=.45*D[ix]+spec/(spec.max()+1e-8)

  # whiten by local spectral envelope with bounded dynamic range
  weight=np.maximum(0.045*max(amp),maximum_filter1d(amp,51)).clip(1e-9)**-.74 *np.exp(-2.5*body)
  if mode=="nobody":weight=np.maximum(0.045*max(amp),maximum_filter1d(amp,51)).clip(1e-9)**-.74
  weight[freq<65]=0
  V=D*weight
  norm=np.linalg.norm(V,axis=1)+1e-10
  V/=norm[:,None]
  target=amp*weight;r=target;chosen=[];initial=None
  for it in range(4):
   gain=V@r; gain[ne-1::ne]*=1.14
   for c in chosen:gain[c//ne*ne:c//ne*ne+ne]=0
   c=np.argmax(gain)
   if initial is None:initial=gain[c]
   if gain[c]<.33*initial:break
   inds=chosen+[c];cs=nnls(V[inds].T,target)[0]
   rnew=(r-max(0,V[c]@r)*V[c]) if mode=="greedy" else target-cs@V[inds]
   # assess existence from frequency-resolved, newly excited upper partials
   f0=fs[c//ne];pk=find_peaks(amp)[0];hh=np.rint(freq[pk]/f0)
   align=(hh>=1)&(hh<=14)&(np.abs(freq[pk]-hh*f0)<np.hypot(6,.015*freq[pk]))
   new=pk[align & (yp[pk]>1.25*bp[pk])]; strength=amp[new]*np.clip(freq[new]/420,.25,3)
   enough=sum(strength>.065)>=2 and max(strength,default=0)>.18
   # Require the winning template to explain a local increase in at least two harmonics.
   # A late ringing note can exhibit large phase error but small amplitude change.
   shape=D[c]; power=np.dot(shape,yp); back=np.dot(shape,bp)
   rel=power/(back+.02)
   gainfrac=(np.linalg.norm(r)**2-np.linalg.norm(rnew)**2)/np.linalg.norm(target)**2
   if 'diag' in mode:print(i,round(t,3),mid[c//ne],it,round(rel,2),round(gainfrac,2),round(float(max(strength,default=0)),2))
   if it:
    unique=np.ones(len(new),bool)
    for cc in chosen:
     pf=fs[cc//ne]; ll=np.rint(freq[new]/pf)
     unique &= (ll<1)|(abs(freq[new]-ll*pf)>np.hypot(13,.019*freq[new]))
    if sum((strength[unique]>.085*max(strength,default=.1)) & (freq[new][unique]>1.6*f0))<2:break
    if onset<12 and rel<2:break
   if rel<(1.05 if not it else 1.65) and onset<5.0:break
   if not enough or (np.linalg.norm(r)**2-np.linalg.norm(rnew)**2)<(.16 if it==0 else .085)*np.linalg.norm(target)**2:break
   chosen=inds;r=rnew
  if chosen:
   # Later stage is only consulted for candidates that have not passed the early test.
   def partial_support(size,start,prestart,m):
    def mags(at):
     a=x[np.clip(np.arange(at,at+size),0,len(x)-1)]
     return abs(np.fft.rfft(a*np.hanning(size),16384))
    if (size,start) not in cache:
     post=mags(start); base=mags(prestart)
     peak=find_peaks(post)[0]
     ff=peak*48000/16384
     cache[(size,start)]=ff,post[peak],base[peak]
    f,post,base=cache[(size,start)]
    hh=np.rint(f/fs[m]);align=np.exp(-.5*((f-hh*fs[m])/np.hypot(2800/size,.012*f))**2)*(hh>=1)*(hh<=14)
    e=np.maximum(0,post-base*1.05)*np.clip(f/450,.25,3)*align
    return e,hh,f
   cache={}; accepted=[]
   newbar=k+N
   for it,c in enumerate(chosen):
    m=c//ne
    def support(n,start,pre):
     e,h,f=partial_support(n,start,pre,m)
     for pm in accepted:
      ph=np.rint(f/fs[pm]); e*=((ph<1)|(abs(f-ph*fs[pm])>np.hypot(7,.014*f)))
     return sum(e),np.sum(e>.09),sum(e[h>=2]),max(e,default=0)
    E,hits,upper,mx=support(N,k,b)
    fast=hits>=2 and upper>.32 and E>.95 and onset>4.4 and (not it or (onset>12 and upper>2 and hits>=3))
    if fast:
     deadline=k+N
    else:
     q=j+640; newbar=q+3584
     # Local confirmation must precede the next distinct, stronger attack.
     past=val[z+12:min(len(val), (newbar-1024)//hop+1)]
     if len(past) and max(past)>1.35*val[z]:continue
     L,hits,u,mx=support(3584,q,j-256-3584)
     if (hits<2 or L<.68 or u<.20 or L<.30*E):continue
     deadline=q+3584
    out.append((t,mid[m],np.ceil(max(barrier,deadline)/256)*256/48000));accepted.append(m)
   barrier=max(barrier,newbar)
   if accepted:
    last=t;pending.append((j+7200,yp,amp,bp,N))
 return np.array(out).reshape(-1,3)
if __name__=='__main__':
 for mode in sys.argv[1].split(','):
  for i in sys.argv[2]:
   o=fit(i,mode);np.savetxt(d/(i+'.verified'+mode),o,fmt='%.5f')
   if i.isdigit():
    gt=np.loadtxt(d/(i+'.gt'));print(mode,i,score(o,gt),score(o,gt,.025)[0])
   else:
    lo,hi=(10,28) if i=='A' else (2,7.5);seg=o[(o[:,0]>=lo)&(o[:,0]<hi)];print(mode,i,len(o),len(seg),sum(np.isin(seg[:,1],[57,62,66])),len(np.unique(o[:,0])))
