# Sprint 10 Mac validation (worker identity and drain)

Sprint 10 implements N7 of the [execution plan](ssh-vpn-stability-comprehensive-execution-plan.md): traffic identity and drain policy.

## What changed

**Worker identity (`OpenSshPortPool` in `Socks5Dialer.swift`).**
- **The problem:** a replacement ssh worker can reuse the port number of the one it replaced. Before, some results were recorded by port alone: upstream progress, stalls after CONNECT, DNS stalls, and every dial from the SOCKS, HTTP, DNS, udpgw and port-forward paths. A late result for the old worker could therefore count against, or clear, the new one.
- **The fix:**
  - Workers are now chosen as a `PoolWorker`: port plus registration generation, read under one lock (`nextWorker`, `dnsWorker`).
  - Every dial, progress, stall and DNS-stall result carries that generation. A result for an old generation is ignored.
  - The liveness probe reads the port and generation together too.

**Dials in progress count as load.** The flow lease is now taken when the dial starts, not when it succeeds. A burst of new flows then spreads over the workers, instead of each picking the one that looked idle. Every failure path ends the lease, and a retry on another worker takes a new one.

**Drain by evidence, not a fixed 0.4 s.**
- **Before:** after a pool refresh, retired workers were closed 0.4 s later (1.5 s after sleep). That cut downloads on a path that still worked, for example when a refresh followed failed probes.
- **Now:**
  - Each flow reports, at most twice a second, that it received data.
  - After the same 0.4 s or 1.5 s, a retired worker whose flows received data within the last second keeps draining, until its flows end or 15 s pass.
  - A worker on a dead path receives nothing, so it still closes at 0.4 s. Its apps reconnect through the fresh workers as quickly as before.
- **Logging:**
  - A drain longer than the grace is logged as `[ssh] retired workers drained for N s while their flows still received data`.
  - Every drain records a `pool_retired_drained` event with its duration and the flows left.

## What to run

This branch now includes Sprint 11 (merged into `main` as #18), so round 10 also runs with the lower idle CPU. The app is rebuilt, so the first connect asks for the admin password once to re-authorize the helper.

1. Quit SwiftSshVPN, then build and open the app from this branch:
   ```
   git fetch
   git checkout sprint10/worker-identity
   git pull
   ./build-app.sh
   open build/SwiftSshVPN.app
   ```
   `./build-app.sh` ends with `(commit <7 characters>)`; that build is the one to test.
2. Connect in Full VPN mode with 2 workers (the Recommended profile), then start the soak and leave it running through step 3:
   ```
   sudo -v
   Scripts/mac-validate.sh soak 60
   ```
3. **Drain checks**, a few minutes apart. Each starts a fresh large download in a second Terminal window, and then does one thing within about 10 s, while it runs. Note the time of each.
   ```
   date +%T; curl --fail -o /dev/null --max-time 90 'https://sin-speed.hetzner.com/1GB.bin'; date +%T
   ```
   curl's progress line shows the current speed. A cut connection ends it early with an error such as `curl: (56)` or `curl: (18)`. A download that survives runs the full 90 s and ends with `curl: (28) Operation timed out after 90000 milliseconds`, or reaches 100% first. (Cloudflare's `__down` endpoint now refuses more than about 50 MB with a 403 and a one-byte body, so it no longer works for this.)
   1. **A second network while the first stays up:** on Wi-Fi, plug the iPhone in by USB with Personal Hotspot on (or connect an Ethernet adapter). The Wi-Fi path keeps working, so this is the case the change is for. Unplug it again before the next check.
   2. **A hotspot switch:** switch Wi-Fi between the two iPhone hotspots. The old path dies here.
   3. **Sleep:** sleep the Mac for a minute, then wake it.
   4. **Reconnect:** disconnect and connect again from the menu bar. Connecting pauses the Tailscale exit node and refreshes the pool, as in round 11c.
4. After the soak ends: export a support bundle from the **Diagnostics** tab (**Export Support Bundle…**, a `.json` file; not the Logs tab's Export), disconnect, and run `Scripts/mac-validate.sh cleanup`.
5. Put the soak files, the support bundle, the cleanup report and `logs/disconnects.log` in `test_results/round10/`, with the times from step 3.

Expected:
- **Second network (3.1):** the download continues, and the log shows `[ssh] retired workers drained for N s while their flows still received data`.
- **Hotspot switch and sleep (3.2, 3.3):** curl stops with an error, as before. No drain message, or one under about 1.5 s. Recovery as in round 11b: 4 to 8 s after a switch.
- **Reconnect (3.4):** connected again within about 10 s, as in round 11c.
- **Soak:** every sample passes outside the moments of the checks; no worker changes except at the checks.
- **Support bundle:** a `pool_retired_drained` event for each refresh, each at most 15 s; `udpRelayQueueDrops` and `udpTruncatedDatagrams` still 0.

## Results

| Date | Build | Check | Result | Notes |
|---|---|---|---|---|
| | (this branch) | Round 10: drain, soak | Not yet run | |
