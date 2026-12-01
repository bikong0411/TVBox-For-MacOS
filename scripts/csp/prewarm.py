"""Initialize only the stock Android framework and our own Worker.

No subscription or third-party spider is loaded. Per-install identifiers,
recent tasks and Worker application data are removed before packaging.
"""
from pathlib import Path
import argparse
import hashlib
import json
import os
import select
import signal
import subprocess
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request

HANDSHAKE_TIMEOUT = 120
WORKER_TIMEOUT = 900
TIMEOUT_EXIT_STATUS = 75


class PrewarmTimeout(RuntimeError):
    pass


def check_running(process, phase):
    if (status := process.poll()) is not None:
        raise RuntimeError(f'Factory supervisor exited during {phase} (status {status})')


def supervisor_handshake(process, timeout=HANDSHAKE_TIMEOUT):
    deadline = time.monotonic() + timeout
    message = bytearray()
    descriptor = process.stdout.fileno()
    while len(message) < 8192:
        remaining = max(0, deadline - time.monotonic())
        if not select.select([descriptor], [], [], remaining)[0]:
            check_running(process, 'handshake')
            raise PrewarmTimeout(f'Factory supervisor handshake timed out after {timeout} seconds')
        chunk = os.read(descriptor, 8192 - len(message))
        if not chunk:
            raise RuntimeError('Factory supervisor closed stdout before sending its handshake')
        message.extend(chunk)
        if b'\n' in chunk:
            state = json.loads(message.split(b'\n', 1)[0])
            if not isinstance(state, dict):
                break
            if 'error' in state:
                raise RuntimeError(f"Factory supervisor reported {state['error']}")
            endpoint = urllib.parse.urlsplit(state.get('endpoint', ''))
            token = state.get('token')
            if (endpoint.scheme == 'http' and endpoint.hostname == '127.0.0.1' and endpoint.port
                    and not any((endpoint.username, endpoint.password, endpoint.path, endpoint.query, endpoint.fragment))
                    and isinstance(token, str) and token):
                return state
            break
    raise RuntimeError('Invalid factory supervisor handshake')


def wait_for_worker(process, state, timeout=WORKER_TIMEOUT):
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    request = urllib.request.Request(state['endpoint'] + '/health',
                                     headers={'Authorization': 'Bearer ' + state['token']})
    started = time.monotonic()
    deadline = started + timeout
    next_report = started
    while (remaining := deadline - time.monotonic()) > 0:
        check_running(process, 'Worker startup')
        try:
            with opener.open(request, timeout=min(1, remaining)) as response:
                if json.load(response).get('runtime') == 'android-art':
                    print('Clean runtime initialized in', round(time.monotonic() - started, 2), 'seconds', flush=True)
                    return
        except urllib.error.HTTPError as error:
            error.close()
            if error.code in (401, 403):
                raise RuntimeError(f'Factory Worker rejected its startup credentials (HTTP {error.code})') from None
        except OSError:
            pass
        now = time.monotonic()
        if now >= next_report:
            print('Initializing clean runtime framework', round(now - started), 'seconds', flush=True)
            next_report = now + 30
        time.sleep(min(1, max(0, deadline - now)))
    check_running(process, 'Worker startup')
    raise PrewarmTimeout(f'Factory Worker startup timed out after {timeout} seconds')


def stop_supervisor(process):
    process.stdin.close()
    try:
        return process.wait(timeout=18) == 0
    except subprocess.TimeoutExpired:
        print('Stopping the factory supervisor after its shutdown deadline', flush=True)
        process.terminate()
        try:
            process.wait(timeout=14)
        except subprocess.TimeoutExpired:
            # Reap both the helper and any QEMU/network children if it is stuck.
            try:
                os.killpg(process.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            process.wait()
        return False


def boot_framework(assets, work, emulate):
    command = [str(assets / 'CSPRuntimeHost')]
    if emulate:
        command.append('--emulate')
    print(f'Waiting up to {HANDSHAKE_TIMEOUT} seconds for the factory supervisor to verify assets and launch QEMU', flush=True)
    with subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE, start_new_session=True) as process:
        try:
            process.stdin.write((json.dumps({'assets': str(assets), 'storage': str(work)}) + '\n').encode())
            process.stdin.flush()
            state = supervisor_handshake(process)
            for key in ('verifyMS', 'storageMS', 'networkMS'):
                if str(state.get(key, '')).isdigit():
                    print(f'Factory startup {key}={state[key]}', flush=True)
            wait_for_worker(process, state)
        finally:
            stopped_cleanly = stop_supervisor(process)
    if not stopped_cleanly:
        raise RuntimeError('Factory supervisor did not shut down cleanly')


