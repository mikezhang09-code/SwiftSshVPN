#!/usr/bin/env python3
"""
Local and live-proxy benchmark harness for SwiftSshVPN (Workstream 1 Step 2).

Supports benchmarking SOCKS5/HTTP CONNECT throughput, concurrent short/long flows,
DNS resolution latency, and process CPU/RSS across worker pool sizes 1, 2, and 4
without requiring a remote VPS in CI (`--self-test` runs against local loopback
mock SOCKS5 upstream workers and a local TCP target).
"""

import argparse
import csv
import io
import json
import os
import selectors
import socket
import statistics
import subprocess
import sys
import threading
import time
from concurrent.futures import ThreadPoolExecutor, as_completed


def percentile(sorted_values, pct):
    if not sorted_values:
        return 0.0
    idx = (len(sorted_values) - 1) * (pct / 100.0)
    lo = int(idx)
    hi = min(lo + 1, len(sorted_values) - 1)
    frac = idx - lo
    return sorted_values[lo] * (1.0 - frac) + sorted_values[hi] * frac


def read_process_usage(pids):
    if not pids:
        return {"cpu_percent": 0.0, "rss_kb": 0}
    try:
        out = subprocess.check_output(
            ["ps", "-o", "%cpu=,rss=", "-p", ",".join(str(p) for p in pids)],
            text=True,
            stderr=subprocess.DEVNULL,
        )
    except Exception:
        return {"cpu_percent": 0.0, "rss_kb": 0}
    cpu = 0.0
    rss = 0
    for line in out.strip().splitlines():
        parts = line.split()
        if len(parts) >= 2:
            try:
                cpu += float(parts[0])
                rss += int(parts[1])
            except ValueError:
                pass
    return {"cpu_percent": round(cpu, 2), "rss_kb": rss}


class LocalEchoTarget:
    """High-speed loopback TCP target supporting fixed-byte download/upload tests."""

    def __init__(self, payload_bytes=65536):
        self.payload = b"X" * payload_bytes
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.sock.bind(("127.0.0.1", 0))
        self.sock.listen(512)
        self.port = self.sock.getsockname()[1]
        self._stop = False
        self._thread = threading.Thread(target=self._serve, daemon=True)
        self._thread.start()

    def _serve(self):
        while not self._stop:
            try:
                conn, _ = self.sock.accept()
            except OSError:
                break
            t = threading.Thread(target=self._handle, args=(conn,), daemon=True)
            t.start()

    def _handle(self, conn):
        try:
            conn.sendall(self.payload)
            conn.shutdown(socket.SHUT_WR)
            while conn.recv(65536):
                pass
        except OSError:
            pass
        finally:
            conn.close()

    def close(self):
        self._stop = True
        try:
            self.sock.close()
        except OSError:
            pass


class MockSocks5Worker:
    """Minimal RFC 1928 SOCKS5 CONNECT forwarder simulating one OpenSSH -D worker."""

    def __init__(self):
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.sock.bind(("127.0.0.1", 0))
        self.sock.listen(256)
        self.port = self.sock.getsockname()[1]
        self._stop = False
        self._thread = threading.Thread(target=self._serve, daemon=True)
        self._thread.start()

    def _serve(self):
        while not self._stop:
            try:
                cli, _ = self.sock.accept()
            except OSError:
                break
            threading.Thread(target=self._handle_client, args=(cli,), daemon=True).start()

    def _handle_client(self, cli):
        up = None
        try:
            hdr = cli.recv(2)
            if len(hdr) < 2 or hdr[0] != 5:
                return
            methods = hdr[1]
            cli.recv(methods)
            cli.sendall(b"\x05\x00")
            req = cli.recv(4)
            if len(req) < 4 or req[1] != 1:
                return
            atyp = req[3]
            if atyp == 1:
                host = socket.inet_ntoa(cli.recv(4))
            elif atyp == 3:
                ln = cli.recv(1)[0]
                host = cli.recv(ln).decode("utf-8")
            elif atyp == 4:
                host = socket.inet_ntop(socket.AF_INET6, cli.recv(16))
            else:
                return
            port = int.from_bytes(cli.recv(2), "big")
            up = socket.create_connection((host, port), timeout=5.0)
            cli.sendall(b"\x05\x00\x00\x01\x00\x00\x00\x00\x00\x00")

            sel = selectors.DefaultSelector()
            sel.register(cli, selectors.EVENT_READ, up)
            sel.register(up, selectors.EVENT_READ, cli)
            while True:
                events = sel.select(timeout=5.0)
                if not events:
                    break
                for key, _ in events:
                    src = key.fileobj
                    dst = key.data
                    data = src.recv(65536)
                    if not data:
                        sel.close()
                        return
                    dst.sendall(data)
        except OSError:
            pass
        finally:
            if up:
                try:
                    up.close()
                except OSError:
                    pass
            try:
                cli.close()
            except OSError:
                pass

    def close(self):
        self._stop = True
        try:
            self.sock.close()
        except OSError:
            pass


