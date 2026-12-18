"""Route PostgreSQL SSLRequest connections by SNI with TLS passthrough."""

import select
import socket
import socketserver
import ssl
import struct


SSL_REQUEST = struct.pack("!II", 8, 80877103)
ROUTES = {
    "kyorux-pg-tls": ("kyorux-pg-tls-db", 5432),
    "kyorux-pg-tls-ro": ("kyorux-pg-tls-db", 5432),
}
TIMEOUT = 10


def inspect_client_hello(client):
    """Use OpenSSL to decode SNI, retaining the original bytes for PostgreSQL."""
    server_name = None
    hello = bytearray()

    def capture_sni(_connection, name, _context):
        nonlocal server_name
        server_name = name
        # Stop at ClientHello. Only send this alert when there is no route.
        return ssl.ALERT_DESCRIPTION_UNRECOGNIZED_NAME

    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.sni_callback = capture_sni
    incoming, outgoing = ssl.MemoryBIO(), ssl.MemoryBIO()
    probe = context.wrap_bio(incoming, outgoing, server_side=True)
    while len(hello) < 64 * 1024:
        chunk = client.recv(4096)
        if not chunk:
            return None, hello, b""
        hello.extend(chunk)
        incoming.write(chunk)
        try:
            probe.do_handshake()
        except ssl.SSLWantReadError:
            continue
        except ssl.SSLError:
            return ROUTES.get(server_name), hello, outgoing.read()

    return None, hello, b""


def relay(client, upstream):
    sockets = {client: upstream, upstream: client}
    while True:
        readable, _, _ = select.select(list(sockets), [], [], TIMEOUT)
        if not readable:
            return
        for source in readable:
            data = source.recv(65536)
            if not data:
                return
            sockets[source].sendall(data)


class PostgreSQLProxy(socketserver.BaseRequestHandler):
    def handle(self):
        client = self.request
        client.settimeout(TIMEOUT)
        try:
            with client.makefile("rb") as startup:
                if startup.read(len(SSL_REQUEST)) != SSL_REQUEST:
                    return
            client.sendall(b"S")
            target, hello, alert = inspect_client_hello(client)
            if target is None:
                client.sendall(alert)
                return

            with socket.create_connection(target, timeout=TIMEOUT) as upstream:
                upstream.sendall(SSL_REQUEST)
                if upstream.recv(1) != b"S":
                    raise OSError("PostgreSQL did not accept SSLRequest")
                upstream.sendall(hello)
                relay(client, upstream)
        except OSError as err:
            print(f"PostgreSQL TLS proxy: {err}")


if __name__ == "__main__":
    socketserver.ThreadingTCPServer.allow_reuse_address = True
    socketserver.ThreadingTCPServer.daemon_threads = True
    with socketserver.ThreadingTCPServer(("", 5432), PostgreSQLProxy) as server:
        server.serve_forever()
