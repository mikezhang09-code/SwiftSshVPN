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

## Round 10 findings

Build `dc1554f`, 2026-12-06 17:02 to 18:07 (Mac local time), Full VPN with 2 workers, Wi-Fi on an iPhone hotspot (172.20.10.0/28) and, for some checks, home Wi-Fi (192.168.110.0/24).

**The checks, matched to the support bundle's events:**

| Time | Check | curl | What the bundle shows |
|---|---|---|---|
| 17:33:09 | USB iPhone plugged in (curl started after) | 7 attempts failed at once, `(35) Broken pipe`, to 17:34:31 | All workers exited at once; every reconnect failed with `Network is unreachable` while the path stayed `en0` via 172.20.10.1. Recovered at 17:34:58 only after a Wi-Fi change rebuilt the route (110 s). |
| 17:35:02 | Hotspot switch (done before curl) | 1 GB at 14.2 MB/s | Recovery only; the switch itself happened at 17:34:44. |
| 17:36:28 to 17:37:33 | Sleep 67 s; woke on home Wi-Fi | 27.8 MB in 90 s (slow home Wi-Fi) | Refresh to home Wi-Fi in 13.7 s; on wake a refresh, and **the retired workers drained for 2.5 s while their flows still received data (7 flows)**. |
| 17:39:58 to 17:40:08 | Disconnect and reconnect (before curl) | 485 MB in 90 s | Connected 10 s after the disconnect. |
| 17:51:44 | Hotspot switch during the download | reset at 17:51:49 | Fresh workers 5 s after the switch; retired workers closed after 0.5 s with 83 flows on a dead path, as designed. |
| 17:57:01 | USB iPhone plugged in during the download | reset at 17:57:01 | Same as 17:33: all workers exited, `Network is unreachable`. A route rebuild asked for an `address_not_available` at 17:57:14 let a reconnect through at 17:57:20, but the workers died again at 17:57:21 and reconnects failed for 68 s, until a manual reconnect at 17:58:29. |
| 18:02:10 | USB iPhone plugged in during the download | reset at 18:02:10 | The same: `Network is unreachable` for 41 s, until a manual reconnect at 18:02:54 (connected at 18:03:03; the refresh drained for 1.7 s with 17 flows). |

There was one more episode of this kind outside the checks: 17:08:56 to 17:10:46, with the same failure, also ended by a Wi-Fi change. Separately, at 17:12:39 the Mac went to sleep and woke on home Wi-Fi, and reconnects failed with `Network is unreachable` from 17:13:56 until a manual reconnect at 17:14:31.

**What went wrong.**
- The Sprint 10 check (a second network while the first keeps working) could not happen this way. Plugging the second iPhone in by USB broke the first path's route to the VPS: every ssh failed with ENETUNREACH. The path monitor and the helper still saw `en0` via 172.20.10.1 with the same address, so nothing rebuilt the route. (Both iPhones hand out 172.20.10.0/28, which looked like the cause; round 10b showed the same on home Wi-Fi, on another subnet.)
- The app treated `Network is unreachable` as "the local network is not ready" and kept retrying, but only `Can't assign requested address` asked the helper to rebuild the VPS route. After each manual reconnect the first ssh, sent before the helper adds the VPS route, worked at once, so the uplink itself was fine.

**Fix (`94e0a3b`).** `Network is unreachable` from ssh now asks the helper to rebuild the VPS route too, as `Can't assign requested address` does, at most once every 5 s. The helper deletes and re-adds the route and the physical bindings, which is what a manual reconnect did. The log shows `[helper] Asked the helper to rebuild bypass routes (SSH reconnect: network unreachable)` and the bundle a `route_refresh_requested` event with reason `network_unreachable`.

**What worked.**
- Drain by evidence: retired workers on a live path stayed while their flows received data (2.5 s after the wake, 1.7 s after a reconnect), and on a dead path closed at 0.5 s (66, 63 and 83 flows). Every `pool_retired_drained` event was at most 2.5 s.
- `udpRelayQueueDrops` and `udpTruncatedDatagrams` stayed 0; 133 UDP associations, all ended after their answer.
- Soak: 57 samples. The 7 without traffic were all in the episodes above; the 2 with the tunnel down were the manual reconnects.

## Round 10b: what to run

1. Quit SwiftSshVPN, then `git pull`, `./build-app.sh` and `open build/SwiftSshVPN.app`. The first connect asks for the admin password once.
2. Connect (Recommended profile, 2 workers), then `Scripts/mac-validate.sh soak 60`, left running through step 3.
3. Checks, a few minutes apart, each with the curl from step 3 above, noting the times:
   1. **Same-subnet USB (the failure in round 10):** Wi-Fi on iPhone A's hotspot, start curl, then plug in iPhone B by USB with its hotspot on. Do not reconnect by hand. Then unplug it, again without reconnecting.
   2. **A second network on another subnet (the Sprint 10 check):** Wi-Fi on home Wi-Fi, start curl, then plug in an iPhone by USB with its hotspot on. Note whether the soak's network column changes from `en0`. Unplug it again.
   3. **Sleep on one network:** start curl, sleep the Mac for a minute, wake it on the same Wi-Fi.
