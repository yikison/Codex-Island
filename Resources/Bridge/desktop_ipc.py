#!/usr/bin/env python3
"""Exact-owner desktop IPC adapter. No server launch, resume, database writes or keys.

Wire contract checked against the installed desktop and documented independently
at https://github.com/anywhere-labs/Agents-Anywhere/blob/main/docs/codex-ipc-takeover.md
Unknown methods/versions fail closed. A lost write receipt is never retried.
"""
import argparse, copy, json, os, socket, stat, struct, sys, threading, time, uuid
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent))
from account_reader import AccountReader

MAX_FRAME = 32 * 1024 * 1024
VERSIONS = {'initialize': 0, 'thread-owner-discovery': 1,
            'thread-stream-following-changed': 1, 'thread-follower-read-model-settings': 1,
            'thread-follower-start-turn': 2, 'thread-follower-steer-turn': 1,
            'thread-follower-update-thread-settings': 2}
OUT_LOCK = threading.Lock()

class Failure(Exception):
    def __init__(self, message, uncertain=False):
        super().__init__(message); self.uncertain = uncertain

def emit(value):
    with OUT_LOCK:
        print(json.dumps(value, ensure_ascii=False, separators=(',', ':')), flush=True)

def trusted_path(path):
    p, parent = path.lstat(), path.parent.lstat()
    if not stat.S_ISSOCK(p.st_mode) or p.st_uid != os.getuid() or parent.st_uid != os.getuid() or parent.st_mode & 0o022:
        raise Failure('Codex 本地连接身份不匹配')

def patch_state(state, patches):
    for patch in patches:
        path, op = patch['path'], patch['op']
        if not isinstance(path, list) or not path or op not in {'add', 'replace', 'remove'}:
            raise ValueError('Unsupported state patch')
        target = state
        for key in path[:-1]: target = target[key]
        key = path[-1]
        if op == 'remove': del target[key]
        elif isinstance(target, list) and op == 'add': target.insert(int(key), patch['value'])
        else: target[key] = patch['value']
    return state

