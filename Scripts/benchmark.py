#!/usr/bin/env python3
"""
Throughput benchmark for SwiftSshVPN (execution plan N6).

Measures one path at a time, with N parallel flows that each download repeatedly for a fixed
time from one HTTP(S) target:

  vpn    plain connections, routed by the system: utun, hev, the app's SOCKS server, ssh
  socks  through the app's SOCKS5 port (skips utun and hev)
  http   through the app's HTTP CONNECT port

While the load runs, it samples CPU, memory and open files of the app, its ssh workers and hev,
and records the build commit, hev's hash and the number of ssh workers.

Examples (on the Mac, VPN connected):

  Scripts/benchmark.py --path vpn --flows 1,8,32 --label hotspot
  Scripts/benchmark.py --path socks --flows 1,8,32 --label hotspot
  Scripts/benchmark.py --self-test        # loopback mocks only; runs in CI

The default target is Cloudflare's speed test endpoint. Do not point the vpn path at the VPS's
own address: the app routes it outside the tunnel.
"""

import argparse
import json
import os
import re
import shutil
import socket
import ssl
import statistics
import subprocess
import sys
import threading
import time
from urllib.parse import urlsplit

# Vultr's Seoul looking-glass file: plain nginx in the same data centre as the VPS, so it
# measures the tunnel rather than the internet, and it does not rate-limit parallel downloads.
# Cloudflare's speed test answered 429 to 32 parallel flows (bench1). Pass --url for a target
# near another VPS.
DEFAULT_URL = "https://sel-kor-ping.vultr.com/vultr.com.100MB.bin"
USER_AGENT = "swiftsshvpn-benchmark/2"

# CA bundles to try when Python's own store is empty, as with python.org's macOS installer
# before "Install Certificates.command" is run. macOS keeps a PEM bundle at /etc/ssl/cert.pem.
SYSTEM_CA_BUNDLES = ["/etc/ssl/cert.pem", "/private/etc/ssl/cert.pem"]

_tls = {"context": None, "verify": True, "ca_source": None}


def tls_context():
    """One TLS context for every request. Loads a CA bundle when Python's default store is empty."""
    if _tls["context"] is not None:
        return _tls["context"]
    ctx = ssl.create_default_context()
    if not _tls["verify"]:
        ctx.check_hostname = False
        ctx.verify_mode = ssl.CERT_NONE
        _tls["ca_source"] = "not verified (--insecure)"
    elif ctx.cert_store_stats().get("x509_ca", 0) > 0:
        _tls["ca_source"] = "python default"
    else:
        # Certificates in a CA directory load lazily and count as 0 here, so adding a bundle
        # is harmless when the default store is fine after all.
        candidates = []
        try:
            import certifi  # optional
            candidates.append(certifi.where())
        except Exception:
            pass
        candidates += SYSTEM_CA_BUNDLES
        _tls["ca_source"] = "python default (no certificates counted)"
        for path in candidates:
            try:
                ctx.load_verify_locations(cafile=path)
                _tls["ca_source"] = path
                break
            except Exception:
                continue
    _tls["context"] = ctx
    return ctx


CERT_HINT = (
    "Python could not verify the HTTPS certificate. Either run \"Install Certificates.command\" "
    "in /Applications/Python 3.x/, or `pip install certifi` for the python3 you use, or add "
    "--insecure (it skips verification and does not change the throughput)."
)


# ------------------------------------------------------------------------------------------
# Framing


class ProtocolError(Exception):
    pass


def recv_exact(sock, n):
    """Reads exactly n bytes, however the peer splits them."""
    buf = bytearray()
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            raise ProtocolError(f"connection closed after {len(buf)} of {n} bytes")
        buf.extend(chunk)
    return bytes(buf)


