#!/usr/bin/env python3
"""Human-invoked cutover. Never quits the desktop or runs a conversation."""
import argparse
import importlib.util
import json
import os
import shlex
import subprocess
import sys
import tempfile
import time
from pathlib import Path
sys.dont_write_bytecode = True

APP = Path('/Applications/ChatGPT.app')
CLI = APP / 'Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex'
SOCKET = Path.home() / '.codex/app-server-control/app-server-control.sock'
DAEMON_PACKAGE = Path.home() / '.codex/packages/app-server-daemon'
STATE = Path.home() / 'Library/Application Support/CodexIsland/shared-backend.json'
DIAGNOSTIC = STATE.with_name('shared-backend-launch.json')
_bundle = Path(__file__).resolve().parents[3]
WIDGET = _bundle if _bundle.suffix == '.app' else Path.home() / 'Applications/Codex 灵动岛.app'


def processes():
    output = subprocess.check_output(['/bin/ps', '-axo', 'pid=,ppid=,command='], text=True)
    return [(int(p[0]), int(p[1]), p[2]) for line in output.splitlines()
            if len(p := line.strip().split(None, 2)) == 3]


def desktops(rows):
    executable = str(APP / 'Contents/MacOS/ChatGPT')
    return [pid for pid, _, cmd in rows if cmd == executable or cmd.startswith(executable + ' ')]


def descendants(rows, owner):
    children = {owner}
    while True:
        expanded = children | {pid for pid, parent, _ in rows if parent in children}
        if expanded == children:
            return children
        children = expanded


def private_server(rows, owner):
    children = descendants(rows, owner)
    for pid, _, command in rows:
        if pid not in children:
            continue
        if Path(command.split(' ', 1)[0]).name != 'codex':
            continue
        args = shlex.split(command)
        # Shell/rg commands merely containing app-server are not backend processes.
        if (args and Path(args[0]).name == 'codex' and 'app-server' in args
                and not any(x in args for x in ('daemon', 'proxy', '--managed-daemon'))):
            return True
    return False


def websocket_url(path=SOCKET):
    # localhost avoids desktop remote-host SOCKS routing. Only a Unix socket opens.
    value = str(path)
    if not path.is_absolute() or any(c in value for c in ' :?#%\r\n'):
        raise RuntimeError('此后台路径暂不支持 Unix URL，未启动或改动 Codex。')
    return 'ws+unix://localhost' + value + ':/rpc'


def launch_arguments(foreground=False):
    flags = [] if foreground else ['-gj']
    return ['/usr/bin/open', *flags, '-a', str(APP),
            '--env', 'CODEX_APP_SERVER_WS_URL=' + websocket_url(),
            '--env', 'CODEX_APP_SERVER_FORCE_CLI=0']


def socket_rows(output):
    result = []
    for line in output.splitlines():
        # macOS leaves the NODE column empty for Unix sockets.
        fields = line.split(None, 7)
        if len(fields) == 8 and fields[1].isdigit() and fields[4] == 'unix':
            result.append((int(fields[1]), fields[5].lower(), fields[7]))
    return result


def shared_peer(entries, desktop_pid, daemon_pids, socket_path):
    # Match the client's kernel peer to a daemon endpoint for the expected socket.
    # macOS prints the bound path (rather than ->client) on accepted server sockets.
    for daemon in daemon_pids:
        if not any(pid == daemon and name == socket_path for pid, _, name in entries):
            continue
        for pid, device, name in entries:
            if pid != desktop_pid or not name.startswith('->'):
                continue
            if any(p == daemon and d == name[2:].lower()
                   and (n == socket_path or n.lower() == '->' + device)
                   for p, d, n in entries):
                return daemon
    return None


def managed_daemons(rows):
    return [pid for pid, _, command in rows
            if '--managed-daemon' in command and ' app-server' in command
            and str(DAEMON_PACKAGE) in command]


def connection_evidence(rows, desktop_pid):
    candidates = managed_daemons(rows)
    if not candidates:
        return None
    children = descendants(rows, desktop_pid)
    helper_root = str(APP / 'Contents/Frameworks/Codex Framework.framework') + '/'
    owners = [desktop_pid] + [
        pid for pid, _, command in rows
        if pid != desktop_pid and pid in children and command.startswith(helper_root)
        and '/Contents/MacOS/' in command and '--utility-sub-type=node.mojom.NodeService' in command
    ]
    result = subprocess.run(['/usr/sbin/lsof', '-n', '-a', '-p',
                             ','.join(map(str, owners + candidates)), '-U'],
                            capture_output=True, text=True, timeout=6)
    entries = socket_rows(result.stdout)
    socket_path = str(SOCKET.resolve())
    return next((peer for owner in owners
                 if (peer := shared_peer(entries, owner, candidates, socket_path)) is not None), None)



def probe():
    spec = importlib.util.spec_from_file_location('island_launch_probe', Path(__file__).with_name('probe-shared-backend.py'))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module.probe(SOCKET, None)


def save_json(path, data):
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary = None
    try:
        with tempfile.NamedTemporaryFile(mode='w', encoding='utf-8', dir=path.parent,
                                         prefix=path.name+'.', delete=False) as stream:
            temporary = Path(stream.name)
            json.dump(data, stream, ensure_ascii=False)
        os.replace(temporary, path)
    finally:
        if temporary is not None:
            temporary.unlink(missing_ok=True)


