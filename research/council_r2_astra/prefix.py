from verified import *
import verified as v
from unittest.mock import patch
for i in 'AB3456':
 x=np.fromfile(d/(i+'.f32'),np.float32);out=fit(i,'cx')
 failures=[]
 for n in np.unique(np.rint(out[:,2]*48000).astype(int))[::5]:
  with patch.object(v.np,'fromfile',return_value=x[:n]):part=fit(i,'cx')
  a=out[out[:,2]<=n/48000+1e-9]
  b=part[part[:,2]<=n/48000+1e-9]
  if a.shape!=b.shape or not np.allclose(a,b):failures.append(n/48000)
 print(i,'failures',failures)
