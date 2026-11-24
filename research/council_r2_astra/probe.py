from model import *
def attack(x,j):
 def energy(j):
  f=abs(np.fft.rfft(x[np.clip(np.arange(j,j+768),0,len(x)-1)]*np.hanning(768)))[6:96];return f
 past=np.array([energy(j-s) for s in [3072,2304,1536,1024]]).mean(0)
 new=np.array([energy(j+s) for s in [-512,-256,0,256,512,768]])
 rise=new.max(0)
 return sum(np.log1p(rise/(.018+past))*(rise>1.65*past))/(1+sum(np.log1p(past/.018))*.035)
if __name__=='__main__':
 for i in sys.argv[1]:
  gt=np.loadtxt(d/(i+'.gt')) if i.isdigit() else np.array([[100,0]])
  x=np.fromfile(d/(i+'.f32'),np.float32)
  times=np.unique(np.r_[np.loadtxt(d/(i+'.mid')),np.loadtxt(d/(i+'.lo')),np.loadtxt(d/(i+'.pulse'))])-.0173333
  print(i,[(round(float(t),2),round(attack(x,round(t*48000)),1),int(np.min(abs(t-gt[:,0]))<.05)) for t in times if i.isdigit() or (10<t<13 or 19.5<t<19.7 or 2<t<4)])