def socks5_connect(sock, host, port):
    """RFC 1928 CONNECT without authentication. Reads the reply by its address type."""
    sock.sendall(b"\x05\x01\x00")
    ver, method = recv_exact(sock, 2)
    if ver != 5 or method != 0:
        raise ProtocolError(f"SOCKS5 greeting rejected (version {ver}, method {method})")
    try:
        addr = socket.inet_pton(socket.AF_INET, host)
        req = b"\x05\x01\x00\x01" + addr
    except OSError:
        try:
            addr = socket.inet_pton(socket.AF_INET6, host)
            req = b"\x05\x01\x00\x04" + addr
        except OSError:
            name = host.encode("idna")
            if len(name) > 255:
                raise ProtocolError("host name too long for SOCKS5")
            req = b"\x05\x01\x00\x03" + bytes([len(name)]) + name
    sock.sendall(req + port.to_bytes(2, "big"))
    ver, rep, _rsv, atyp = recv_exact(sock, 4)
    if ver != 5:
        raise ProtocolError(f"SOCKS5 reply version {ver}")
    if atyp == 1:
        recv_exact(sock, 4)
    elif atyp == 4:
        recv_exact(sock, 16)
    elif atyp == 3:
        recv_exact(sock, recv_exact(sock, 1)[0])
    else:
        raise ProtocolError(f"SOCKS5 reply address type {atyp}")
    recv_exact(sock, 2)
    if rep != 0:
        raise ProtocolError(f"SOCKS5 CONNECT failed with code {rep}")


def read_http_head(sock, limit=65536):
    """Reads an HTTP response head. Returns (status, headers, bytes already read past it)."""
    buf = bytearray()
    while b"\r\n\r\n" not in buf:
        if len(buf) > limit:
            raise ProtocolError("HTTP header too long")
        chunk = sock.recv(4096)
        if not chunk:
            raise ProtocolError("connection closed in the HTTP header")
        buf.extend(chunk)
    head, rest = bytes(buf).split(b"\r\n\r\n", 1)
    lines = head.decode("iso-8859-1").split("\r\n")
    m = re.match(r"HTTP/\d\.\d (\d{3})", lines[0])
    if not m:
        raise ProtocolError(f"bad HTTP status line {lines[0]!r}")
    headers = {}
    for line in lines[1:]:
        if ":" in line:
            k, v = line.split(":", 1)
            headers[k.strip().lower()] = v.strip()
    return int(m.group(1)), headers, rest


def http_connect(sock, host, port):
    target = f"[{host}]:{port}" if ":" in host else f"{host}:{port}"
    sock.sendall(f"CONNECT {target} HTTP/1.1\r\nHost: {target}\r\n\r\n".encode())
    status, _headers, rest = read_http_head(sock)
    if status != 200:
        raise ProtocolError(f"HTTP CONNECT failed with status {status}")
    if rest:
        raise ProtocolError("HTTP CONNECT proxy sent data before the tunnel was used")


# ------------------------------------------------------------------------------------------
# Flows


class Target:
    def __init__(self, url):
        parts = urlsplit(url)
        if parts.scheme not in ("http", "https"):
            raise ValueError("the target URL must be http or https")
        self.url = url
        self.tls = parts.scheme == "https"
        self.host = parts.hostname
        self.port = parts.port or (443 if self.tls else 80)
        self.request_path = (parts.path or "/") + (f"?{parts.query}" if parts.query else "")


def open_connection(path, proxy_port, target, timeout):
    """A connected socket to the target over the chosen path, TLS-wrapped if needed."""
    if path == "vpn":
        sock = socket.create_connection((target.host, target.port), timeout=timeout)
    else:
        sock = socket.create_connection(("127.0.0.1", proxy_port), timeout=timeout)
        try:
            if path == "socks":
                socks5_connect(sock, target.host, target.port)
            else:
                http_connect(sock, target.host, target.port)
        except Exception:
            sock.close()
            raise
    sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    if target.tls:
        sock = tls_context().wrap_socket(sock, server_hostname=target.host)
    return sock


def download_once(path, proxy_port, target, deadline, timeout, on_bytes):
    """
    One GET on a new connection. Counts body bytes through on_bytes as they arrive.
    Returns (time to first body byte in ms or None, body bytes, complete). Stops early at
    the deadline. A body shorter than Content-Length before the deadline is an error.
    """
    t0 = time.perf_counter()
    sock = open_connection(path, proxy_port, target, timeout)
    try:
        sock.sendall(
            (
                f"GET {target.request_path} HTTP/1.1\r\nHost: {target.host}\r\n"
                f"User-Agent: {USER_AGENT}\r\nAccept-Encoding: identity\r\nConnection: close\r\n\r\n"
            ).encode()
        )
        status, headers, rest = read_http_head(sock)
        if status == 429:
            raise ProtocolError("HTTP status 429: the target is rate-limiting; wait, or use --url with another server")
        if status != 200:
            raise ProtocolError(f"HTTP status {status}")
        if "content-length" not in headers:
            raise ProtocolError("no Content-Length, so a short body could not be detected")
        expected = int(headers["content-length"])
        got = 0
        ttfb = None
        if rest:
            ttfb = (time.perf_counter() - t0) * 1000.0
            got += len(rest)
            on_bytes(len(rest))
        while got < expected:
            if time.perf_counter() >= deadline:
                return ttfb, got, False
            chunk = sock.recv(min(262144, expected - got))
            if not chunk:
                raise ProtocolError(f"body ended after {got} of {expected} bytes")
            if ttfb is None:
                ttfb = (time.perf_counter() - t0) * 1000.0
            got += len(chunk)
            on_bytes(len(chunk))
        return ttfb, got, True
    finally:
        sock.close()


