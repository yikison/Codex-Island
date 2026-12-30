#!/usr/bin/env python3
"""Read-only Unix WebSocket probe. Never launches/resumes/creates a thread."""
import argparse, base64, hashlib, json, os, socket, struct
from pathlib import Path

MAX_FRAME = 8 * 1024 * 1024

def exact(sock, count):
    data = bytearray()
    while len(data) < count:
        chunk = sock.recv(count - len(data))
        if not chunk:
            raise ConnectionError('后台连接已关闭')
        data.extend(chunk)
    return bytes(data)

def send(sock, payload, opcode=1):
    mask = os.urandom(4)
    size = len(payload)
    prefix = bytes([0x80 | opcode])
    if size < 126:
        prefix += bytes([0x80 | size])
    elif size <= 65535:
        prefix += bytes([0x80 | 126]) + struct.pack('!H', size)
    else:
        prefix += bytes([0x80 | 127]) + struct.pack('!Q', size)
    sock.sendall(prefix + mask + bytes(v ^ mask[i % 4] for i, v in enumerate(payload)))

def receive(sock):
    assembled = bytearray()
    while True:
        a, b = exact(sock, 2)
        if a & 0x70 or b & 0x80:
            raise ValueError('不兼容的后台帧')
        size = b & 127
        if size == 126:
            size = struct.unpack('!H', exact(sock, 2))[0]
        elif size == 127:
            size = struct.unpack('!Q', exact(sock, 8))[0]
        if size + len(assembled) > MAX_FRAME:
            raise ValueError('后台响应过大')
        payload = exact(sock, size)
        opcode = a & 15
        if opcode == 8:
            raise ConnectionError('后台关闭连接')
        if opcode == 9:
            send(sock, payload, 10)
            continue
        if opcode == 10:
            continue
        if opcode not in (0, 1):
            raise ValueError('后台返回了非 JSON 消息')
        assembled.extend(payload)
        if a & 0x80:
            return json.loads(assembled)

def request(sock, method, params, request_id):
    if method not in ('initialize', 'thread/read', 'model/list', 'account/rateLimits/read', 'thread/queue/list'):
        raise ValueError('此检查工具只允许只读请求')
    send(sock, json.dumps(dict(id=request_id, method=method, params=params)).encode())
    for _ in range(40):
        response = receive(sock)
        if response.get('id') == request_id:
            if 'error' in response:
                raise ValueError('后台拒绝只读请求，错误码 ' + str(response['error'].get('code')))
            return response['result']
    raise TimeoutError('未收到对应的只读响应')

def probe(path, thread):
    if not path.is_socket():
        return dict(connected=False, reason='共享后台入口不存在；没有启动新后台或跳转窗口')
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
        sock.settimeout(4)
        sock.connect(str(path))
        nonce = base64.b64encode(os.urandom(16)).decode()
        sock.sendall(('GET /rpc HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: '+nonce+'\r\nSec-WebSocket-Version: 13\r\n\r\n').encode())
        head = bytearray()
        while not head.endswith(b'\r\n\r\n'):
            if len(head) > 8192:
                raise ValueError('握手响应过大')
            head.extend(exact(sock, 1))
        lines = head.decode('ascii').split('\r\n')
        expected = base64.b64encode(hashlib.sha1((nonce+'258EAFA5-E914-47DA-95CA-C5AB0DC85B11').encode()).digest()).decode()
        headers = dict(line.split(':', 1) for line in lines[1:] if ':' in line)
        headers = {k.lower(): v.strip() for k, v in headers.items()}
        if lines[0].split()[1] != '101' or headers.get('sec-websocket-accept') != expected:
            raise ValueError('后台未接受标准 WebSocket 握手')
        request(sock, 'initialize', dict(clientInfo=dict(name='codex_island_readonly_probe', title='Codex Island Read-only Probe', version='0.1'), capabilities=dict(experimentalApi=True)), 1)
        send(sock, b'{"method":"initialized","params":{}}')
        result = dict(connected=True, handshake=True)
        if thread:
            value = request(sock, 'thread/read', dict(threadId=thread, includeTurns=False), 2)['thread']
            result.update(threadMatched=value.get('id') == thread, runtimeStatus=value.get('status'), canAcceptDirectInput=value.get('canAcceptDirectInput'))
        return result

if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--socket', type=Path, default=Path.home()/'.codex/app-server-control/app-server-control.sock')
    parser.add_argument('--thread')
    args = parser.parse_args()
    try:
        result = probe(args.socket, args.thread)
    except (OSError, ValueError, KeyError) as error:
        result = dict(connected=False, reason=str(error))
    print(json.dumps(result, ensure_ascii=False))
