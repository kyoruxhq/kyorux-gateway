import json
import ssl
from threading import Thread
from http.server import BaseHTTPRequestHandler, HTTPServer
class H(BaseHTTPRequestHandler):
    def do_GET(self):
        body = json.dumps({"path": self.path, "headers": {k.lower(): v for k, v in self.headers.items()}}).encode()
        self.send_response(200); self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(body))); self.end_headers(); self.wfile.write(body)
    def log_message(self, *a): pass
http = HTTPServer(("0.0.0.0", 8080), H)
https = HTTPServer(("0.0.0.0", 8443), H)
context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
context.load_cert_chain("/w/echo.crt", "/w/echo.key")
https.socket = context.wrap_socket(https.socket, server_side=True)
Thread(target=http.serve_forever, daemon=True).start()
https.serve_forever()
