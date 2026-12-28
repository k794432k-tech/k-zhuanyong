# 测试用 HTTP/1.1 服务器：普通、gzip、chunked、大响应、POST 回显、WebSocket
import base64, gzip, hashlib, http.server, socketserver, sys

BIG = "".join("line %d 中文内容\n" % i for i in range(30000)).encode()

class H(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass

    def send_body(self, body, ctype="text/plain; charset=utf-8", extra=None):
        self.send_response(200)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        for k, v in (extra or {}).items(): self.send_header(k, v)
        self.end_headers()
        if self.command != "HEAD": self.wfile.write(body)

    def do_HEAD(self): self.do_GET()

    def do_GET(self):
        p = self.path
        if p == "/plain":
            self.send_body(b"hello-plain")
        elif p == "/gzip":
            self.send_body(gzip.compress(b"gzip-ok " * 200), "application/json", {"Content-Encoding": "gzip"})
        elif p == "/chunked":
            self.send_response(200)
            self.send_header("Content-Type", "text/plain")
            self.send_header("Transfer-Encoding", "chunked")
            self.end_headers()
            for c in [b"chunk-1 ", b"chunk-2 ", b"chunk-3"]:
                self.wfile.write(b"%x\r\n%s\r\n" % (len(c), c))
            self.wfile.write(b"0\r\n\r\n")
        elif p == "/big":
            self.send_body(BIG)
        elif p == "/ws":
            key = self.headers["Sec-WebSocket-Key"]
            acc = base64.b64encode(hashlib.sha1((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode()).digest()).decode()
            self.send_response(101)
            self.send_header("Upgrade", "websocket")
            self.send_header("Connection", "Upgrade")
            self.send_header("Sec-WebSocket-Accept", acc)
            self.end_headers()
            self.wfile.flush()
            msg = "ws-hello-服务器".encode()
            self.wfile.write(bytes([0x81, len(msg)]) + msg)
            self.wfile.flush()
            # 读客户端一帧并回显
            h = self.rfile.read(2)
            n = h[1] & 0x7f
            mask = self.rfile.read(4)
            data = bytes(b ^ mask[i % 4] for i, b in enumerate(self.rfile.read(n)))
            self.wfile.write(bytes([0x81, len(data) + 5]) + b"echo:" + data)
            self.wfile.write(bytes([0x88, 2, 0x03, 0xe8]))
            self.wfile.flush()
            self.close_connection = True
        else:
            self.send_body(b"not found")

    def do_POST(self):
        n = int(self.headers.get("Content-Length", 0))
        body = self.rfile.read(n)
        self.send_body(b"echo:" + body, "application/octet-stream")

class S(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True

S(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
