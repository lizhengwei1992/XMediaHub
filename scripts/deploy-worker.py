#!/usr/bin/env python3
"""Deploy an isolated worker using a private JSON file; never modify existing services.

Usage: python3 scripts/deploy-worker.py --settings .local/deployment-settings.json
Required fields are documented in worker/deployment.example.json.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import secrets
import shlex
import subprocess
import time
import urllib.request


def main():
    parser=argparse.ArgumentParser()
    parser.add_argument('--settings',required=True)
    parser.add_argument('--restart-idle',action='store_true',help='Restart only the owned worker, only when all jobs are terminal')
    args=parser.parse_args()
    root=Path(__file__).resolve().parents[1]
    local=root/'.local'
    local.mkdir(exist_ok=True)
    settings=json.loads(Path(args.settings).read_text())
    keyfile=str(Path(settings['known_hosts']).expanduser().resolve())
    options=['-o','BatchMode=yes','-o','ConnectTimeout=10','-o','StrictHostKeyChecking=yes','-o',f'UserKnownHostsFile={keyfile}']
    host=settings['ssh_target']
    ssh=['ssh',*options,host]
    def remote(command):
        return subprocess.check_output([*ssh,command],text=True,timeout=40).strip()
    identity=remote('hostname')
    if identity!=settings['expected_hostname']:
        raise RuntimeError('WSL hostname mismatch')
    sha=hashlib.sha256((root/'worker/server.py').read_bytes()).hexdigest()
    base=settings['remote_root'].rstrip('/')
    release=base+'/releases/'+sha[:16]
    remote('mkdir -p '+shlex.quote(release)+' '+shlex.quote(base+'/state'))
    subprocess.run(['scp',*options,str(root/'worker/server.py'),host+':'+release+'/server.py'],check=True,stdout=subprocess.DEVNULL)
    token_file=local/'worker-secret.json'
    token=json.loads(token_file.read_text())['token'] if token_file.exists() else secrets.token_urlsafe(40)
    token_file.write_text(json.dumps({'token':token}))
    token_file.chmod(0o600)
    config={key:settings[key] for key in ['source_root','output_root','source_share','output_share','model_url','model_name','speech_model_dir','port']}
    config.update(token=token,state_dir=base+'/state')
    private=local/'worker-config.json'
    private.write_text(json.dumps(config))
    private.chmod(0o600)
    subprocess.run(['scp',*options,str(private),host+':'+release+'/config.json'],check=True,stdout=subprocess.DEVNULL)
    remote('chmod 600 '+shlex.quote(release+'/config.json'))
    window=settings['tmux_window']
    session=settings['tmux_session']
    windows=remote('tmux list-windows -t '+shlex.quote(session)+' -F "#{window_name}"').splitlines()
    if window in windows:
        if not args.restart_idle:
            raise RuntimeError('Worker window already exists; use --restart-idle after confirming ownership')
        pane=remote('tmux display-message -p -t '+shlex.quote(session+':'+window)+' "#{pane_pid}"')
        check="import json; from pathlib import Path; p=Path("+repr(base+'/state/state.json')+"); state=json.loads(p.read_text()); assert all(j['state'] in {'succeeded','failed','cancelled'} for j in state['jobs']); cmd=Path('/proc/"+pane+"/cmdline').read_bytes().decode(); assert "+repr(base+'/releases/')+" in cmd and '/server.py' in cmd; print('idle-owned')"
        if remote('python3 -c '+shlex.quote(check))!='idle-owned':
            raise RuntimeError('Worker ownership or idle check failed')
        remote('tmux kill-window -t '+shlex.quote(session+':'+window))
    cmd='exec '+shlex.quote(settings['python'])+' '+shlex.quote(release+'/server.py')+' --config '+shlex.quote(release+'/config.json')+' >> '+shlex.quote(base+'/worker.log')+' 2>&1'
    remote('tmux new-window -d -t '+shlex.quote(session)+' -n '+shlex.quote(window)+' '+shlex.quote(cmd))
    port=settings['local_port']
    tunnel=subprocess.run(['ssh',*options,'-fN','-o','ExitOnForwardFailure=yes','-o','ServerAliveInterval=20','-o','ServerAliveCountMax=3','-L',f'127.0.0.1:{port}:127.0.0.1:{settings["port"]}',host],capture_output=True,text=True)
    if tunnel.returncode:
        # Existing listeners must authenticate as this worker before being reused.
        pass
    client={'apiURL':f'http://127.0.0.1:{port}','token':token,'sourceRoot':settings['mac_source_root'],'outputRoot':settings['mac_output_root']}
    (local/'config.json').write_text(json.dumps(client,ensure_ascii=False,indent=2))
    (local/'config.json').chmod(0o600)
    health=None
    for attempt in range(10):
        try:
            request=urllib.request.Request(client['apiURL']+'/health',headers={'Authorization':'Bearer '+token})
            with urllib.request.urlopen(request,timeout=10) as response:
                health=json.load(response)
            break
        except Exception:
            if attempt==9:
                raise
            time.sleep(1)
    evidence={'release':release,'sha256':sha,'hostname_verified':identity,'port':settings['port'],'local_port':port,'tmux_window':window,'health':health,'timestamp':time.time()}
    (local/'worker-deployment.json').write_text(json.dumps(evidence,ensure_ascii=False,indent=2))
    print('Worker deployed; authenticated health:',health['ok'])


if __name__=='__main__':
    main()
