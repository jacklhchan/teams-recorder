"""Admin setup from RecorderBridge/chat-419/dsh_chat on this private Mac.

Call with prepare <presales_overlay_sha256> <main_overlay_sha256>, then
activate, or rollback once Recorder has separately been verified idle.
"""
import hashlib
import json
import os
from pathlib import Path
import pwd
import runpy
import subprocess
import sys
import tempfile
import time

here = Path(__file__).absolute().parent
idle = runpy.run_path(str(here / 'idle.py'))['idle']
stage = here.parent
bridge = stage.parent
root = bridge.parent
profiles = {'Presales': root / 'tools/presales-plugins/market-overlay.yml',
            'Main': root / 'Main/main-safety.yml'}
owner = pwd.getpwuid(os.getuid()).pw_name
os.umask(0o077)


def check(condition, message):
    if not condition:
        raise RuntimeError(message)


def copy_once(path, data):
    if not path.exists():
        with path.open('xb') as output:
            output.write(data)
            output.flush()
            os.fsync(output.fileno())
    check(not path.is_symlink() and path.read_bytes() == data, 'file differs, review before retry')


def prepare():
    for profile, path in profiles.items():
        idle(root, profile)
        check(path.resolve() == path and path.stat().st_uid == os.getuid(), 'ownership mismatch')
        original = path.read_bytes()
        expected = sys.argv[2 if profile == 'Presales' else 3]
        check(hashlib.sha256(original).hexdigest() == expected, 'overlay changed')
        copy_once(stage / (profile + '.before'), original)
        module = 'host.mjs' if profile == 'Presales' else 'main.mjs'
        copy_once(bridge / module, (here / module).read_bytes())
        block = '\n- insert:\n    - id: recorder-bridge-' + profile.lower() + '\n'
        block += '      name: ' + json.dumps(str(bridge / module)) + '\n'
        if profile == 'Main':
            state = json.loads((root / 'Main/home/storages/workspace.json').read_bytes())
            ids = state['global']['workspaceIds']
            check(len(ids) == 1 and state['tables']['workspaces'][ids[0]]['path'] == str(root / 'Main/workspace'),
                  'private Main binding changed')
            block += '      config: ' + json.dumps(dict(owner=owner, privateWorkspaceID=ids[0])) + '\n'
        copy_once(stage / (profile + '.overlay.yml'), block.encode())
        after = stage / (profile + '.after.yml')
        copy_once(after, original + block.encode())
        patches = [after] if profile == 'Main' else [
            root / 'host-safety.yml', after, root / 'tools/presales-plugins/univer-overlay.yml',
            root / 'tools/proactive-presales/proactive.overlay.yml']
        command = [root / '.venv/bin/dsh', 'web']
        for overlay in patches:
            command.extend(('--patch', overlay))
        command.append('--dump-config')
        env = dict(HOME=str(root / profile / 'profile-user'), DSH_HOME=str(root / profile / 'home'),
                   PATH=os.environ['PATH'], DSH_NODE=str(Path.home() / '.local/bin/node'),
                   DSH_TELEMETRY_MODE='DISABLED')
        result = subprocess.run(command, env=env, cwd=root / profile / 'workspace', capture_output=True, timeout=45)
        check(result.returncode == 0 and (bridge / module).as_uri().encode() in result.stdout, 'invalid composed overlay')
        print(profile, 'composed overlay verified')


def replace(path, old, new):
    check(path.resolve() == path and path.stat().st_uid == os.getuid(), 'permissions changed')
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as out:
        out.write(new)
        out.flush()
        os.fsync(out.fileno())
    try:
        check(path.read_bytes() == old, 'concurrent edit, stopped')
        os.replace(out.name, path)
    finally:
        Path(out.name).unlink(missing_ok=True)


def restart(profile):
    job = 'gui/' + str(os.getuid()) + '/com.deepseek.harness.' + profile.lower()
    subprocess.run(['launchctl', 'kickstart', '-k', job], check=True, timeout=30)
    time.sleep(2)
    for _ in range(35):
        try:
            idle(root, profile)
            return
        except RuntimeError as error:
            if str(error) == 'DSH state active or changing':
                raise
        except (OSError, ValueError):
            pass
        time.sleep(1)
    raise RuntimeError('service availability unconfirmed')


def activate(rollback):
    for profile, path in profiles.items():
        before = (stage / (profile + '.before')).read_bytes()
        after = (stage / (profile + '.after.yml')).read_bytes()
        check(after == before + (stage / (profile + '.overlay.yml')).read_bytes(), 'snapshot mismatch')
        if rollback:
            before, after = after, before
        if path.read_bytes() == after:
            print(profile, 'already configured')
            continue
        check(path.read_bytes() == before, 'overlay changed, merge manually')
        for item in profiles:
            idle(root, item)
        log = root / profile / 'logs/launchd.log'
        cursor = log.stat().st_size
        replace(path, before, after)
        restart(profile)
        if not rollback:
            with log.open('rb') as stream:
                stream.seek(cursor)
                registered = ('[recorder] ' + profile.lower() + ' read-only tool registered').encode() in stream.read()
            if not registered:
                idle(root, profile)
                replace(path, after, before)
                restart(profile)
                raise RuntimeError('registration absent, restored previous overlay')
        print(profile, 'restored' if rollback else 'registered')


if __name__ == '__main__':
    check(bridge.name == 'RecorderBridge' and bridge.resolve() == bridge and
          bridge.stat().st_uid == os.getuid() and bridge.stat().st_mode & 0o077 == 0,
          'requires private bridge')
    if sys.argv[1] == 'prepare':
        prepare()
    elif sys.argv[1] in ('activate', 'rollback'):
        activate(sys.argv[1] == 'rollback')
    else:
        raise ValueError('use prepare, activate or rollback')
