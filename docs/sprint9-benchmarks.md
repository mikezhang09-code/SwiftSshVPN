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

The default target is a 100 MB file on Vultr's Seoul looking-glass server, in the same data centre as the VPS, so the numbers measure the tunnel rather than the internet beyond the VPS. Bench1's first runs used Cloudflare's speed test, which answered `429` (rate-limited) to 32 parallel flows. Do not use the VPS's own address as the target: Full VPN routes it outside the tunnel. For a VPS elsewhere, pass `--url` with a large download near it that sends a `Content-Length`. If the first request gets `429`, the script waits 60 s and tries again, twice at most.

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

## Bench1, first attempts

The first attempt ran all 12 reports, on two hotspots with 1, 2 and 4 workers. Every request failed with `CERTIFICATE_VERIFY_FAILED`: the Python that ran the script had no CA certificates. No throughput was measured. The script now finds macOS's certificates itself, and stops after the first failed request instead of running every load.

The second attempt measured 1 worker on hotspot 2: 29 Mbps with 1 flow and 84 Mbps with 8. Cloudflare then answered `429` to most of the 32 flows, and the `socks` run that followed stopped at its first request for the same reason. The default target is now Vultr's Seoul file.

The reports did show one thing. The app averaged about 30% CPU in every run: with a single flow making about two failed TLS handshakes a second, and also at 84 Mbps. A cost that does not follow the load is most likely not the data path. Sprint 11's `mac-validate.sh idle` should show whether the app costs this much while idle.

## Bench1 findings

The third attempt ran all 12 reports against Vultr's Seoul file, on two hotspots with 1, 2 and 4 workers, on build `263124f`. Every request succeeded except 16 timeouts in one run. The runs downloaded about 4.9 GB in all.

**Mbps, `vpn` path (1 / 8 / 32 flows):**

| Workers | Hotspot 1 | Hotspot 2 |
|---|---|---|
| 1 | 92 / 180 / 232 | 70 / 92 / 98 |
| 2 | 107 / 12 / 4 | 60 / 90 / 67 |
| 4 | 10 / 54 / 7 | 14 / 8 / 12 |

**Mbps, `socks` path (1 / 8 / 32 flows):**

| Workers | Hotspot 1 | Hotspot 2 |
|---|---|---|
| 1 | 42 / 59 / 71 | 58 / 105 / 102 |
| 2 | 38 / 5 / 6 | 41 / 20 / 18 |
| 4 | 45 / 44 / 10 | 49 / 21 / 4 |

**What the numbers show.**
- **One worker was the fastest every time.** It reached 232 Mbps (32 flows, hotspot 1). With 1 worker, more flows helped, as they should.
- **With 2 or 4 workers, throughput often collapsed** to 4 to 20 Mbps. In those runs the ssh workers and hev used about 1% CPU, so nothing on the Mac was the limit: data was not arriving.
- **hev is not the limit.** Its CPU stayed under 16% at 232 Mbps. `vpn` and `socks` gave similar numbers when the network was steady (hotspot 2, 1 worker).
- **The app used about 30% CPU in every run,** from about 4 Mbps to 232 Mbps. That cost does not follow the load, so it is probably not the data path.

**Why it is not yet a verdict on workers.** Each hotspot ran 1 worker first, then 2, then 4, so the worker count moved together with time and with how much had been downloaded. Two readings fit:
- **The pool:** something in the app slows down with more than one worker.
- **The network:** the carrier or the border throttles SSH connections after sustained heavy traffic, and later runs paid for the earlier ones. Fresh connections often started fast (2 workers, 1 flow: 107 Mbps) and then fell in the 8- and 32-flow runs, which fits this reading. So does hotspot 2's 1-worker run, fast again on another network.

**Script changes for the next run.** Each run now records its start time (`started_at`) and its Mbps for every second (`mbps_per_second`), so a collapse mid-run is visible.

## Bench1b: what to run

To separate the two readings, run the worker counts out of order, on one hotspot, with fewer bytes (about 1 GB in all at 100 Mbps):

1. `git pull`. No rebuild is needed.
2. For 4, then 1, then 4 workers again: disconnect, set the workers, connect, wait 20 s, then run
   ```
   Scripts/benchmark.py --path vpn --flows 8 --duration 30 --warmup 0 --label "hotspot, 4 workers, first" --json ~/Desktop/bench1b-w4-first.json
   ```
   with the label and file name changed to `1 worker` / `w1`, then `4 workers, second` / `w4-second`.
3. Wait at least 5 minutes between the runs, without other heavy downloads.
4. Put the three files in `test_results/bench1b/`.

Reading:
- **4 workers slow both times and 1 worker fast:** the pool has a problem with more than one worker. That is app work, and the default of 2 workers should change.
- **Fast at first and slower in each later run, whatever the worker count:** the network throttles sustained SSH traffic. Workers are not the issue.
- **All three fast:** bench1's slow runs came from the network at that time.

## Bench1b findings

Three `vpn` runs of 8 flows for 30 s on one hotspot, in the order 4, 1, 4 workers, about 10 minutes apart (07:48, 07:58, 08:07).

| Run | Workers | Mbps | Time to first byte (p50) | First 10 s, Mbps per second |
|---|---|---|---|---|
| 1 | 4 | 52.5 | 0.7 s | 42, 90, 67, 83, 45, 53, 34, 35, 36, 67 |
| 2 | 1 | 37.4 | 6.3 s | 0, 0, 0, 0, 6, 11, 14, 19, 22, 18 |
| 3 | 4 | 20.1 | 9.4 s | 0, 0, 0.5, 1, 1.3, 2, 2.5, 3.3, 2, 3.8 |

- **Worker count is not the cause.** 4 workers gave both the fastest run and the slowest. Each run was slower than the one before it, whatever the count.
- **The network got worse during the test.** Getting the first byte took 0.7 s, then 6.3 s, then 9.4 s. In runs 2 and 3 no data arrived for the first 3 to 4 s, and the rate then climbed slowly, over 20 s or more, to 50 to 60 Mbps. That is what TCP does on a path that is losing packets. The SSH workers and hev stayed under 4% CPU throughout, so the Mac was waiting for data.
- **Bench1's slow 2- and 4-worker runs** fit the same reading: they always came after the 1-worker run, when the network was likely worse.

**Conclusions for tuning.**
- Keep the default of 2 workers. Nothing here shows that more workers hurt or help; the network varies far more than any setting.
- hev is not a bottleneck: under 16% CPU at 232 Mbps (bench1).
- The app's own CPU, about 30% at any load, was found to come from SwiftUI updates and is fixed in Sprint 11.
- Comparing settings needs runs that alternate (A, B, A, B) at the same time of day, so a change in the network shows up as a difference between the two A runs.

## Results

| Date | Build | Network | Workers | vpn 1 / 8 / 32 flows (Mbps) | socks 1 / 8 / 32 flows (Mbps) | Notes |
|---|---|---|---|---|---|---|
| 2026-12-05 | `263124f` | Hotspots 1 and 2 | 1 / 2 / 4 | 1 worker: 92 / 180 / 232 and 70 / 92 / 98 | 1 worker: 42 / 59 / 71 and 58 / 105 / 102 | More workers were slower, often 4 to 20 Mbps with idle ssh and hev; order confounded with time (bench1b). App about 30% CPU at any load. |
| 2026-12-06 | `263124f` | Hotspot 1 | 4, 1, 4 (bench1b) | 52.5, 37.4, 20.1 (8 flows) | | Each run slower than the last whatever the workers; time to first byte 0.7, 6.3, 9.4 s. The network, not the pool. Keep 2 workers. |