def snapshot(args, assets, root, work):
    raw=work/'factory-data.raw'
    subprocess.run([str(args.image_tool),'convert','-f','qcow2','-O','raw',str(work/'data-v1.qcow2'),str(raw)],check=True)
    environment=dict(os.environ,DYLD_LIBRARY_PATH=str(args.e2fsprogs/'lib')+':'+os.environ.get('DYLD_LIBRARY_PATH',''))
    debugfs=args.e2fsprogs/'sbin/debugfs'
    def repair():
        result=subprocess.run([str(args.e2fsprogs/'sbin/e2fsck'),'-fy',str(raw)],env=environment)
        if result.returncode not in (0,1):raise RuntimeError('Factory filesystem recovery failed')
    # Replay the ext4 journal before inspecting or editing the offline filesystem.
    repair()
    def invoke(command):return subprocess.check_output([str(debugfs),'-R',command,str(raw)],env=environment,stderr=subprocess.DEVNULL,text=True)
    def entries(path):
        result=[]
        for row in invoke('ls -p '+path).splitlines():
            parts=row.split('/')
            if len(parts)<7 or not parts[1].isdigit() or parts[5] in ('.','..') or parts[5]=='0':continue
            result.append((parts[5],parts[2].startswith('04')))
        return result
    def quote(value):return '"'+value.replace('\\','\\\\').replace('"','\\"')+'"'
    commands=[]
    def remove_tree(path):
        for name,directory in entries(path):
            child=path+'/'+name
            if directory:remove_tree(child)
            else:commands.append('rm '+quote(child))
        commands.append('rmdir '+quote(path))
    for path in ['/data/local.tvbox.csp','/user_de/0/local.tvbox.csp','/system_ce/0/recent_tasks','/system_ce/0/recent_images']:
        if entries(path):remove_tree(path)
    for name,directory in entries('/system/users/0'):
        if not directory and name.startswith(('settings_ssaid.xml','settings_secure.xml')):commands.append('rm '+quote('/system/users/0/'+name))
    script=root/'factory-cleanup.debugfs';script.write_text('\n'.join(commands)+'\n')
    with (root/'factory-cleanup.log').open('wb') as log:subprocess.run([str(debugfs),'-w','-f',str(script),str(raw)],env=environment,stdout=log,stderr=log,check=True)
    repair()
    subprocess.run([str(args.e2fsprogs/'sbin/e2fsck'),'-fn',str(raw)],env=environment,check=True)
    temporary=assets/'data-template.pending.qcow2'
    subprocess.run([str(args.image_tool),'convert','-f','raw','-O','qcow2','-c',str(raw),str(temporary)],check=True)
    temporary.replace(assets/'data-template.qcow2')
    manifest=json.loads((assets/'manifest.json').read_text())
    manifest['files']['data-template.qcow2']=hashlib.sha256((assets/'data-template.qcow2').read_bytes()).hexdigest()
    (assets/'manifest.json').write_text(json.dumps(manifest,indent=2)+'\n')
    print('Prepared clean framework cache; no source components or accounts loaded',flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--assets', type=Path, required=True)
    parser.add_argument('--build-root', type=Path, required=True)
    parser.add_argument('--image-tool', type=Path, required=True)
    parser.add_argument('--e2fsprogs', type=Path, required=True)
    parser.add_argument('--emulate', action='store_true')
    args = parser.parse_args()
    assets, root = args.assets.resolve(), args.build_root.resolve()
    with tempfile.TemporaryDirectory(prefix='factory-', dir=root) as directory:
        work = Path(directory)
        try:
            boot_framework(assets, work, args.emulate)
        except PrewarmTimeout as error:
            print(error, flush=True)
            return TIMEOUT_EXIT_STATUS
        snapshot(args, assets, root, work)
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