class DesktopIPC:
    def __init__(self, path, events=lambda value: None):
        trusted_path(path)
        self.socket = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.socket.settimeout(2); self.socket.connect(str(path)); self.socket.settimeout(None)
        self.client = 'initializing-client'; self.events = events
        self.write_lock = threading.Lock(); self.condition = threading.Condition()
        self.pending = {}; self.followed = {}; self.states = {}; self.closed = False
        self.operation_locks = [threading.Lock() for _ in range(16)]
        self.last_event = {}; self.state_received = {}; self.account = AccountReader()
        threading.Thread(target=self._reader, daemon=True).start()
        answer = self.request('initialize', {'clientType': 'codex-island'}, timeout=3)
        self.client = answer.get('result', {}).get('clientId')
        if not isinstance(self.client, str) or not self.client: self.close(); raise Failure('Codex 握手身份无效')

    def _exact(self, count):
        result = bytearray()
        while len(result) < count:
            part = self.socket.recv(count - len(result))
            if not part: raise EOFError()
            result.extend(part)
        return bytes(result)

    def _write(self, value):
        data = json.dumps(value, separators=(',', ':')).encode()
        if not 0 < len(data) <= MAX_FRAME: raise Failure('请求过大')
        with self.write_lock:
            if self.closed: raise Failure('Codex 连接已断开')
            self.socket.sendall(struct.pack('<I', len(data)) + data)

    def _reader(self):
        try:
            while True:
                size = struct.unpack('<I', self._exact(4))[0]
                if not 0 < size <= MAX_FRAME: raise ValueError('Invalid frame length')
                value = json.loads(self._exact(size))
                if not isinstance(value, dict): raise ValueError('Invalid IPC envelope')
                if value.get('type') == 'client-discovery-request':
                    self._write({'type': 'client-discovery-response', 'requestId': value['requestId'], 'response': {'canHandle': False}})
                elif value.get('type') == 'response':
                    with self.condition:
                        request = self.pending.get(value.get('requestId'))
                        if request is not None: request.append(value); self.condition.notify_all()
                elif value.get('type') == 'broadcast': self._broadcast(value)
        except (OSError, EOFError, ValueError, KeyError, TypeError, AttributeError, Failure): self.close()

    def _broadcast(self, value):
        method, p = value.get('method'), value.get('params', {})
        if method == 'ipc-connection-reset': self.close(); return
        if method != 'thread-stream-state-changed': return
        thread = p.get('conversationId')
        with self.condition:
            if thread not in self.followed or value.get('sourceClientId') != self.followed[thread] or p.get('hostId') != 'local': return
            if value.get('version') != 11:
                self.states.pop(thread, None); self.state_received.pop(thread, None); self.condition.notify_all(); return
            change = p.get('change', {})
            previous = self.states.get(thread)
            try:
                if change.get('type') == 'snapshot':
                    state = change['conversationState']
                    if state.get('id') != thread: raise ValueError('Thread mismatch')
                    self.states[thread] = (change['revision'], state)
                elif previous and change.get('type') == 'patches' and change.get('baseRevision') == previous[0]:
                    self.states[thread] = (change['revision'], patch_state(previous[1], change['patches']))
                else:
                    self.states.pop(thread, None)
                if thread in self.states: self.state_received[thread] = time.monotonic()
                else: self.state_received.pop(thread, None)
                self.condition.notify_all()
            except (KeyError, TypeError, ValueError, IndexError):
                self.states.pop(thread, None); self.state_received.pop(thread, None); self.condition.notify_all()
        # The existing disk reader owns transcript rendering; never duplicate token text.
        now = time.monotonic()
        if now - self.last_event.get(thread, 0) >= 0.5:
            self.last_event[thread] = now
            self.events({'method': 'item/completed', 'params': {'threadId': thread}})

    def request(self, method, params, target=None, timeout=12, mutating=False):
        request_id = str(uuid.uuid4()); inbox = []
        value = {'type': 'request', 'requestId': request_id, 'sourceClientId': self.client,
                 'version': VERSIONS[method], 'method': method, 'params': params, 'timeoutMs': int(timeout * 1000)}
        if target: value['targetClientId'] = target
        with self.condition: self.pending[request_id] = inbox
        sent = False
        try:
            sent = True; self._write(value)
            deadline = time.monotonic() + timeout
            with self.condition:
                while not inbox and not self.closed:
                    remaining = deadline - time.monotonic()
                    if remaining <= 0: break
                    self.condition.wait(remaining)
            if not inbox: raise Failure('Codex 响应超时，请核对原会话后再试', mutating and sent)
            answer = inbox[0]
            if answer.get('resultType') != 'success' or answer.get('method') != method:
                error = answer.get('error', '连接协议已变化')
                raise Failure(str(error), mutating and error not in {'no-client-found', 'client-not-found', 'request-version-mismatch', 'no-handler-for-request'})
            if target and answer.get('handledByClientId') != target: raise Failure('会话持有者已改变', mutating)
            return answer
        except OSError: raise Failure('Codex 连接中断，请核对发送回执', mutating and sent)
        finally:
            with self.condition: self.pending.pop(request_id, None)

    def owner(self, thread):
        if not isinstance(thread, str) or len(thread) > 80: raise Failure('会话标识无效')
        answer = self.request('thread-owner-discovery', {'hostId': 'local', 'conversationId': thread})
        owner = answer.get('handledByClientId')
        if not owner or answer.get('result', {}).get('supportsUntrustedAppInput') is not True:
            raise Failure('此会话尚未在 Codex 中打开')
        return owner

    def follow(self, thread, owner, following):
        self._write({'type': 'broadcast', 'sourceClientId': self.client, 'version': 1,
                     'method': 'thread-stream-following-changed', 'targetClientIds': [owner],
                     'params': {'hostId': 'local', 'conversationId': thread, 'following': following}})

    def snapshot(self, thread, owner, allow_cached=False):
        with self.condition:
            if self.closed: raise Failure('Codex 已断开')
            old = self.followed.get(thread)
            # Adjacent read/resume calls can share a valid live subscription. Owner
            # discovery still runs on every RPC; writes always request fresh state.
            if (allow_cached and old == owner and thread in self.states and
                    0 <= time.monotonic() - self.state_received.get(thread, 0) < 1):
                return copy.deepcopy(self.states[thread][1])
            if old: self.follow(thread, old, False)
            if thread not in self.followed and len(self.followed) >= 8:
                expired = next(iter(self.followed)); self.follow(expired, self.followed.pop(expired), False); self.states.pop(expired, None); self.state_received.pop(expired, None); self.last_event.pop(expired, None)
            self.followed[thread] = owner; self.states.pop(thread, None); self.state_received.pop(thread, None)
            self.follow(thread, owner, True)
            deadline = time.monotonic() + 3
            while thread not in self.states and not self.closed:
                remaining = deadline - time.monotonic()
                if remaining <= 0: raise Failure('Codex 会话状态未同步，请在原窗口打开此聊天')
                self.condition.wait(remaining)
            if thread not in self.states: raise Failure('Codex 已断开')
            return copy.deepcopy(self.states[thread][1])

    def rpc(self, method, params):
        if method in AccountReader.METHODS: return self.account.read(method, params)
        with self.operation_locks[hash(params.get("threadId")) % len(self.operation_locks)]:
            return self._rpc(method, params)

    def _rpc(self, method, params):
        thread = params.get('threadId')
        if method == 'thread/loaded/list': return {'data': list(self.followed)}
        if method not in {'thread/read', 'thread/resume', 'turn/start', 'turn/steer', 'thread/settings/update'}:
            raise Failure('当前桌面连接暂不支持此操作，请在 Codex 中处理')
        owner = self.owner(thread); state = self.snapshot(thread, owner, allow_cached=method in {'thread/read', 'thread/resume'})
        settings = state.get('latestThreadSettings') or {}
        current = {'model': settings.get('model', state.get('latestModel')),
                   'reasoningEffort': settings.get('effort', state.get('latestReasoningEffort')),
                   'serviceTier': settings.get('serviceTier')}
        if method in {'thread/read', 'thread/resume'}:
            # This is a follower snapshot, never an app-server resume/write-lock takeover.
            return {**current, 'thread': {'id': thread, 'status': state.get('threadRuntimeStatus'),
                     'canAcceptDirectInput': True, **current}}
        if method == 'thread/settings/update':
            changes = {k: v for k, v in params.items() if k in {'model', 'effort', 'serviceTier'}}
            if set(params) - {'threadId', 'model', 'effort', 'serviceTier'}: raise Failure('不支持的设置字段')
            answer = self.request('thread-follower-update-thread-settings', {'conversationId': thread, 'threadSettings': changes}, owner, mutating=True)
            if answer.get('result', {}).get('applied') is not True: raise Failure('设置未应用')
            return answer['result']
        if method == 'turn/start':
            if (state.get('threadRuntimeStatus') or {}).get('type') != 'idle':
                raise Failure('当前聊天仍在运行，草稿已保留；请等待完成后发送')
            if set(params) - {'threadId', 'input', 'clientUserMessageId'}: raise Failure('不支持的发送字段')
            request = {**params, 'turnTrigger': 'composer'}
            result = self.request('thread-follower-start-turn', {'conversationId': thread,
                       'turnStart': {'request': request, 'context': {'inheritThreadSettings': True}}}, owner, timeout=12, mutating=True).get('result')
            result = result.get('result') if isinstance(result, dict) else None
            if not isinstance(result, dict) or not isinstance(result.get('turn', {}).get('id'), str): raise Failure('发送回执不完整，请核对原会话', True)
            return result
        # The old queue action needs exact-turn preconditions; this adapter does not
        # silently weaken those into an unguarded native steer.
        raise Failure('请在 Codex 原窗口追加运行中的消息，草稿已保留')

    def close(self):
        with self.condition:
            if self.closed: return
            self.closed = True
            try: self.socket.shutdown(socket.SHUT_RDWR)
            except OSError: pass
            self.socket.close(); self.condition.notify_all()
        self.events({'islandConnection': 'closed'})

