"""A TCP relay whose link a test can stall or cut, or a host that is down.

peer.py LISTEN down listens on 127.0.0.1:LISTEN with its backlog full, so that
a connection there gets no answer at all, as from a host that drops packets.

peer.py LISTEN TARGET relays 127.0.0.1:LISTEN to 127.0.0.1:TARGET and obeys
lines on standard input, answering each with "ok":
  pass      relay (the start)
  hold      accept new connections, and pass their data on only at "pass"
  held      nothing; "ok" comes once such a connection is there
  silent    accept connections and data, and pass nothing on
  cut       reset every connection
  limit N   reset every connection once N bytes have come from the target
"""
import select
import socket
import struct
import sys


def reset(sock):
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
    sock.close()


def down(port):
    listener = socket.socket()
    listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    listener.bind(("127.0.0.1", port))
    listener.listen(1)
    waiting = []
    while True:
        sock = socket.socket()
        sock.settimeout(0.2)
        waiting.append(sock)
        try:
            sock.connect(("127.0.0.1", port))
        except TimeoutError:
            break
    print("ok", flush=True)
    sys.stdin.read()


def main():
    listen, target = int(sys.argv[1]), int(sys.argv[2])
    listener = socket.create_server(("127.0.0.1", listen))
    other, server_side, held, mode, left = {}, set(), set(), "pass", None
    print("ok", flush=True)
    asked = False

    def close_all():
        for sock in list(other):
            reset(sock)
        other.clear()
        server_side.clear()
        held.clear()

    while True:
        watched = [sys.stdin, listener] + ([] if mode == "silent" else [s for s in other if s not in held])
        for ready in select.select(watched, [], [])[0]:
            if ready is sys.stdin:
                words = sys.stdin.readline().split()
                if not words:
                    return
                if words[0] == "held":
                    asked = True
                    continue
                if words[0] == "cut":
                    close_all()
                elif words[0] == "limit":
                    left = int(words[1])
                else:
                    mode = words[0]
                    if mode == "pass":
                        held.clear()
                print("ok", flush=True)
            elif ready is listener:
                client = listener.accept()[0]
                server = socket.create_connection(("127.0.0.1", target))
                other[client], other[server] = server, client
                server_side.add(server)
                if mode == "hold":
                    held.update((client, server))
            elif ready in other:
                peer = other[ready]
                try:
                    data = ready.recv(65536)
                    if data and ready in server_side and left is not None:
                        data = data[:left]
                        left -= len(data)
                    if data:
                        peer.sendall(data)
                except OSError:
                    data = b""
                if left == 0:
                    left = None
                    close_all()
                    break
                if not data:
                    for sock in (ready, peer):
                        other.pop(sock, None)
                        server_side.discard(sock)
                        sock.close()
        if asked and held:
            asked = False
            print("ok", flush=True)


if sys.argv[2] == "down":
    down(int(sys.argv[1]))
else:
    main()