class LoadCounters:
    def __init__(self):
        self.lock = threading.Lock()
        self.bytes = 0
        self.requests = 0
        self.complete = 0
        self.errors = []
        self.ttfb_ms = []

    def add_bytes(self, n):
        with self.lock:
            self.bytes += n


def flow_loop(path, proxy_port, target, deadline, timeout, counters):
    while time.perf_counter() < deadline:
        try:
            ttfb, _got, complete = download_once(path, proxy_port, target, deadline, timeout, counters.add_bytes)
            with counters.lock:
                counters.requests += 1
                counters.complete += 1 if complete else 0
                if ttfb is not None:
                    counters.ttfb_ms.append(ttfb)
        except Exception as e:  # noqa: BLE001 - every failure is counted and reported
            with counters.lock:
                counters.requests += 1
                counters.errors.append(f"{type(e).__name__}: {e}")
            # A failing path should not spin, and a rate-limiting target needs a real pause.
            time.sleep(5.0 if "429" in str(e) else 0.2)


def percentile(values, pct):
    if not values:
        return None
    s = sorted(values)
    idx = (len(s) - 1) * (pct / 100.0)
    lo = int(idx)
    hi = min(lo + 1, len(s) - 1)
    return s[lo] + (s[hi] - s[lo]) * (idx - lo)


# ------------------------------------------------------------------------------------------
# Process sampling (macOS; degrades to nothing elsewhere)


def list_processes():
    try:
        out = subprocess.check_output(
            ["ps", "-A", "-o", "pid=,%cpu=,rss=,args="], text=True, stderr=subprocess.DEVNULL
        )
    except Exception:
        return []
    procs = []
    for line in out.splitlines():
        parts = line.strip().split(None, 3)
        if len(parts) < 4:
            continue
        try:
            procs.append((int(parts[0]), float(parts[1]), int(parts[2]), parts[3]))
        except ValueError:
            continue
    return procs


def classify(args):
    exe = args.split(" ", 1)[0]
    if exe.endswith("/hev-socks5-tunnel") or exe == "hev-socks5-tunnel":
        return "hev"
    if exe.endswith("/Contents/MacOS/SwiftSshVPN"):
        return "app"
    if os.path.basename(exe) == "ssh" and re.search(r"(^| )-D ?127\.0\.0\.1:\d+", args):
        return "ssh"
    return None


def open_files(pid, use_sudo):
    if not shutil.which("lsof"):
        return None
    cmd = (["sudo", "-n"] if use_sudo else []) + ["lsof", "-nP", "-p", str(pid)]
    try:
        out = subprocess.run(cmd, capture_output=True, text=True, timeout=10).stdout
    except Exception:
        return None
    lines = out.strip().splitlines()
    return max(0, len(lines) - 1) if lines else None