def main():
    parser = argparse.ArgumentParser(); parser.add_argument('--probe')
    parser.add_argument('--socket', type=Path, default=Path.home() / '.codex/ipc/ipc.sock')
    args = parser.parse_args()
    client = DesktopIPC(args.socket, events=(lambda v: None) if args.probe else emit)
    try:
        if args.probe:
            started = time.monotonic(); value = client.rpc('thread/read', {'threadId': args.probe})
            print(json.dumps({'connected': True, 'sameThread': value['thread']['id'] == args.probe,
                              'status': value['thread']['status'], 'milliseconds': round((time.monotonic()-started)*1000), 'writes': 0})); return
        emit({'islandConnection': 'ready', 'transport': 'desktop-ipc'})
        slots = threading.BoundedSemaphore(8)
        def handle(value):
            try:
                if 'method' not in value: raise Failure('请在 Codex 原窗口确认这个请求')
                result = client.rpc(value['method'], value.get('params', {})); emit({'id': value.get('id'), 'result': result})
            except Exception as error:
                emit({'id': value.get('id'), 'error': {'message': str(error)[:200], 'uncertain': getattr(error, 'uncertain', False)}})
            finally: slots.release()
        with ThreadPoolExecutor(max_workers=2) as executor:
            for line in sys.stdin:
                if len(line) > MAX_FRAME: raise Failure('请求过大')
                value = json.loads(line)
                if not slots.acquire(blocking=False):
                    emit({'id': value.get('id'), 'error': {'message': '连接忙，请稍后重试'}}); continue
                executor.submit(handle, value)
    finally: client.close()

if __name__ == '__main__':
    try: main()
    except Exception as error:
        emit({'islandConnection': 'closed', 'reason': str(error)[:200]}); sys.exit(1)
