"""Run the real Foundation transport against owned local HTTP fixtures."""
import ctypes as c
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import socket
from pathlib import Path
import subprocess
import sys
import threading
import time
import unittest

ROOT = Path(__file__).resolve().parents[1]
CANCEL = c.CFUNCTYPE(c.c_bool, c.c_void_p)


class LoopbackServer(ThreadingHTTPServer):
    """ThreadingHTTPServer without HTTPServer.server_bind's reverse DNS lookup
    (socket.getfqdn), which takes tens of seconds on GitHub's macOS runners."""
    def server_bind(self):
        import socketserver
        socketserver.TCPServer.server_bind(self)
        self.server_name, self.server_port = '127.0.0.1', self.server_address[1]


class Request(c.Structure):
    _fields_ = [('url', c.c_char_p), ('method', c.c_char_p), ('headers_json', c.c_char_p),
                ('payload', c.c_void_p), ('payload_len', c.c_size_t),
                ('body', c.c_void_p), ('body_capacity', c.c_size_t), ('body_len', c.c_size_t),
                ('headers', c.c_void_p), ('header_capacity', c.c_size_t), ('header_len', c.c_size_t),
                ('timeout_seconds', c.c_uint32), ('status', c.c_uint16),
                ('follow_redirects', c.c_bool), ('https_only', c.c_bool),
                ('cancelled', CANCEL), ('cancel_context', c.c_void_p)]


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_POST(self):
        body = self.rfile.read(int(self.headers.get('Content-Length', 0)))
        self.send_response(200)
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path.startswith('/redirect'):
            self.send_response(302)
            host = 'localhost' if self.path == '/redirect-cross' else '127.0.0.1'
            self.send_header('Location', f'http://{host}:{self.server.server_port}/ok')
            self.send_header('Content-Length', '0')
            self.end_headers()
            return
        if self.path in ('/large', '/chunks'):
            body = b'x' * 4096
        else:
            body = json.dumps({'auth': self.headers.get('Authorization'), 'agent': self.headers.get('User-Agent'), 'range': self.headers.get('Range')}).encode()
        self.send_response(200)
        if self.path != '/chunks':
            self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        if self.path == '/slow':
            time.sleep(3)
        if self.path == '/drip':
            # Never idle for as long as the timeout, so only a limit on the
            # whole transfer can end this.
            try:
                for byte in body[:12]:
                    self.wfile.write(bytes([byte])); self.wfile.flush()
                    time.sleep(0.3)
            except (BrokenPipeError, ConnectionResetError):
                pass
            return
        try:
            self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError):
            pass


class KeepAliveHandler(Handler):
    protocol_version = 'HTTP/1.1'
    connections = set()

    def do_GET(self):
        self.connections.add(self.client_address)
        super().do_GET()


