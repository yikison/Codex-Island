#!/usr/bin/env python3
"""Prepare Dock launches or verify an existing desktop. Never starts the desktop."""
import argparse
import datetime
import fcntl
import importlib.util
import json
import os
import plistlib
import re
import shlex
import shutil
import stat
import subprocess
import sys
import time
from pathlib import Path
from xml.parsers.expat import ExpatError
sys.dont_write_bytecode = True

HOOK_START = '# >>> CodexIsland desktop connection >>>'
HOOK_END = '# <<< CodexIsland desktop connection <<<'


def atomic_write(path, data, mode=0o600):
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary = path.with_name(path.name + '.island-next')
    fd = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, mode)
    with os.fdopen(fd, 'w') as stream:
        stream.write(data)
    os.chmod(temporary, mode)
    os.replace(temporary, path)


def install_startup_binding(launcher, home=None):
    """Bind ordinary GUI launches through the desktop's own shell hydration.

    macOS Codex awaits its login-shell environment before selecting a transport.
    CODEX_SHELL=1 is its hydration marker. The bundle check keeps this binding
    out of ordinary terminals, other apps and task shells. No app bundle edits.
    """
    home = Path.home() if home is None else home
    support = home / 'Library/Application Support/CodexIsland'
    environment = support / 'Startup/desktop-connection.zsh'
    profile = home / '.zshenv'
    old = profile.read_text() if profile.exists() else ''
    if old.count(HOOK_START) > 1 or old.count(HOOK_END) > 1:
        raise RuntimeError('检测到重复启动标记，已保留原文件')
    if (HOOK_START in old) != (HOOK_END in old):
        raise RuntimeError('启动配置中的灵动岛标记不完整，已保留原文件')
    hook = '\n'.join([HOOK_START,
        'if [ "${CODEX_SHELL-}" = "1" ] && [ "${__CFBundleIdentifier-}" = "com.openai.codex" ]; then',
        '    [ ! -r ' + shlex.quote(str(environment)) + ' ] || . ' + shlex.quote(str(environment)),
        'fi', HOOK_END])
    if HOOK_START in old:
        updated, count = re.subn(re.escape(HOOK_START) + r'.*?' + re.escape(HOOK_END),
                                lambda _: hook, old, flags=re.S)
        if count != 1:
            raise RuntimeError('检测到重复启动标记，已保留原文件')
    else:
        updated = old + ('' if not old or old.endswith('\n') else '\n') + hook + '\n'
    helper = support / 'Startup/desktop_lifecycle.py'
    values = (f'if /usr/bin/python3 -I {shlex.quote(str(helper))} --dock-ready </dev/null >/dev/null 2>&1; then\n'
              '    export CODEX_APP_SERVER_WS_URL=' + shlex.quote(launcher.websocket_url()) + '\n'
              '    export CODEX_APP_SERVER_FORCE_CLI=0\n'
              'fi\n')
    changes = [(helper, Path(__file__).read_text()), (environment, values), (profile, updated)]
    changes = [(path, text) for path, text in changes if not path.exists() or path.read_text() != text]
    backup = None
    if changes:
        backup = support / 'Backups' / ('startup-binding-' + datetime.datetime.now().strftime('%Y%m%d-%H%M%S-%f'))
        backup.mkdir(parents=True)
        for path, _ in changes:
            if path.exists(): shutil.copy2(path, backup / path.name)
        # Install the referenced file before enabling its shell hook.
        for path, text in changes:
            atomic_write(path, text, (path.stat().st_mode & 0o777) if path.exists() else 0o600)
    return {'kind': 'desktop-shell', 'profile': str(profile), 'environment': str(environment),
            'changed': bool(changes), 'backup': str(backup) if backup else None}


