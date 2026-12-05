# Sprint 9: benchmarks (plan N6)

Sprint 9 implements N6 of the [execution plan](ssh-vpn-stability-comprehensive-execution-plan.md): a benchmark that measures the Full VPN path, so tuning can rest on numbers. It also removes the Multi-Queue switch, which did nothing on macOS.

## What changed

**`Scripts/benchmark.py` was rewritten.**
- **Paths:** it measures one path at a time, to one HTTP(S) target:
  - `vpn`: plain connections routed by macOS, through utun, hev, the app's SOCKS server and ssh. This is the path apps use in Full VPN mode.
  - `socks`: through the app's SOCKS5 port (1088). It skips utun and hev.
  - `http`: through the app's HTTP CONNECT port (1089).
- **Load:** each run uses N parallel flows for a fixed time (20 s by default), after a 3 s warm-up. Each flow downloads repeatedly on new connections.
- **Results per run:** total Mbps, time to first byte (p50 and p95), requests, complete downloads, and errors with the first few messages.
- **Process sampling:** during each run it samples, once a second, the CPU and memory of the app, its ssh workers and hev. It counts open files every 5 s; hev's needs `--sudo-lsof`, because hev runs as root.
- **Recorded with every report:** the app's build commit, the first 16 characters of hev's SHA-256, the number of ssh workers, the interface that 1.1.1.1 routes through, and your `--label`.
- **Framing fixes:**
  - SOCKS replies and HTTP headers are read exactly, however the peer splits them.
  - Every SOCKS reply address type is parsed.
  - A body shorter than its `Content-Length` counts as an error, not as throughput.
  - The old script also sampled its own process instead of the app's.
- **Certificates and a first request.**
  - If Python's own certificate store is empty, the script loads certifi's bundle when installed, else macOS's `/etc/ssl/cert.pem`. If the first request still fails certificate checks, it adds macOS's bundle and tries once more.
  - The script makes one request before the runs. If that fails, it prints why and stops, without writing a report.
  - `--insecure` skips certificate checks; it does not change the throughput.
  - The report records the Python used and where its certificates came from (`python`, `tls_ca`).
- **Self-test:** `--self-test` runs every path against loopback mocks that send their replies one byte at a time. CI now runs it.

**Multi-Queue switch.** It is no longer shown under **HEV utun Tuning**. hev ignores the setting on macOS: `hev_tunnel_open` in `hev-tunnel-macos.c` never reads it. The saved field stays, so existing profiles load unchanged.

## What to run

The default target is Cloudflare's speed test (`https://speed.cloudflare.com/__down?bytes=25000000`). Do not use the VPS's own address as the target: Full VPN routes it outside the tunnel. If Cloudflare answers `429`, it is rate-limiting; wait a few minutes, or pass `--url` with another large download that sends a `Content-Length`.

1. Build and open the app from this branch:
   ```
   git fetch
   git checkout sprint9/benchmarks
   ./build-app.sh
   open build/SwiftSshVPN.app
   ```
2. In the profile editor, set **SSH Tunnel Workers** to 1, save, and connect in Full VPN mode. Wait about 20 s.
3. Run both paths. Each takes about 75 s. Close other heavy downloads first.
   ```
   sudo -v
   Scripts/benchmark.py --path vpn   --label "hotspot, 1 worker" --sudo-lsof --json ~/Desktop/bench-vpn-w1.json
   Scripts/benchmark.py --path socks --label "hotspot, 1 worker" --sudo-lsof --json ~/Desktop/bench-socks-w1.json
   ```
4. Disconnect, set the workers to 2, reconnect, and repeat with `w2` in the file names. Then do the same with 4 workers and `w4`.
5. If you have time, repeat on home Wi-Fi with a different label.

Put the JSON files in `test_results/bench1/`.

If a command prints `FAIL  the first request failed`, follow the hint it prints. For a certificate error, adding `--insecure` is enough.

## How to read it

- **`vpn` against `socks` with the same worker count.** The gap is the cost of utun and hev. A small gap means hev's single thread is not the limit.
- **1 against 8 against 32 flows.** If Mbps stops rising while ssh's CPU is near 100% per worker, more workers should help. If it stops rising while hev's CPU is near 100%, hev's single thread is the limit (MiniMax's review point).
- **1, 2 and 4 workers.** This is the first setting to tune. Tune the TCP buffer and MTU only after it.
- **Time to first byte at 32 flows.** It shows queueing in the app or the workers.

## Bench1, first attempt

The first attempt ran all 12 reports, on two hotspots with 1, 2 and 4 workers. Every request failed with `CERTIFICATE_VERIFY_FAILED`: the Python that ran the script had no CA certificates. No throughput was measured. The script now finds macOS's certificates itself, and stops after the first failed request instead of running every load.

The reports did show one thing. The app averaged about 30% CPU in every run, even with a single flow making about two failed TLS handshakes a second. That is far more than that load explains. Sprint 11's `mac-validate.sh idle` should show whether the app costs this much while idle.

## Results

| Date | Build | Network | Workers | vpn 1 / 8 / 32 flows (Mbps) | socks 1 / 8 / 32 flows (Mbps) | Notes |
|---|---|---|---|---|---|---|
| | (this branch) | | | Not yet run | | |