@unittest.skipUnless(sys.platform == 'darwin', 'Foundation requires Apple SDK')
class FoundationHttpTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        output = ROOT / '.zig-cache/ios-native-tests/http.dylib'
        output.parent.mkdir(parents=True, exist_ok=True)
        subprocess.run(['xcrun', 'clang', '-dynamiclib', '-fobjc-arc', '-framework', 'Foundation',
                        str(ROOT / 'mobile/ios/http.m'), '-o', str(output)], check=True, capture_output=True)
        cls.library = c.CDLL(str(output))
        cls.call = cls.library.opal_apple_http_request
        cls.call.argtypes = [c.POINTER(Request)]
        cls.call.restype = c.c_int
        cls.server = LoopbackServer(('127.0.0.1', 0), Handler)
        threading.Thread(target=cls.server.serve_forever, daemon=True).start()

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()
        cls.server.server_close()

    def fetch(self, path='/ok', capacity=4096, headers=(), payload=None, follow=True, https=False, cancel_after=None):
        body = c.create_string_buffer(capacity)
        response_headers = c.create_string_buffer(4096)
        started = time.monotonic()
        callback = CANCEL(lambda _: cancel_after is not None and time.monotonic() - started >= cancel_after)
        request = Request(url=f'http://127.0.0.1:{self.server.server_port}{path}'.encode(),
                          method=b'POST' if payload is not None else b'GET',
                          headers_json=json.dumps(list(headers)).encode(), payload=c.cast(c.c_char_p(payload), c.c_void_p) if payload else None,
                          payload_len=len(payload or b''), body=c.cast(body, c.c_void_p), body_capacity=capacity,
                          headers=c.cast(response_headers, c.c_void_p), header_capacity=4096,
                          timeout_seconds=1, follow_redirects=follow, https_only=https, cancelled=callback)
        # Foundation must run on a worker, as it does in Opal's shared services.
        result = []
        worker = threading.Thread(target=lambda: result.append(self.call(c.byref(request))))
        worker.start(); worker.join(5)
        self.assertFalse(worker.is_alive(), 'request did not finish within its deadline')
        return result[0], request.status, body.raw[:request.body_len], response_headers.raw[:request.header_len]

    def test_headers_payload_and_status_are_preserved(self):
        code, status, body, headers = self.fetch(headers=[{'name': 'User-Agent', 'value': 'OwnedFixture'}, {'name': 'Range', 'value': 'bytes=10-20'}])
        self.assertEqual((code, status), (0, 200))
        self.assertEqual(json.loads(body)['agent'], 'OwnedFixture')
        self.assertEqual(json.loads(body)['range'], 'bytes=10-20')
        self.assertTrue(headers.startswith(b'HTTP/1.1 200'))
        self.assertEqual(self.fetch(payload=b'owned-post-body')[2], b'owned-post-body')

    def test_redirects_keep_same_origin_auth_and_strip_cross_origin_auth(self):
        auth = [{'name': 'Authorization', 'value': 'Bearer owned-fixture'}]
        self.assertEqual(json.loads(self.fetch('/redirect', headers=auth)[2])['auth'], 'Bearer owned-fixture')
        self.assertIsNone(json.loads(self.fetch('/redirect-cross', headers=auth)[2])['auth'])
        self.assertEqual(self.fetch('/redirect', follow=False)[1], 302)

    def test_advertised_and_unadvertised_oversized_bodies_are_bounded(self):
        for path in ['/large', '/chunks']:
            code, _, body, _ = self.fetch(path, capacity=8)
            self.assertEqual(code, 2)
            self.assertLessEqual(len(body), 8)

    def test_reused_connection_dropped_by_the_server_is_retried_once(self):
        """Servers close idle connections; a request sent at that moment got no
        answer at all and failed, which ended YouTube videos early."""
        class DropSecond(KeepAliveHandler):
            seen, bodies = {}, []
            def do_POST(self):
                count = self.seen[self.client_address] = self.seen.get(self.client_address, 0) + 1
                if count == 2:
                    self.connection.shutdown(socket.SHUT_RDWR)
                    self.close_connection = True
                    return
                self.bodies.append(count)
                super().do_POST()
        server = LoopbackServer(('127.0.0.1', 0), DropSecond)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        original, type(self).server = self.server, server
        try:
            self.assertEqual(self.fetch(payload=b'one')[:3], (0, 200, b'one'))
            self.assertEqual(self.fetch(payload=b'two')[:3], (0, 200, b'two'))
            self.assertEqual(len(DropSecond.bodies), 2)
        finally:
            type(self).server = original
            server.shutdown()
            server.server_close()

    def test_sequential_requests_reuse_one_connection(self):
        # A session per request meant a new TCP/TLS handshake for every poster.
        KeepAliveHandler.connections.clear()
        server = LoopbackServer(('127.0.0.1', 0), KeepAliveHandler)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        original, type(self).server = self.server, server
        try:
            for index in range(5):
                self.assertEqual(self.fetch(f'/ok?{index}')[:2], (0, 200))
        finally:
            type(self).server = original
            server.shutdown()
            server.server_close()
        self.assertEqual(len(KeepAliveHandler.connections), 1)

    def test_video_servers_never_share_a_connection(self):
        pools = self.library.opal_apple_http_pools
        pools.argtypes, pools.restype = [c.c_char_p], c.c_bool
        self.assertFalse(pools(b'rr3---sn-abc.googlevideo.com'))
        self.assertTrue(pools(b'www.youtube.com'))
        self.assertTrue(pools(b'notgooglevideo.com'))

    def test_timeout_cancellation_and_https_policy(self):
        self.assertEqual(self.fetch('/slow')[0], 3)
        self.assertEqual(self.fetch('/slow', cancel_after=0.1)[0], 5)
        started = time.monotonic()
        self.assertEqual(self.fetch('/drip')[0], 3)
        self.assertLess(time.monotonic() - started, 2.5)
        self.assertEqual(self.fetch(https=True)[0], 1)


if __name__ == '__main__':
    unittest.main()
