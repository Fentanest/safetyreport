"""Loopback-only synthetic HTTPS fixture. No government hosts or credentials."""
import argparse, gzip, json, ssl, time, zlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import brotli

BODY = ("합성 첨부\n" * 100).encode()
class Handler(BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'
    def log_message(self, *_): pass
    def do_GET(self): self.reply()
    def do_POST(self): self.reply()
    def reply(self):
        n = int(self.headers.get('Content-Length', '0'))
        request_body = self.rfile.read(n)
        with open(self.server.records, 'a') as f:
            f.write(json.dumps({'method': self.command, 'path': self.path,
                'headers': {k.lower(): v for k, v in self.headers.items()},
                'body': request_body.decode(errors='strict')}, ensure_ascii=False)+'\n')
        path = self.path.split('?')[0]
        if path == '/preview/video.mp4':
            from pathlib import Path
            data=Path(__file__).resolve().parents[2].joinpath('.agent-runs/ios-ident/video-fixture.mp4').read_bytes()
            self.send_response(200);self.send_header('Content-Type','video/mp4');self.send_header('Content-Length',str(len(data)));self.end_headers()
            try:
                for at in range(0,len(data),16384):
                    self.wfile.write(data[at:at+16384]);self.wfile.flush();time.sleep(.25)
            except (BrokenPipeError,ssl.SSLError,ConnectionResetError): pass
            return
        if path == '/slow-header': time.sleep(1)
        if path == '/chunked':
            self.send_response(200); self.send_header('Transfer-Encoding','chunked'); self.end_headers()
            try:
                for _ in range(100):
                    data=b'x'*8192
                    self.wfile.write(('%x\r\n'%len(data)).encode()+data+b'\r\n'); self.wfile.flush()
                self.wfile.write(b'0\r\n\r\n'); self.wfile.flush()
            except (BrokenPipeError,ssl.SSLError,ConnectionResetError): pass
            return
        if path == '/cut':
            self.send_response(200); self.send_header('Content-Length','10000'); self.end_headers()
            self.wfile.write(b'cut');self.wfile.flush();self.close_connection=True;return
        if path == '/avredirect':
            self.send_response(302);self.send_header('Location','https://localhost:18443/av-target')
            self.send_header('Content-Length','0');self.end_headers();return
        if path.startswith('/redirect/'):
            self.send_response(int(path.rsplit('/',1)[1]))
            self.send_header('Location', 'https://localhost:18443/forbidden')
            self.send_header('Content-Length', '0'); self.end_headers(); return
        data = BODY
        encoding = path.removeprefix('/compression/')
        if encoding == 'gzip': data = gzip.compress(data)
        elif encoding == 'deflate': data = zlib.compress(data)
        elif encoding == 'br': data = brotli.compress(data)
        self.send_response(200)
        self.send_header('Content-Type', 'application/octet-stream')
        if path == '/cookies':
            self.send_header('Set-Cookie','WMONID=one; Path=/')
            self.send_header('Set-Cookie','safepeople.accessToken=fresh; Expires=Wed, 01 Jan 2031 00:00:00 GMT; Path=/')
            self.send_header('Set-Cookie','safepeople.refreshToken=; Max-Age=0; Path=/')
        if encoding in ('gzip','deflate','br'): self.send_header('Content-Encoding', encoding)
        self.send_header('Content-Length', str(len(data)))
        self.end_headers()
        try: self.wfile.write(data); self.wfile.flush()
        except (BrokenPipeError, ssl.SSLError, ConnectionResetError): pass

if __name__ == '__main__':
    p=argparse.ArgumentParser(); p.add_argument('--cert',required=True);p.add_argument('--key',required=True);p.add_argument('--records',required=True)
    a=p.parse_args()
    server=ThreadingHTTPServer(('127.0.0.1',18443),Handler);server.records=a.records
    context=ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER);context.load_cert_chain(a.cert,a.key)
    server.socket=context.wrap_socket(server.socket,server_side=True)
    server.serve_forever()
