from metrics import *
from time import perf_counter
from verified import fit
gs=ref()
for i in 'AB24':
 x=np.fromfile(d/(i+'.f32'),np.float32);gt=gs.get(i)
 if gt is None:gt=np.loadtxt(d/(i+'.gt'))
 a={}
 for t,m in gt:
  if i=='A' and t<10 or i=='2' and m not in [40,43,50] or i=='4' and m not in [44,40,51,52]:continue
  fs0=440*2**((m-69)/12)
  f=np.fft.rfftfreq(16384,1/48000)
  y=[abs(np.fft.rfft(x[round((t+off)*48000):][:1536]*np.hanning(1536),16384)) for off in [.010,.027,.091]]
  for nm,f0 in ([('air',98),('plate',185),('string',fs0)] if i in 'AB' else [('bass_h1',fs0),('bass_h3',fs0*3)]):
   ix=abs(f-f0)<13;v=np.array([b[ix].max() for b in y]);a.setdefault(nm,[]).append(20*np.log10(v[1:]/(v[0]+1e-12)))
 for nm,vs in a.items():print(i,nm,len(vs),np.round(np.percentile(vs,[25,50,75],axis=0),1).tolist())
for i in 'ABCDEFG':
 o=np.loadtxt(d/(i+'.verifiedcx'));times,cts=np.unique(o[:,0],return_counts=True)
 t=perf_counter();fit(i,'cx');elapsed=perf_counter()-t;dur=(d/(i+'.f32')).stat().st_size/(48000*4)
 print(i,len(o),len(times),sum(cts>1),round(dur,2),round(elapsed*1000,1))
for i in 'AB':
 g=gs[i];o=np.loadtxt(d/('gate4'+i+'.base'));lo,hi=(10,28) if i=='A' else(2,7.5)
 print('base4',i,calc(o[(o[:,0]>=lo)&(o[:,0]<hi)],g[(g[:,0]>=lo)&(g[:,0]<hi)]))
