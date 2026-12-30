"""Read account metadata only; never resume a thread or dispatch a model turn."""
import json, os, selectors, subprocess, threading, time
from pathlib import Path

class AccountReadError(Exception): pass

class AccountReader:
    METHODS = {'account/rateLimits/read', 'model/list'}
    def __init__(self, quota_file=None, cli=None):
        self.quota_file = quota_file or Path.home()/'Library/Application Support/CodexQuotaWidget/last-usage.json'
        self.cli = cli
        self.lock = threading.Lock()
        self.cached = {}

    def _quota(self):
        try:
            if self.quota_file.stat().st_size > 32768: return None
            snapshot = json.loads(self.quota_file.read_text())
            age = time.time() - (snapshot['fetchedAt'] + 978307200)
            bucket = snapshot['bucket']
            if not 0 <= age <= 90 or not isinstance(bucket, dict): return None
            if not any(isinstance(bucket.get(k), dict) for k in ['primary','secondary']): return None
            return {'rateLimits': bucket, 'rateLimitsByLimitId': {'codex': bucket}, '_islandQuotaFetchedAt': snapshot['fetchedAt'] + 978307200}
        except (OSError, ValueError, KeyError, TypeError): return None

    def read(self, method, params):
        if method not in self.METHODS or params: raise AccountReadError('只支持无参数的账户只读查询')
        with self.lock:
            if method == 'account/rateLimits/read':
                quota = self._quota()
                if quota is not None: return quota
            old = self.cached.get(method)
            if old and 0 <= time.monotonic()-old[0] < (30 if method=='account/rateLimits/read' else 300):
                return old[1]
            result = self._request(method)
            if method == 'account/rateLimits/read': result = {**result, '_islandQuotaFetchedAt': time.time()}
            self.cached[method] = (time.monotonic(), result)
            return result

    def _request(self, method):
        candidates = [self.cli] if self.cli else [
            '/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex',
            '/Applications/Codex.app/Contents/Resources/codex', '/opt/homebrew/bin/codex', '/usr/local/bin/codex']
        binary = next((str(p) for p in candidates if p and os.access(p, os.X_OK)), None)
        if not binary: raise AccountReadError('未找到 Codex 账户读取程序')
        process = subprocess.Popen([binary,'app-server','--listen','stdio://'],stdin=subprocess.PIPE,stdout=subprocess.PIPE,
                                   stderr=subprocess.DEVNULL,cwd=str(Path.home()))
        selector = selectors.DefaultSelector(); selector.register(process.stdout, selectors.EVENT_READ)
        def send(value):
            process.stdin.write(json.dumps(value,separators=(',',':')).encode()+b'\n');process.stdin.flush()
        buffer = b''; initialized = False
        try:
            send({'id':1,'method':'initialize','params':{'clientInfo':{'name':'codex_island_account_reader','version':'1.0.0'}}})
            deadline = time.monotonic()+12
            while time.monotonic()<deadline:
                if not selector.select(min(0.2,max(0,deadline-time.monotonic()))): continue
                chunk=os.read(process.stdout.fileno(),65536)
                if not chunk: raise AccountReadError('Codex 账户读取连接已关闭')
                buffer+=chunk
                if len(buffer)>4*1024*1024: raise AccountReadError('账户响应过大')
                while b'\n' in buffer:
                    line,buffer=buffer.split(b'\n',1)
                    try: value=json.loads(line)
                    except ValueError: continue
                    if not isinstance(value,dict): continue
                    if value.get('id') not in [1,2]: continue
                    if 'error' in value: raise AccountReadError('Codex 账户信息暂时不可用')
                    if value.get('id')==1 and not initialized:
                        initialized=True;send({'method':'initialized'});send({'id':2,'method':method,'params':{}})
                    elif value.get('id')==2 and initialized and isinstance(value.get('result'),dict): return value['result']
            raise AccountReadError('Codex 账户读取超时')
        finally:
            selector.close()
            try: process.stdin.close()
            except OSError: pass
            if process.poll() is None: process.terminate()
            try: process.wait(timeout=1)
            except subprocess.TimeoutExpired: process.kill();process.wait(timeout=1)
            process.stdout.close()
