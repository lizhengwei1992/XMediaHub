#!/usr/bin/env python3
"""Launch resumable full-library analysis in its own verified WSL tmux window.
Only code/configuration crosses SSH; media and derived media stay on NAS.
"""
import argparse
import hashlib
import json
from pathlib import Path
import shlex
import subprocess


def main():
    p = argparse.ArgumentParser()
    p.add_argument('--settings', required=True)
    p.add_argument('--repair-summary', action='store_true', help='Repair only failed summary stages, preserving completed observations')
    args = p.parse_args()
    root = Path(__file__).resolve().parents[1]
    settings = json.loads(Path(args.settings).read_text())
    opts = ['-o', 'BatchMode=yes', '-o', 'ConnectTimeout=10', '-o', 'StrictHostKeyChecking=yes', '-o', 'UserKnownHostsFile=' + str(Path(settings['known_hosts']).expanduser())]
    host = settings['ssh_target']
    def remote(command):
        return subprocess.check_output(['ssh', *opts, host, command], text=True, timeout=40).strip()
    if remote('hostname') != settings['expected_hostname']:
        raise RuntimeError('Remote machine identity differs')
    files = [root/'worker/full_analysis.py', root/'worker/server.py']
    digest = hashlib.sha256(b''.join(f.read_bytes() for f in files)).hexdigest()
    base = settings.get('analysis_remote_root', settings['remote_root'].rstrip('/') + '-v2')
    if not base.startswith('/') or base == settings['remote_root'].rstrip('/'):
        raise RuntimeError('Analysis requires its own absolute remote root')
    release = base + '/releases/' + digest[:16]
    session, window = settings['tmux_session'], 'xmediahub-library-v2'
    current = remote('tmux list-windows -t ' + shlex.quote(session) + ' -F "#{window_name}:#{pane_dead}"')
    if any(line == window + ':0' for line in current.splitlines()):
        raise RuntimeError('The new analysis window is already running; inspect batch progress instead of duplicating work')
    if any(line.startswith(window + ':') for line in current.splitlines()):
        remote('tmux kill-window -t ' + shlex.quote(session + ':' + window))
    remote('mkdir -p ' + shlex.quote(release) + ' ' + shlex.quote(base + '/logs'))
    config = {k: settings[k] for k in ['source_root', 'source_share', 'output_share', 'model_url', 'model_name', 'speech_model_dir']}
    for key in ['model_revision', 'speech_revision', 'model_sha256', 'mmproj_sha256', 'speech_sha256', 'inference_runtime']:
        if settings.get(key):
            config[key] = settings[key]
    if not config.get('model_revision') or not config.get('speech_revision'):
        raise RuntimeError('Record verified model and speech revisions before starting reusable analysis')
    config['output_root'] = str(Path(settings['output_root']).parent / 'xmediahub-library-v2')
    local = root/'.local/library-analysis-config.json'
    local.write_text(json.dumps(config, ensure_ascii=False, indent=2)); local.chmod(0o600)
    for f in files + [local]:
        name = 'config.json' if f == local else f.name
        subprocess.run(['scp', *opts, str(f), host + ':' + release + '/' + name], check=True, stdout=subprocess.DEVNULL)
    remote('chmod 600 ' + shlex.quote(release + '/config.json'))
    cmd = 'exec ' + shlex.quote(settings['python']) + ' ' + shlex.quote(release + '/full_analysis.py') + ' --config ' + shlex.quote(release + '/config.json')
    if args.repair_summary:
        cmd += ' --repair-summary'
    cmd += ' >> ' + shlex.quote(base + '/logs/full-analysis.log') + ' 2>&1'
    remote('tmux new-window -d -t ' + shlex.quote(session) + ' -n ' + shlex.quote(window) + ' ' + shlex.quote(cmd))
    remote('tmux set-window-option -t ' + shlex.quote(session + ':' + window) + ' remain-on-exit on')
    evidence = {'release':release,'code_sha256':digest,'tmux_window':session+':'+window,'output_root':config['output_root'],'ssh_target':host,'log':base+'/logs/full-analysis.log'}
    evidence['repair_summary'] = args.repair_summary
    (root/'.local/library-analysis-deployment.json').write_text(json.dumps(evidence, indent=2))
    print(json.dumps(evidence, indent=2))

if __name__ == '__main__':
    main()