def load_launcher():
    applications = Path.home() / 'Applications'
    embedded = applications / '桌面组件.app/Contents/Helpers/island.app'
    standalone = applications / 'Codex 灵动岛.app'
    bridges = [app / 'Contents/Resources/Bridge/activate_shared_backend.py' for app in (embedded, standalone)]
    path = next((bridge for bridge in bridges if bridge.is_file()), None)
    if path is None:
        raise RuntimeError('未找到已安装的灵动岛连接组件')
    spec = importlib.util.spec_from_file_location('island_lifecycle_launcher', path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def prepare(launcher):
    subprocess.run([str(launcher.CLI), 'app-server', 'daemon', 'start'], check=True,
                   timeout=35, stdout=subprocess.DEVNULL)
    if not launcher.probe().get('connected'):
        raise RuntimeError('共享后台尚未就绪')
    binding = install_startup_binding(launcher)
    return {'prepared': True, 'transport': 'unix-websocket', 'startupBinding': binding['kind']}


def enabled(home, login=False):
    support = home / 'Library/Application Support'
    settings = json.loads((support / 'DesktopWidgets/settings.json').read_text())
    activation = json.loads((support / 'CodexIsland/shared-backend.json').read_text())
    return ('island' in settings['enabled'] and activation.get('enabled') is True
            and (not login or settings.get('startsAtLogin') is True))


def desktop_restore_requested(home):
    """Only macOS restoring this exact desktop qualifies for an early start."""
    if home != Path.home():
        return False
    try:
        result = subprocess.run(['/usr/bin/defaults', '-currentHost', 'export',
                                 'com.apple.loginwindow', '-'], check=True, timeout=1,
                                stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                stderr=subprocess.DEVNULL)
        preferences = plistlib.loads(result.stdout)
    except (OSError, subprocess.SubprocessError, ValueError, ExpatError):
        return False
    apps = preferences.get('TALAppsToRelaunchAtLogin') if isinstance(preferences, dict) else None
    return isinstance(apps, list) and any(
        isinstance(app, dict) and app.get('BundleID') == 'com.openai.codex'
        and app.get('Path') == '/Applications/ChatGPT.app' for app in apps)


def prepare_login(launcher, home):
    # One shot only. Never launch the UI, change opt-in or keep a service alive.
    if not enabled(home, login=True):
        return False
    deadline = time.monotonic() + 45
    check_restore = True
    while time.monotonic() < deadline and enabled(home, login=True):
        if launcher.desktops(launcher.processes()):
            return prepare_dock(launcher, home, login=True)
        # Waiting for the process loses most of the desktop's 5 s startup budget.
        # Never poll loginwindow or start the desktop ourselves.
        if check_restore and desktop_restore_requested(home):
            return prepare_dock(launcher, home, login=True, restoring=True)
        check_restore = False
        time.sleep(0.75)
    return False


def prepare_dock(launcher, home, login=False, restoring=False):
    if not enabled(home, login):
        return False

    def available():
        try:
            path = launcher.SOCKET
            # The managed daemon can publish a symlink to its shorter Unix path.
            target = path.resolve(strict=True)
            if path.lstat().st_uid != os.getuid():
                return False
            for directory in {path.parent, target.parent}:
                parent = directory.lstat()
                if not stat.S_ISDIR(parent.st_mode) or parent.st_uid != os.getuid() or parent.st_mode & 0o022:
                    return False
            entry = target.stat()
            return stat.S_ISSOCK(entry.st_mode) and entry.st_uid == os.getuid() and launcher.probe().get('connected') is True
        except (OSError, ValueError):
            return False

    if available():
        return enabled(home, login)
    env = os.environ.copy()
    # The daemon and its future task shells must not inherit the desktop hook.
    for name in ('CODEX_SHELL', '__CFBundleIdentifier', 'CODEX_APP_SERVER_WS_URL', 'CODEX_APP_SERVER_FORCE_CLI'):
        env.pop(name, None)
    # Desktop shell hydration times out at 5 seconds including interpreter
    # launch. Login may already be preparing the same managed socket.
    directory = home / 'Library/Application Support/CodexIsland/Startup'
    directory.mkdir(mode=0o700, exist_ok=True)
    with (directory / 'dock-prepare.lock').open('a') as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            deadline = time.monotonic() + 3
            while time.monotonic() < deadline:
                if available():
                    return enabled(home, login)
                time.sleep(0.1)
            return False
        if login and not launcher.desktops(launcher.processes()) and not (
                restoring and desktop_restore_requested(home)):
            return False
        if not enabled(home, login):
            return False
        if available():
            return enabled(home, login)
        subprocess.run([str(launcher.CLI), 'app-server', 'daemon', 'start'], env=env,
                       check=True, timeout=15 if login else 5, stdin=subprocess.DEVNULL,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        return available() and enabled(home, login)


class ConnectionPending(RuntimeError):
    def __init__(self, evidence):
        super().__init__('正在自动核对 GPT 连接')
        self.evidence = evidence


def sync(launcher, desktop_pid):
    if launcher.desktops(launcher.processes()) != [desktop_pid]:
        raise RuntimeError('主应用已退出或切换，停止此次连接')
    evidence = launcher.inspect()
    if not evidence.get('sharedVerified') or evidence.get('desktopPID') != desktop_pid:
        raise ConnectionPending(evidence)
    if launcher.desktops(launcher.processes()) != [desktop_pid]:
        raise RuntimeError('主应用在核验期间退出，停止此次连接')
    launcher.save_activation(evidence)
    return evidence


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--prepare', action='store_true')
    parser.add_argument('--dock-ready', action='store_true')
    parser.add_argument('--login-ready', action='store_true')
    parser.add_argument('--sync', type=int)
    args = parser.parse_args()
    try:
        launcher = load_launcher()
        if args.login_ready:
            if not enabled(Path.home(), login=True):
                raise SystemExit(0)
            started = time.monotonic()
            ready = prepare_login(launcher, Path.home())
            launcher.save_json(launcher.STATE.with_name('login-ready.json'),
                               {'checkedAt': time.time(), 'socketReady': ready,
                                'elapsedMs': round((time.monotonic() - started) * 1000)})
            raise SystemExit(0)
        if args.dock_ready:
            started = time.monotonic()
            phase = 'unavailable'
            try:
                if prepare_dock(launcher, Path.home()):
                    phase = 'ready'
            except (OSError, ValueError, KeyError, subprocess.SubprocessError) as error:
                phase = type(error).__name__
            diagnostic = launcher.STATE.with_name('dock-startup.json')
            try:
                launcher.save_json(diagnostic, {'checkedAt': time.time(), 'phase': phase,
                                               'elapsedMs': round((time.monotonic() - started) * 1000)})
            except OSError:
                pass
            raise SystemExit(0 if phase == 'ready' else 1)
        result = prepare(launcher) if args.prepare else sync(launcher, args.sync)
        print(json.dumps(result, ensure_ascii=False))
    except Exception as error:
        result = {'error': str(error)}
        if isinstance(error, ConnectionPending):
            result['connection'] = error.evidence
            result['backendUnavailable'] = not error.evidence.get('backend', {}).get('connected', False)
        print(json.dumps(result, ensure_ascii=False))
        raise SystemExit(1)