class Sampler(threading.Thread):
    """Samples the app, ssh workers and hev once a second; open files every 5 s."""

    def __init__(self, sudo_lsof):
        super().__init__(daemon=True)
        self.sudo_lsof = sudo_lsof
        self.stop_event = threading.Event()
        self.samples = {g: {"cpu": [], "rss_kb": [], "fds": [], "count": []} for g in ("app", "ssh", "hev")}

    def run(self):
        tick = 0
        while not self.stop_event.is_set():
            groups = {"app": [], "ssh": [], "hev": []}
            for pid, cpu, rss, args in list_processes():
                g = classify(args)
                if g:
                    groups[g].append((pid, cpu, rss))
            for g, members in groups.items():
                s = self.samples[g]
                s["count"].append(len(members))
                if not members:
                    continue
                s["cpu"].append(sum(m[1] for m in members))
                s["rss_kb"].append(sum(m[2] for m in members))
                if tick % 5 == 0:
                    fds = [open_files(m[0], self.sudo_lsof and g == "hev") for m in members]
                    if all(f is not None for f in fds):
                        s["fds"].append(sum(fds))
            tick += 1
            self.stop_event.wait(1.0)

    def summary(self):
        out = {}
        for g, s in self.samples.items():
            out[g] = {
                "processes": max(s["count"]) if s["count"] else 0,
                "cpu_avg_percent": round(statistics.mean(s["cpu"]), 1) if s["cpu"] else None,
                "cpu_max_percent": round(max(s["cpu"]), 1) if s["cpu"] else None,
                "rss_max_mb": round(max(s["rss_kb"]) / 1024.0, 1) if s["rss_kb"] else None,
                "open_files_max": max(s["fds"]) if s["fds"] else None,
            }
        return out


def environment(label):
    """Build commit, hev hash, ssh worker count and uplink interface."""
    env = {"label": label, "build": None, "hev_sha256": None, "ssh_workers": 0, "interface": None}
    for _pid, _cpu, _rss, args in list_processes():
        g = classify(args)
        exe = args.split(" ", 1)[0]
        if g == "app" and env["build"] is None:
            plist = os.path.join(os.path.dirname(os.path.dirname(exe)), "Info.plist")
            try:
                env["build"] = subprocess.check_output(
                    ["plutil", "-extract", "SwiftSshVPNGitCommit", "raw", "-o", "-", plist],
                    text=True, stderr=subprocess.DEVNULL,
                ).strip()
            except Exception:
                pass
        elif g == "hev" and env["hev_sha256"] is None:
            try:
                out = subprocess.check_output(["shasum", "-a", "256", exe], text=True, stderr=subprocess.DEVNULL)
                env["hev_sha256"] = out.split()[0][:16]
            except Exception:
                pass
        elif g == "ssh":
            env["ssh_workers"] += 1
    try:
        out = subprocess.check_output(["route", "-n", "get", "1.1.1.1"], text=True, stderr=subprocess.DEVNULL)
        m = re.search(r"interface:\s*(\S+)", out)
        env["interface"] = m.group(1) if m else None
    except Exception:
        pass
    return env


# ------------------------------------------------------------------------------------------
# Runs


def run_load(path, proxy_port, target, flows, duration, timeout, sampler=None):
    counters = LoadCounters()
    deadline = time.perf_counter() + duration
    start = time.perf_counter()
    started_at = time.strftime("%H:%M:%S")
    if sampler:
        sampler.start()
    # Mbps in each second of the run, to tell a steady rate from one that collapses midway.
    timeline = []
    timeline_stop = threading.Event()

    def watch():
        last = 0
        mark = time.perf_counter()
        while True:
            stopped = timeline_stop.wait(1.0)
            with counters.lock:
                now = counters.bytes
            t = time.perf_counter()
            # The last, partial second counts at its own length, and is kept when it is the
            # only one (a run shorter than a second).
            if not stopped or now > last or not timeline:
                timeline.append(round((now - last) * 8.0 / max(0.001, t - mark) / 1_000_000.0, 1))
            last, mark = now, t
            if stopped:
                return

    watcher = threading.Thread(target=watch, daemon=True)
    watcher.start()
    threads = [
        threading.Thread(target=flow_loop, args=(path, proxy_port, target, deadline, timeout, counters), daemon=True)
        for _ in range(flows)
    ]
    for t in threads:
        t.start()
    for t in threads:
        t.join(duration + timeout + 5)
    elapsed = max(0.001, time.perf_counter() - start)
    timeline_stop.set()
    watcher.join(2)
    if sampler:
        sampler.stop_event.set()
        sampler.join(15)
    errors = counters.errors
    result = {
        "path": path,
        "flows": flows,
        "started_at": started_at,
        "seconds": round(elapsed, 2),
        "mbps": round(counters.bytes * 8.0 / elapsed / 1_000_000.0, 2),
        "bytes": counters.bytes,
        "requests": counters.requests,
        "complete_downloads": counters.complete,
        "errors": len(errors),
        "first_errors": sorted(set(errors))[:3],
        "ttfb_p50_ms": round(percentile(counters.ttfb_ms, 50), 1) if counters.ttfb_ms else None,
        "ttfb_p95_ms": round(percentile(counters.ttfb_ms, 95), 1) if counters.ttfb_ms else None,
        "mbps_per_second": timeline,
    }
    if sampler:
        result["processes"] = sampler.summary()
    return result


