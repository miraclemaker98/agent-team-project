"""Send a pinned collector bundle to a restricted SSH account. No application secrets."""
import json
import os
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
FILES = ('amounts.py areas.json build.py collect.py enrich.py notice_scope.py '
         'messages/cities.py messages/province.py messages/sync.py').split()


def bundle():
    files = {name: (ROOT/name).read_text('utf8') for name in FILES}
    return json.dumps(files, sort_keys=True, ensure_ascii=False).encode()


def fetch():
    with tempfile.TemporaryDirectory() as tmp:
        host = Path(tmp)/'hosts'
        key = Path(tmp)/'key'
        host.write_text(os.environ.pop('BOARD_HOST_KEY').strip()+'\n')
        key.write_text(os.environ.pop('BOARD_SSH').strip()+'\n')
        key.chmod(0o600)
        cmd = ['ssh','-T','-i',str(key),'-o','IdentitiesOnly=yes','-o','BatchMode=yes',
               '-o','GlobalKnownHostsFile=/dev/null','-o','HostKeyAlgorithms=ssh-ed25519',
               '-o','StrictHostKeyChecking=yes','-o',f'UserKnownHostsFile={host}',
               '-o','ConnectTimeout=15','-o','ServerAliveInterval=25',
               'jsboard@'+os.environ.pop('BOARD_HOST'),'collect']
        data = subprocess.run(cmd, input=bundle(), capture_output=True, timeout=2200, check=True)
        cities, province = json.loads(data.stdout)
        if not cities or not province or not isinstance(cities,list) or not isinstance(province,list):
            raise ValueError('missing sources')
        return cities, province


if __name__ == '__main__':
    import hashlib
    print(hashlib.sha256(bundle()).hexdigest())
