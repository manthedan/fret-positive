from p import *
from scipy.signal import find_peaks
from scipy.ndimage import gaussian_filter1d,maximum_filter1d
from collections import Counter
F=8192; N=2048; hz=48000/F; K=int(4900/hz); freq=np.arange(K)*hz
mid=np.arange(40,85); fs=440*2**((mid-69)/12)
win=np.hanning(N)
def spectrum(x,j):
 a=x[np.clip(np.arange(j,j+N),0,len(x)-1)]
 return np.fft.rfft(win*a,F)[:K]
def analyze(i,mode):
 x=sosfilt(butter(2,62,fs=48000,btype='highpass',output='sos'),np.fromfile(d/(i+'.f32'),np.float32))
 times=np.unique(np.r_[np.loadtxt(d/(i+'.pulse')),np.loadtxt(d/(i+'.lo'))]); times=times-256/48000-.012
 out=[]; body=np.zeros(K); pending=[]; last=-1; details=[]
 for t in times:
  j=round(t*48000); k=j+192; b=j-256-N
  y=spectrum(x,k); pre=spectrum(x,b); old=spectrum(x,b-256)
  # IF from hop, expected bin advance removed
  w=2*np.pi*freq/48000; dw=np.angle(pre*old.conj()*np.exp(-1j*w*256))/256
  pred=pre*np.clip(abs(pre)/(abs(old)+1e-7),.93,1)**((k-b)/256)*np.exp(1j*(w+dw)*(k-b))
  if mode.startswith('pow'): amp=np.maximum(0,abs(y)**2-float(mode[3:])*abs(pre)**2)**.5
  else: amp=np.minimum(abs(y),abs(y-pred))
  while pending and pending[0][0]+N < k+N:
   later,at,attack=pending.pop(0); late=abs(spectrum(x,later))
   mask=np.minimum(1,attack/(attack.max()+1e-8)*4)*np.clip(1-2*late/(at+.001),0,1)
   body=.82*body+.18*maximum_filter1d(mask,3)
  # suppress ringing via new energy for complex predictor leakage
  if mode.startswith('cx') or mode=='nnls':
   amp*=np.clip((abs(y)+.005)/(abs(pre)+.005)-.75,.07,1)**.5
  amp*=np.exp(-3*body)
  pk=find_peaks(amp)[0]; pk=pk[(freq[pk]>70)&(amp[pk]>max(.008,amp.max()*.018))]
  f=(pk+.5*(amp[pk-1]-amp[pk+1])/(amp[pk-1]-2*amp[pk]+amp[pk+1]+1e-20))*hz
  a=amp[pk]
  # compress peaks mildly, promotes corroborating upper partials
  if len(a)<2:continue
  a=a**.68
  h=np.rint(f[None,:]/fs[:,None]).astype(int)
  g=np.exp(-.5*((f[None,:]-h*fs[:,None])/np.maximum(3.3,.012*f))**2)*(h>=1)*(h<=14)
  g*=np.maximum(1,h)**-.36
  r=a.copy(); notes=[]; strongest=0
  for it in range(4):
   scores=(g@r); hits=(g*r>max(a)*.052).sum(1)
   scores*=np.clip(.45+hits*.14,0,1)
   m=scores.argmax(); share=(g[m]@r)/max(a.sum(),1e-6)
   if it and (scores[m]<strongest*.28 or share<.091 or hits[m]<3):break
   if it==0:
    strongest=scores[m]
    if hits[m]<2 or share<.13 or max(amp)<.20:break
   if mode=='nnls' and it:
    mat=g[notes+[m]].T
    coeff=nnls(mat,r*0+a)[0]
    if coeff[-1]<.20*max(coeff):break
   notes.append(m); r*=1-np.clip(g[m]*np.maximum(1,h[m])**.36*1.6,0,1)
  if notes and t-last>.075:
   pending.append((j+int(.15*48000),abs(y),amp));last=t
   for m in notes:out.append((t,mid[m],np.ceil((k+N)/256)*256/48000))
  details.append((t,[int(mid[m]) for m in notes],max(amp),strongest))
 return np.array(out).reshape(-1,3),details
def score(o,gt,tol=.05):
 used=set(); lat=[]
 for t,m,c in o:
  choices=[(abs(t-s),j) for j,(s,n) in enumerate(gt) if n==m and j not in used and abs(t-s)<=tol]
  if choices:
   _,j=min(choices);used.add(j);lat.append(1000*(c-gt[j,0]))
 return round(200*len(lat)/(len(o)+len(gt)),1),len(lat),len(o),np.round(np.quantile(lat,[.5,.9],method='higher'),1) if lat else []
if __name__=='__main__':
 for mode in sys.argv[1].split(','):
  for i in sys.argv[2]:
   o,det=analyze(i,mode);np.savetxt(d/(i+'.'+mode),o,fmt='%.5f')
   if i.isdigit():
    gt=np.loadtxt(d/(i+'.gt'));print(mode,i,score(o,gt),score(o,gt,.025)[0])
   else:
    lo,hi=(10,28) if i=='A' else (2,7.5);seg=o[(o[:,0]>=lo)&(o[:,0]<hi)];print(mode,i,len(o),len(seg),sum(np.isin(seg[:,1],[57,62,66])),len(np.unique(o[:,0])))
