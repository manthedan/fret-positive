from pathlib import Path
import numpy as np
from scipy.signal import sosfilt,butter
from scipy.linalg import hankel,svd,eigvals
from scipy.optimize import nnls
import sys
d=Path(__file__).parent
sr=6000; n=256; k=80
def poles(x):
    H=np.lib.stride_tricks.sliding_window_view(x,k+1).T
    v,U=np.linalg.eigh(H@H.T); rank=np.clip(sum(v>v[-1]*.00035),2,32); U=U[:,-rank:]
    z=eigvals(np.linalg.lstsq(U[:-1],U[1:],rcond=None)[0]); z=z[(np.angle(z)>2*np.pi*64/sr)&(np.angle(z)<np.pi*.94)&(abs(z)>.94)&(abs(z)<1.025)]
    if len(z)==0:return np.zeros((0,4))
    Z=z**np.arange(n)[:,None]; b=np.linalg.lstsq(np.c_[Z.real,Z.imag],x,rcond=.001)[0]; c=b[:len(z)]-1j*b[len(z):]
    return np.c_[np.angle(z)*sr/(2*np.pi),np.log(abs(z))*sr,abs(c)*abs(z)**(n//2),np.angle(c*z**(n//2))]
def extract(i):
    x=sosfilt(butter(6,2600,fs=48000,output='sos'),np.fromfile(d/(i+'.f32'),np.float32))[::8]
    ts=np.loadtxt(d/(i+'.lo'))-256/48000-.012
    output=[]
    for t in ts:
        j=round(t*sr)+24
        def get(j):return poles(x[np.clip(np.arange(j,j+n),0,len(x)-1)])
        output.append((t,get(j),get(j-312)))
    return output
if __name__=='__main__':
 import pickle
 for i in sys.argv[1]:
    o=extract(i);pickle.dump(o,open(d/(i+'.pkl'),'wb'))
