"""Refresh local samples only. Run with the same Python + lxml as collect.py."""
from pathlib import Path
import subprocess,sys,os
from datetime import datetime
root=Path(__file__).resolve().parent
env=dict(os.environ,TENDER_RUN='messages_'+datetime.now().strftime('%Y%m%d_%H%M%S'))
steps=['province','cities','assemble']
if '--ads' in sys.argv:
    steps.insert(0,'sync')
for name in steps:
    args=[flag for flag in ('--ads','--merge') if name=='assemble' and flag in sys.argv]
    subprocess.run([sys.executable,'-B','-X','utf8',str(root/(name+'.py')),*args],check=True,env=env,cwd=root.parent)
