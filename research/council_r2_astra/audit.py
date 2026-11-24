from model import *
from scipy.ndimage import median_filter
from scipy.signal import find_peaks
def audit(i):
 x=np.fromfile(d/(i+'.f32'),np.float32); hop=128; n=1024
 frames=np.lib.stride_tricks.sliding_window_view(x,n)[::hop]
 a=abs(np.fft.rfft(frames*np.hanning(n)));v=np.log1p(a[:,8:120]*40)
 flux=np.maximum(0,v[5:]-maximum_filter1d(v[:-5],3,axis=1)).sum(1)
 pk=find_peaks(flux,distance=42,prominence=1.4)[0]
 for z in pk:
  j=(z+5)*hop # frame start; nominal onset
  t=j/48000
  def fft(off):
   k=np.arange(4096)+j+off;return abs(np.fft.rfft(x[np.clip(k,0,len(x)-1)]*np.hanning(len(k)),16384))
  pre=fft(-4800); post=fft(2200)
  if i=='A' and not 0<t<28 or i=='B' and not 2<t<7.5:continue
  f0=440*2**((np.array([57,62,66])-69)/12)
  pos=np.rint(f0[:,None]*np.arange(1,11)*16384/48000).astype(int)
  e=np.maximum(0,post[pos]-pre[pos]*.98)
  cents=np.minimum(1,post[pos]/(.1+maximum_filter1d(post,9)[pos]))
  hs=np.sqrt(np.arange(1,11)); score=(e*hs*cents).sum(1)
  if score.max()>.9:
   print(i,round(t,3),[57,62,66][score.argmax()],np.round(score,1),round(float(flux[z]),1))
if __name__=='__main__':
 for i in 'AB':audit(i)
