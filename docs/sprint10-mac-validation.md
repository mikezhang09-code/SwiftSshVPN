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

1. Build and open the app from this branch:
   ```
   git fetch
   git checkout sprint10/worker-identity
   ./build-app.sh
   open build/SwiftSshVPN.app
   ```
2. Connect in Full VPN mode with 2 workers, then run a soak:
   ```
   sudo -v
   Scripts/mac-validate.sh soak 60
   ```
3. **Drain check.** A refresh happens on a network change, on wake, and at connect when the app pauses a Tailscale exit node. Start a large download in a browser (for example `https://speed.cloudflare.com/__down?bytes=500000000`), then do each of these during a fresh download:
   - **If you have a second network that leaves the first one up** (an Ethernet adapter, or the iPhone on USB), connect it while on Wi-Fi. The old Wi-Fi path keeps working, so this is the case the change is for.
   - Switch Wi-Fi between home and the hotspot. The old path dies here.
   - Sleep the Mac for a minute and wake it.
4. Export a support bundle, disconnect, and run `Scripts/mac-validate.sh cleanup`. Put the files in `test_results/round10/`.

Expected:
- **A refresh while the old path still works (second network):** the download continues, and the log shows `retired workers drained for …`.
- **A network switch:** the download stops and the browser retries, as before. No drain message appears, or it reports under about 1.5 s.
- **Soak and switches:** no worse than round 8b.
- **Support bundle:** `pool_retired_drained` events, with durations of at most 15 s.

## Results

| Date | Build | Check | Result | Notes |
|---|---|---|---|---|
| | (this branch) | Round 10: drain, soak | Not yet run | |