def inspect():
    rows = processes()
    ids = desktops(rows)
    result = {'launcherVersion': '0.10.5', 'checkedAt': time.time(), 'desktopPID': ids[0] if ids else None}
    try:
        result['backend'] = probe()
    except Exception as error:
        result['backend'] = {'connected': False, 'reason': str(error)}
    result['privateBackend'] = any(private_server(rows, pid) for pid in ids)
    result['daemonPID'] = connection_evidence(rows, ids[0]) if len(ids) == 1 else None
    result['sharedVerified'] = bool(result['backend'].get('connected') and result['daemonPID']
                                    and not result['privateBackend'])
    return result


def save_activation(evidence):
    if not evidence['sharedVerified']:
        raise RuntimeError('主程序与共享后台的连接尚未核实，发送保持禁用。')
    save_json(STATE, {'enabled': True, 'desktopPID': evidence['desktopPID'],
                     'daemonPID': evidence['daemonPID'], 'activatedAt': time.time(),
                     'transport': 'unix-websocket', 'launcherVersion': '0.10.5'})


def enable(evidence, managed_by_center=False):
    save_activation(evidence)
    # -g keeps the current app focused; -j would hide the widget after launch.
    if not managed_by_center:
        subprocess.run(['/usr/bin/open', '-g', '-a', str(WIDGET)], check=True)
    print('已核实 Codex 和小组件使用同一个后台，连接已启用。\n请从小组件发送一条消息，核对实际送达。', flush=True)


def main(check_only=False, recover_only=False, managed_by_center=False):
    current = inspect()
    if check_only:
        print(json.dumps(current, ensure_ascii=False))
        return
    if recover_only:
        # Recover a missed/stale widget marker only after proving the existing
        # desktop already uses the shared daemon. Never launch or restart apps.
        if current['sharedVerified']:
            save_activation(current)
        print(json.dumps(current, ensure_ascii=False))
        return
    save_json(DIAGNOSTIC, current)
    if current['sharedVerified']:
        enable(current, managed_by_center=managed_by_center)
        return
    if current['desktopPID']:
        raise RuntimeError('Codex 当前仍使用旧连接。请等任务结束，手动退出 Codex 后再双击此入口；程序不会强退你的任务。')
    arguments = launch_arguments(foreground=managed_by_center)
    # The managed daemon owns package selection and updates. Its version can
    # legitimately differ from the desktop CLI used to request a start.
    save_json(DIAGNOSTIC, {'phase': 'starting_daemon', 'checkedAt': time.time()})
    print('正在检查共享后台…', flush=True)
    subprocess.run([str(CLI), 'app-server', 'daemon', 'start'], check=True, timeout=35,
                   stdout=subprocess.DEVNULL)
    if not probe().get('connected'):
        raise RuntimeError('共享后台握手未通过，尚未打开 ChatGPT。')
    # During daemon startup the user might reopen the ordinary app. Opening an
    # already-running instance cannot apply per-process connection settings.
    if desktops(processes()):
        raise RuntimeError('ChatGPT 已经重新打开，请退出后让桌面组件自动打开。')
    save_json(DIAGNOSTIC, {'phase': 'opening_desktop', 'checkedAt': time.time()})
    print('正在通过本机直连打开 Codex…', flush=True)
    subprocess.run(arguments, check=True)
    previous_peer = None
    for _ in range(120 if managed_by_center else 30):
        time.sleep(0.25 if managed_by_center else 1)
        current = inspect()
        save_json(DIAGNOSTIC, {**current, "phase": "verifying_peer"})
        if current['sharedVerified']:
            peer = (current['desktopPID'], current['daemonPID'])
            if peer == previous_peer:
                enable(current, managed_by_center=managed_by_center)
                save_json(DIAGNOSTIC, {**current, "phase": "connected"})
                return
            previous_peer = peer
        else:
            previous_peer = None
        # Desktop startup can briefly have a private CLI child before adopting
        # its explicit shared transport. A transient startup child is not a final
        # failure. Wait for the same verified peer twice within the full deadline.
    raise RuntimeError('尚未核实主程序的后台连接，已保存检查结果。请保留窗口并告诉助手，不必重复打开。')


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--check', action='store_true', help='只读检查，不启动或修改任何应用')
    parser.add_argument('--recover', action='store_true', help='只核实已有共享连接并恢复小组件启用标记，不启动应用')
    parser.add_argument('--managed-by-center', action='store_true')
    args = parser.parse_args()
    try:
        main(args.check, args.recover, args.managed_by_center)
    except Exception as error:
        reason = (str(error) if isinstance(error, RuntimeError)
                  else '共享后台或 ChatGPT 启动失败，连接切换已停止。')
        if not args.check and not args.recover:
            try:
                previous = json.loads(DIAGNOSTIC.read_text())
                save_json(DIAGNOSTIC, {**previous, 'checkedAt': time.time(), 'failure': reason})
            except (OSError, ValueError):
                pass
        print('尚未切换成功：' + reason, flush=True)
        raise SystemExit(1)
