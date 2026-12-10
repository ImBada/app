#!/usr/bin/env python3
"""Hovers the mouse over an element of a page in the copy's Web Browser.

    hover.py <devtools port> <url substring> <css selector> [x fraction] [y fraction]

The copy is launched with --remote-debugging-port, so this talks to it over the
DevTools protocol: Input.dispatchMouseEvent moves the page's own mouse pointer. The
real cursor does not move and no other app gets input. Used to show YouTube's player
controls, which only appear while the mouse is over the player.
"""
import base64
import json
import os
import socket
import struct
import sys
import time
import urllib.request


class DevTools:
    def __init__(self, ws_url):
        host_port, path = ws_url.removeprefix('ws://').split('/', 1)
        host, port = host_port.split(':')
        self.sock = socket.create_connection((host, int(port)), timeout=10)
        key = base64.b64encode(os.urandom(16)).decode()
        self.sock.sendall((f'GET /{path} HTTP/1.1\r\nHost: {host_port}\r\nUpgrade: websocket\r\n'
                           f'Connection: Upgrade\r\nSec-WebSocket-Key: {key}\r\n'
                           'Sec-WebSocket-Version: 13\r\n\r\n').encode())
        head = b''
        while b'\r\n\r\n' not in head:
            head += self.sock.recv(1)
        if b' 101 ' not in head.split(b'\r\n', 1)[0]:
            raise SystemExit(f'DevTools refused the connection: {head[:80]!r}')
        self.next_id = 0

    def _recv_exact(self, n):
        data = b''
        while len(data) < n:
            chunk = self.sock.recv(n - len(data))
            if not chunk:
                raise SystemExit('DevTools closed the connection')
            data += chunk
        return data

    def _recv_message(self):
        message = b''
        while True:
            b0, b1 = self._recv_exact(2)
            length = b1 & 0x7F
            if length == 126:
                length = struct.unpack('>H', self._recv_exact(2))[0]
            elif length == 127:
                length = struct.unpack('>Q', self._recv_exact(8))[0]
            message += self._recv_exact(length)
            if b0 & 0x80:
                return message

    def call(self, method, **params):
        self.next_id += 1
        payload = json.dumps({'id': self.next_id, 'method': method, 'params': params}).encode()
        mask = os.urandom(4)
        n = len(payload)
        header = bytes([0x81]) + (bytes([0x80 | n]) if n < 126 else
                                  bytes([0x80 | 126]) + struct.pack('>H', n))
        self.sock.sendall(header + mask + bytes(b ^ mask[i % 4] for i, b in enumerate(payload)))
        while True:
            reply = json.loads(self._recv_message())
            if reply.get('id') == self.next_id:
                if 'error' in reply:
                    raise SystemExit(f'{method}: {reply["error"]}')
                return reply.get('result', {})


def main():
    port, url_part, selector = sys.argv[1:4]
    fx = float(sys.argv[4]) if len(sys.argv) > 4 else 0.5
    fy = float(sys.argv[5]) if len(sys.argv) > 5 else 0.5
    pages = []
    for _ in range(20):
        try:
            with urllib.request.urlopen(f'http://127.0.0.1:{port}/json', timeout=3) as r:
                pages = [p for p in json.load(r) if p.get('type') == 'page' and url_part in p.get('url', '')]
        except OSError:
            pass
        if pages:
            break
        time.sleep(0.5)
    if not pages:
        raise SystemExit(f'no page with {url_part!r} on DevTools port {port}')
    tools = DevTools(pages[0]['webSocketDebuggerUrl'])
    rect = tools.call('Runtime.evaluate', returnByValue=True, expression=(
        f'(() => {{ const e = document.querySelector({json.dumps(selector)}); if (!e) return null;'
        ' const r = e.getBoundingClientRect(); return [r.x, r.y, r.width, r.height]; })()'
    ))['result'].get('value')
    if not rect:
        raise SystemExit(f'no element matches {selector!r}')
    x, y, w, h = rect
    # Two moves, so the page sees the pointer enter and then move inside the element.
    for f in (0.9, 1.0):
        tools.call('Input.dispatchMouseEvent', type='mouseMoved',
                   x=x + w * fx * f, y=y + h * fy * f)
        time.sleep(0.15)


if __name__ == '__main__':
    main()