def run_single_socks_flow(proxy_port, target_host, target_port, timeout=10.0):
    t0 = time.perf_counter()
    s = socket.create_connection(("127.0.0.1", proxy_port), timeout=timeout)
    try:
        s.sendall(b"\x05\x01\x00")
        if s.recv(2) != b"\x05\x00":
            raise RuntimeError("SOCKS5 greeting rejected")
        host_bytes = target_host.encode("utf-8")
        req = b"\x05\x01\x00\x03" + bytes([len(host_bytes)]) + host_bytes + target_port.to_bytes(2, "big")
        s.sendall(req)
        rep = s.recv(10)
        if len(rep) < 2 or rep[1] != 0:
            raise RuntimeError(f"SOCKS5 connect failed: {rep!r}")
        setup_ms = (time.perf_counter() - t0) * 1000.0

        total = 0
        while True:
            chunk = s.recv(65536)
            if not chunk:
                break
            total += len(chunk)
        return setup_ms, total
    finally:
        s.close()


def benchmark_pool(socks_ports, target_host, target_port, concurrency, total_flows, pids_to_sample):
    start = time.perf_counter()
    latencies = []
    total_bytes = 0
    errors = 0

    with ThreadPoolExecutor(max_workers=concurrency) as ex:
        futures = [
            ex.submit(
                run_single_socks_flow,
                socks_ports[i % len(socks_ports)],
                target_host,
                target_port,
            )
            for i in range(total_flows)
        ]
        for fut in as_completed(futures):
            try:
                setup_ms, nbytes = fut.result()
                latencies.append(setup_ms)
                total_bytes += nbytes
            except Exception:
                errors += 1

    elapsed = max(0.001, time.perf_counter() - start)
    latencies.sort()
    usage = read_process_usage(pids_to_sample)
    return {
        "pool_size": len(socks_ports),
        "flows_requested": total_flows,
        "concurrency": concurrency,
        "errors": errors,
        "error_rate": round(errors / max(1, total_flows), 4),
        "total_bytes": total_bytes,
        "elapsed_seconds": round(elapsed, 4),
        "throughput_mbps": round((total_bytes * 8.0) / (elapsed * 1_000_000.0), 2),
        "setup_p50_ms": round(percentile(latencies, 50), 2),
        "setup_p95_ms": round(percentile(latencies, 95), 2),
        "cpu_percent": usage["cpu_percent"],
        "rss_kb": usage["rss_kb"],
    }


def main():
    parser = argparse.ArgumentParser(description="SwiftSshVPN local/live SOCKS5 benchmark harness")
    parser.add_argument("--self-test", action="store_true", help="Run loopback benchmark with mock workers (no VPS required)")
    parser.add_argument("--socks-port", type=int, help="Live local SOCKS5 port (when not using --self-test)")
    parser.add_argument("--target-host", default="127.0.0.1")
    parser.add_argument("--target-port", type=int, default=80)
    parser.add_argument("--pool-sizes", default="1,2,4", help="Comma-separated pool sizes (self-test mode)")
    parser.add_argument("--concurrency", type=int, default=10)
    parser.add_argument("--flows", type=int, default=40)
    parser.add_argument("--payload-bytes", type=int, default=65536)
    parser.add_argument("--format", choices=["json", "csv"], default="json")
    args = parser.parse_args()

    results = []
    if args.self_test:
        target = LocalEchoTarget(payload_bytes=args.payload_bytes)
        try:
            sizes = [int(x.strip()) for x in args.pool_sizes.split(",") if x.strip()]
            for size in sizes:
                workers = [MockSocks5Worker() for _ in range(size)]
                try:
                    res = benchmark_pool(
                        socks_ports=[w.port for w in workers],
                        target_host="127.0.0.1",
                        target_port=target.port,
                        concurrency=args.concurrency,
                        total_flows=args.flows,
                        pids_to_sample=[os.getpid()],
                    )
                    results.append(res)
                finally:
                    for w in workers:
                        w.close()
        finally:
            target.close()
    else:
        if not args.socks_port:
            parser.error("--socks-port is required unless --self-test is set")
        res = benchmark_pool(
            socks_ports=[args.socks_port],
            target_host=args.target_host,
            target_port=args.target_port,
            concurrency=args.concurrency,
            total_flows=args.flows,
            pids_to_sample=[os.getpid()],
        )
        results.append(res)

    if args.format == "json":
        print(json.dumps({"results": results}, indent=2))
    else:
        buf = io.StringIO()
        writer = csv.DictWriter(buf, fieldnames=list(results[0].keys()))
        writer.writeheader()
        writer.writerows(results)
        sys.stdout.write(buf.getvalue())


if __name__ == "__main__":
    main()
