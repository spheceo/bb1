#!/usr/bin/env python3
"""A line to the other side of the world, for far-away-test.sh: passes one bb1 stream on, late and lossy.

    far-away-line.py LISTEN_IP HOST_IP PORT [--delay MS] [--loss PERCENT] [--mbps N] [--queue MS]

Control (TCP, PORT) and video (UDP, PORT+1) both take --delay each way. Towards the client they share --mbps with
a queue of up to --queue ms (video that doesn't fit is dropped), and --loss percent of video goes missing anyway.
"""
import argparse, heapq, random, socket, threading, time

a = argparse.ArgumentParser()
a.add_argument("listen"); a.add_argument("host"); a.add_argument("port", type=int)
a.add_argument("--delay", type=float, default=150); a.add_argument("--loss", type=float, default=2)
a.add_argument("--mbps", type=float, default=6); a.add_argument("--queue", type=float, default=400)
a = a.parse_args()
random.seed(1)
lock = threading.Condition()
waiting, count, free_at = [], 0, 0.0
stats = {"passed": 0, "lost": 0, "full": 0}


def later(at, act):
    global count
    with lock:
        count += 1
        heapq.heappush(waiting, (at, count, act))
        lock.notify()


def run():
    while True:
        with lock:
            while not waiting or waiting[0][0] > time.monotonic():
                lock.wait(max(0.0002, waiting[0][0] - time.monotonic()) if waiting else None)
            act = heapq.heappop(waiting)[2]
        try:
            act()
        except OSError:
            pass


def down(size, droppable):
    """When something this big sent now gets to the client (None: dropped)."""
    global free_at
    with lock:
        now = time.monotonic()
        start = max(now, free_at)
        if droppable and start - now > a.queue / 1000:
            stats["full"] += 1
            return None
        free_at = start + size * 8 / (a.mbps * 1e6)
        if droppable and random.random() * 100 < a.loss:
            stats["lost"] += 1
            return None
        stats["passed"] += 1
        return free_at + a.delay / 1000 + random.random() * 0.006  # packets never arrive quite evenly


def tcp(client):
    host = socket.create_connection((a.host, a.port))
    for s in (client, host):
        s.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)

    def pump(src, dst, downstream):
        last = 0.0
        while True:
            try:
                data = src.recv(65536)
            except OSError:
                data = b""
            at = down(len(data), False) if downstream else time.monotonic() + a.delay / 1000
            at = last = max(at, last)
            if not data:
                later(at, lambda: dst.shutdown(socket.SHUT_WR))
                return
            later(at, lambda d=data: dst.sendall(d))

    threading.Thread(target=pump, args=(client, host, False), daemon=True).start()
    threading.Thread(target=pump, args=(host, client, True), daemon=True).start()


def udp():
    front = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    front.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    front.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 2_000_000)
    front.bind((a.listen, a.port + 1))
    flows = {}

    def back(s, client):
        while True:
            try:
                d = s.recv(2048)
            except OSError:
                continue
            at = down(len(d), True)
            if at:
                later(at, lambda d=d: front.sendto(d, client))

    while True:
        d, client = front.recvfrom(2048)
        if client not in flows:
            s = flows[client] = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            s.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 2_000_000)
            s.connect((a.host, a.port + 1))
            threading.Thread(target=back, args=(s, client), daemon=True).start()
        later(time.monotonic() + a.delay / 1000, lambda d=d, s=flows[client]: s.send(d))


listener = socket.socket()
listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
listener.bind((a.listen, a.port))
listener.listen()
threading.Thread(target=run, daemon=True).start()
threading.Thread(target=udp, daemon=True).start()


def report():
    while True:
        time.sleep(5)
        print(" · ".join(f"{k} {v}" for k, v in stats.items()), flush=True)


threading.Thread(target=report, daemon=True).start()
while True:
    tcp(listener.accept()[0])