4. Export the support bundle, disconnect, run `Scripts/mac-validate.sh cleanup`, and upload everything to `test_results/round10b/`.

Expected:
- **3.1:** curl may still be cut, but the VPN comes back by itself within about 10 s, with `Asked the helper to rebuild bypass routes (SSH reconnect: network unreachable)` in the log. The same after unplugging.
- **3.2:** if macOS moves the default route to the USB iPhone, curl continues and the log shows `retired workers drained for N s`. If the network column stays on `en0`, macOS kept Wi-Fi first and nothing changes; note it.
- **3.3:** the VPN is back within about 10 s of the wake.

## Round 10b findings

Build `29c8636`, 2026-12-06 18:35 to 19:27. The first soak was cut short when Terminal quit at about 19:05; a second ran from 19:06 to 19:26. No manual reconnects during the checks.

| Time | Check | curl | What the bundle shows |
|---|---|---|---|
| 18:45:33 | USB iPhone B plugged in, Wi-Fi on iPhone A's hotspot | reset | All workers exited; `Network is unreachable`; route rebuild asked at 18:45:35; **recovered at 18:45:38 (4.8 s)**. The workers died once more at 18:45:52 and recovered in 5.7 s the same way. |
| 18:46:27 | iPhone B unplugged | reset | The same: rebuild asked at 18:46:29, **recovered in 5.8 s**. |
| 18:47 to 18:49 | Home Wi-Fi with a USB iPhone attached, then unplugged (a mis-run) | resets, failures to 18:49:54 | Moving to home Wi-Fi refreshed the pool in 12.7 s; then two liveness-probe escalations on the slow home Wi-Fi (13 s each), and `Network is unreachable` twice, recovered in 30 and 14 s. |
| 18:50:42 | USB iPhone plugged in on home Wi-Fi | reset | `Network is unreachable`, rebuild, recovered in 15.6 s; once more at 18:50:58 until the Wi-Fi went back to the hotspot (19 s). |
| 18:59:36 | USB iPhone plugged in on home Wi-Fi (repeat) | reset | Rebuild, recovered in 15.6 s; again at 18:59:56, 13.1 s. |
| 19:01:27 | USB iPhone unplugged on home Wi-Fi | reset | Rebuild, recovered in 8.9 s. |
| 19:07:49 to 19:09:07 | Sleep 84 s on home Wi-Fi | not reset; ran to its time limit, slow after the wake | On wake, fresh workers got `Network is unreachable`; rebuild asked at 19:09:08; fresh workers at 19:09:19 (12 s on home Wi-Fi). |

**The fix works.** Every `Network is unreachable` led to a `route_refresh_requested` event with reason `network_unreachable` and a reconnect within 5 to 16 s, where round 10 needed a manual reconnect.

**The cause is broader than the shared iPhone subnet.** Plugging in or unplugging a USB iPhone broke the VPS route on home Wi-Fi too (192.168.110.0/24), and so did a wake. The path never showed the USB interface as the uplink: macOS kept Wi-Fi first, so the Sprint 10 case of a second network taking over while the first still works never happened. The route itself fails, and ssh dies on its next write, so the download is cut either way; the rebuild only shortens the outage.

**Home Wi-Fi is slow on its own.** With no checks running, 5 of the 16 samples of the second soak failed and the traces that passed took 2 to 8 s, with the same two workers throughout; a fresh worker took 10 s to start. This is the home Wi-Fi's path to the VPS, not the app.

**Not yet tested directly:** the drain of retired workers whose old path still works while a new network takes over. Round 10 did show the drain itself: 2.5 s after a wake and 1.7 s after a reconnect on live paths, 0.5 s on dead ones.

## Results

| Date | Build | Check | Result | Notes |
|---|---|---|---|---|
| 2026-12-06 | `dc1554f` | Round 10: drain, soak | Fail | A second iPhone by USB on the same 172.20.10.0/28 left ssh failing with `Network is unreachable` for 41 to 110 s, until a manual reconnect or a Wi-Fi change. Drain worked: 2.5 s and 1.7 s on live paths, 0.5 s on dead ones. Fix: `94e0a3b`. |
| 2026-12-06 | `29c8636` | Round 10b: USB iPhone on the hotspot and on home Wi-Fi, sleep | Pass | Every `Network is unreachable` was followed by a route rebuild and a reconnect in 5 to 16 s, with no manual reconnect. A USB iPhone never became the uplink, so the drain of a still-working old path was not exercised. |