def print_row(r, out=sys.stderr):
    procs = r.get("processes", {})

    def cpu(g):
        v = procs.get(g, {}).get("cpu_avg_percent")
        return "-" if v is None else f"{v:.0f}%"

    print(
        f"{r['path']:5} {r['flows']:3} flows  {r['mbps']:8.2f} Mbps  "
        f"ttfb p50 {r['ttfb_p50_ms'] or '-'} ms p95 {r['ttfb_p95_ms'] or '-'} ms  "
        f"errors {r['errors']}/{r['requests']}  cpu app {cpu('app')} ssh {cpu('ssh')} hev {cpu('hev')}",
        file=out,
    )
    for e in r["first_errors"]:
        print(f"      error: {e}", file=out)


def preflight(path, port, target, timeout):
    """One request before the runs. Returns None when it worked, else a message."""
    retried = False
    rate_limit_waits = 0
    while True:
        try:
            download_once(path, port, target, time.perf_counter() + 3.0, timeout, lambda _n: None)
            return None
        except ssl.SSLCertVerificationError as e:
            # Python's store may hold certificates but not the right root (a stale bundle, or
            # SSL_CERT_FILE pointing elsewhere): add macOS's bundle once and try again.
            if not retried and _tls["context"] is not None:
                retried = True
                for bundle in SYSTEM_CA_BUNDLES:
                    try:
                        _tls["context"].load_verify_locations(cafile=bundle)
                        _tls["ca_source"] = f"{_tls['ca_source']} + {bundle}"
                        break
                    except Exception:
                        continue
                else:
                    return f"{type(e).__name__}: {e}\n      {CERT_HINT}"
                continue
            return f"{type(e).__name__}: {e}\n      {CERT_HINT}"
        except ProtocolError as e:
            if "429" in str(e) and rate_limit_waits < 2:
                rate_limit_waits += 1
                print(f"WAIT  the target answered 429 (rate-limiting); trying again in 60 s", file=sys.stderr)
                time.sleep(60)
                continue
            return f"{type(e).__name__}: {e}"
        except Exception as e:
            return f"{type(e).__name__}: {e}"


def live(args):
    target = Target(args.url)
    port = args.proxy_port or {"socks": 1088, "http": 1089}.get(args.path)
    _tls["verify"] = not args.insecure
    env = environment(args.label)
    if target.tls:
        tls_context()
        env["tls_ca"] = _tls["ca_source"]
    env["python"] = sys.executable
    print(
        f"build {env['build'] or 'unknown'} · hev {env['hev_sha256'] or 'unknown'} · "
        f"ssh workers {env['ssh_workers']} · via {env['interface'] or 'unknown'} · {args.path} path · {target.host}",
        file=sys.stderr,
    )
    if args.path == "vpn" and env["interface"] and not env["interface"].startswith("utun"):
        print(f"WARN  1.1.1.1 routes via {env['interface']}, not a tunnel: is Full VPN connected?", file=sys.stderr)
    problem = preflight(args.path, port, target, args.timeout)
    if problem:
        print(f"FAIL  the first request failed, so no runs were made:\n      {problem}", file=sys.stderr)
        return 2
    if target.tls:
        env["tls_ca"] = _tls["ca_source"]
    if args.warmup > 0:
        run_load(args.path, port, target, 1, args.warmup, args.timeout)
    results = []
    for flows in [int(x) for x in args.flows.split(",") if x.strip()]:
        r = run_load(args.path, port, target, flows, args.duration, args.timeout, Sampler(args.sudo_lsof))
        print_row(r)
        results.append(r)
        if args.pause > 0:
            time.sleep(args.pause)
    report = {"environment": env, "target": target.url, "duration": args.duration, "results": results}
    text = json.dumps(report, indent=2)
    if args.json:
        with open(args.json, "w") as f:
            f.write(text + "\n")
        print(f"Saved {args.json}", file=sys.stderr)
    else:
        print(text)
    return 0 if all(r["bytes"] > 0 for r in results) else 1


# ------------------------------------------------------------------------------------------
# Self-test: loopback mocks that split every reply, so the framing is exercised


