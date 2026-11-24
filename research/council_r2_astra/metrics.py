from model import *
from scipy.signal import find_peaks
import subprocess
def calc(o,g,tol=.05):
 u=set();lat=[];bad=[]
 for t,m,c in o:
  adj=[(abs(t-s),j) for j,(s,n) in enumerate(g) if n==m and j not in u and abs(t-s)<=tol]
  if adj:
   _,j=min(adj);u.add(j);lat.append((c-g[j,0])*1000)
  else:bad.append((round(t,3),int(m)))
 lat=sorted(lat)
 return (len(u),len(o)-len(u),len(g)-len(u),round(200*len(u)/(len(o)+len(g)),1),round(lat[len(lat)//2],1),round(lat[int(.9*len(lat))],1),bad)
def ref():
 lines=subprocess.check_output([sys.executable,str(d/'audit.py')],text=True).splitlines()
 return {i:np.array([(float(w[1]),float(w[2])) for l in lines if (w:=l.split())[0]==i and float(w[1])<(26.3 if i=='A' else 7.3)]) for i in 'AB'}
if __name__=='__main__':
 gt=ref()
 for i in '123456AB':
  g=gt[i] if i in gt else np.loadtxt(d/(i+'.gt'));lo,hi=(10,28) if i=='A' else (2,7.5) if i=='B' else (0,60)
  for mode in sys.argv[1:]:
   o=np.loadtxt(d/(i+'.'+mode)); print(i,mode,calc(o[(o[:,0]>=lo)&(o[:,0]<hi)],g[(g[:,0]>=lo)&(g[:,0]<hi)]))
   if i=='A':print('pre',calc(o[o[:,0]<10],g[g[:,0]<10]))