def _serve_forever(listener, handler):
    def loop():
        while True:
            try:
                conn, _ = listener.accept()
            except OSError:
                return
            threading.Thread(target=handler, args=(conn,), daemon=True).start()

    threading.Thread(target=loop, daemon=True).start()


def _listener():
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind(("127.0.0.1", 0))
    s.listen(256)
    return s


def _send_split(conn, data):
    """Sends data one byte at a time, as a slow or segmenting peer might."""
    for b in data:
        conn.sendall(bytes([b]))
        time.sleep(0.001)


class MockHttpTarget:
    """Serves GET /__down?bytes=N with Content-Length; short=True sends half the body."""

    def __init__(self, short=False):
        self.short = short
        self.sock = _listener()
        self.port = self.sock.getsockname()[1]
        _serve_forever(self.sock, self._handle)

    def _handle(self, conn):
        try:
            conn.settimeout(10)
            req = b""
            while b"\r\n\r\n" not in req:
                chunk = conn.recv(4096)
                if not chunk:
                    return
                req += chunk
            m = re.search(rb"bytes=(\d+)", req)
            n = int(m.group(1)) if m else 65536
            conn.sendall(f"HTTP/1.1 200 OK\r\nContent-Length: {n}\r\nConnection: close\r\n\r\n".encode())
            body = b"x" * (n // 2 if self.short else n)
            conn.sendall(body)
        except OSError:
            pass
        finally:
            conn.close()

    def close(self):
        self.sock.close()


def _pipe(a, b):
    def one(src, dst):
        try:
            while True:
                d = src.recv(65536)
                if not d:
                    break
                dst.sendall(d)
        except OSError:
            pass
        finally:
            for s in (src, dst):
                try:
                    s.shutdown(socket.SHUT_RDWR)
                except OSError:
                    pass

    t = threading.Thread(target=one, args=(b, a), daemon=True)
    t.start()
    one(a, b)
    t.join(5)
    a.close()
    b.close()


class MockSocks5Proxy:
    """SOCKS5 CONNECT proxy whose replies name a domain (ATYP 3) and arrive one byte at a time."""

    def __init__(self):
        self.sock = _listener()
        self.port = self.sock.getsockname()[1]
        _serve_forever(self.sock, self._handle)

    def _handle(self, cli):
        try:
            cli.settimeout(10)
            ver, nmethods = recv_exact(cli, 2)
            recv_exact(cli, nmethods)
            _send_split(cli, b"\x05\x00")
            _ver, cmd, _rsv, atyp = recv_exact(cli, 4)
            if atyp == 1:
                host = socket.inet_ntoa(recv_exact(cli, 4))
            elif atyp == 3:
                host = recv_exact(cli, recv_exact(cli, 1)[0]).decode()
            else:
                host = socket.inet_ntop(socket.AF_INET6, recv_exact(cli, 16))
            port = int.from_bytes(recv_exact(cli, 2), "big")
            up = socket.create_connection((host, port), timeout=5)
            bound = b"proxy.invalid"
            _send_split(cli, b"\x05\x00\x00\x03" + bytes([len(bound)]) + bound + b"\x04\x38")
            cli.settimeout(None)
            _pipe(cli, up)
        except (OSError, ProtocolError):
            cli.close()

    def close(self):
        self.sock.close()


class MockHttpConnectProxy:
    def __init__(self):
        self.sock = _listener()
        self.port = self.sock.getsockname()[1]
        _serve_forever(self.sock, self._handle)

    def _handle(self, cli):
        try:
            cli.settimeout(10)
            head = b""
            while b"\r\n\r\n" not in head:
                chunk = cli.recv(1)
                if not chunk:
                    return
                head += chunk
            m = re.match(rb"CONNECT ([^:\s]+):(\d+) ", head)
            up = socket.create_connection((m.group(1).decode(), int(m.group(2))), timeout=5)
            _send_split(cli, b"HTTP/1.1 200 Connection established\r\n\r\n")
            cli.settimeout(None)
            _pipe(cli, up)
        except (OSError, AttributeError):
            cli.close()

    def close(self):
        self.sock.close()


def self_test():
    failures = []

    def check(cond, message):
        print(("PASS  " if cond else "FAIL  ") + message, file=sys.stderr)
        if not cond:
            failures.append(message)

    target = MockHttpTarget()
    socks = MockSocks5Proxy()
    connect = MockHttpConnectProxy()
    short = MockHttpTarget(short=True)
    try:
        url = f"http://127.0.0.1:{target.port}/__down?bytes=200000"
        for path, port in (("vpn", None), ("socks", socks.port), ("http", connect.port)):
            for flows in (1, 4):
                r = run_load(path, port, Target(url), flows, 1.0, 5.0)
                print_row(r)
                check(r["errors"] == 0, f"{path} with {flows} flow(s): no errors")
                check(r["complete_downloads"] >= flows, f"{path} with {flows} flow(s): whole bodies arrived")
                check(r["bytes"] >= 200000 * r["complete_downloads"], f"{path} with {flows} flow(s): byte count matches")
                check(len(r["mbps_per_second"]) >= 1, f"{path} with {flows} flow(s): a per-second rate is recorded")
        # A body shorter than Content-Length must count as an error, not as throughput.
        r = run_load("socks", socks.port, Target(f"http://127.0.0.1:{short.port}/__down?bytes=100000"), 1, 0.5, 5.0)
        check(r["errors"] > 0 and r["complete_downloads"] == 0, "a short body is an error")
        # A refused CONNECT is reported, with the proxy's code.
        dead = _listener()
        dead_port = dead.getsockname()[1]
        dead.close()
        r = run_load("socks", socks.port, Target(f"http://127.0.0.1:{dead_port}/"), 1, 0.3, 2.0)
        check(r["errors"] > 0 and r["bytes"] == 0, "an unreachable target is an error")
        # The live run stops before any run when its first request fails.
        problem = preflight("socks", socks.port, Target(f"http://127.0.0.1:{dead_port}/"), 2.0)
        check(problem is not None, "a failing first request stops the benchmark")
        check(preflight("socks", socks.port, Target(url), 5.0) is None, "a working first request passes")
        _tls["context"] = None
        tls_context()
        check(_tls["ca_source"] is not None, f"a CA source is chosen ({_tls['ca_source']})")
        check(classify("/Applications/SwiftSshVPN.app/Contents/MacOS/SwiftSshVPN") == "app", "the app process is recognised")
        check(classify("/usr/bin/ssh -N -D 127.0.0.1:52098 -o X=1 root@host") == "ssh", "an ssh worker is recognised")
        check(classify("/usr/bin/ssh root@host") is None, "an interactive ssh is not a worker")
        check(classify("/Applications/SwiftSshVPN.app/Contents/Resources/hev-socks5-tunnel /tmp/c.yml") == "hev", "hev is recognised")
    finally:
        for s in (target, socks, connect, short):
            s.close()
    print(f"Result: {'FAILED' if failures else 'all checks passed'}", file=sys.stderr)
    return 1 if failures else 0


def main():
    p = argparse.ArgumentParser(description="SwiftSshVPN throughput benchmark (plan N6)")
    p.add_argument("--self-test", action="store_true", help="loopback mocks only; no VPN needed")
    p.add_argument("--path", choices=["vpn", "socks", "http"], default="vpn",
                   help="vpn: system routing through utun and hev; socks/http: the app's proxy ports")
    p.add_argument("--proxy-port", type=int, help="SOCKS (default 1088) or HTTP (default 1089) port")
    p.add_argument("--url", default=DEFAULT_URL, help="HTTP(S) URL that returns a body with Content-Length")
    p.add_argument("--flows", default="1,8,32", help="comma-separated parallel flow counts, one run each")
    p.add_argument("--duration", type=float, default=20.0, help="seconds per run")
    p.add_argument("--warmup", type=float, default=3.0, help="seconds of one flow before the first run")
    p.add_argument("--pause", type=float, default=3.0, help="seconds between runs")
    p.add_argument("--timeout", type=float, default=15.0, help="connect and read timeout per request")
    p.add_argument("--label", default="", help="free text recorded with the results, such as the network")
    p.add_argument("--json", help="write the report here instead of stdout")
    p.add_argument("--insecure", action="store_true",
                   help="skip HTTPS certificate checks (when Python has no CA certificates)")
    p.add_argument("--sudo-lsof", action="store_true", help="count hev's open files with sudo -n lsof")
    args = p.parse_args()
    if args.self_test:
        return self_test()
    return live(args)


if __name__ == "__main__":
    sys.exit(main())
