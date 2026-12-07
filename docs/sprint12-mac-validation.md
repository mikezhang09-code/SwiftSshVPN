# Sprint 12 Mac validation (the VPS route, N10)

Sprint 12 works on N10 of the [execution plan](ssh-vpn-stability-comprehensive-execution-plan.md): the route to the VPS stops working when a USB iPhone is plugged in or unplugged, or on wake, while the default route looks unchanged.

> **Nothing left to run before the merge.** The "what to run" sections are kept as a record.

## Round 12: record the moment the route fails (done)

This round changes nothing in the app. It records what macOS does to the routing table at the moment ssh starts getting `Network is unreachable`, so that the fix can be chosen from evidence.

`Scripts/mac-validate.sh routewatch [secs]` (default 600 s, Ctrl-C stops it early) writes a folder on the Desktop:
- `timeline.txt`: twice a second, every change in:
  - the immediate result of a connect to the VPS's SSH port (the socket closes before any SSH exchange, so the server logs nothing)
  - `route get` for the VPS
  - the physical default route
  - the interfaces' IPv4 addresses
- `snapshots.txt`: the routing table (without the tunnel's bulk prefixes), the interfaces and the ARP table at the start, whenever the VPS becomes unreachable, and at the end.
- `monitor.txt`: `route -n monitor`, every routing change macOS makes, timestamped.

It needs no root.

Steps:
1. `git fetch` and `git checkout sprint12/vps-route`. No rebuild: the app's code is the same as `main`, and the build from round 10b (`29c8636`) or from `main` is fine. Only the script is new.
2. Connect in Full VPN mode with 2 workers, on the Wi-Fi you will use for the whole round.
3. Run `Scripts/mac-validate.sh routewatch 600` and keep it running. While it runs, a minute or so apart, noting the time of each:
   1. plug the iPhone in by USB with Personal Hotspot on
   2. unplug it
   3. plug it in again, then unplug it again
   4. sleep the Mac for a minute and wake it
4. After routewatch ends, export the support bundle from the Diagnostics tab, disconnect, and run `Scripts/mac-validate.sh cleanup`.
5. Upload the routewatch folder, the routewatch report, the support bundle, the cleanup report and `logs/disconnects.log` to `test_results/round12/`, with the times from step 3.

Expected: `timeline.txt` shows `connect ENETUNREACH` at some of the steps, and `snapshots.txt` and `monitor.txt` show what the routing table held, and what changed, at that moment. The VPN recovers on its own each time, as in round 10b.

## Round 12 findings

2026-12-06 20:45 to 20:55, home Wi-Fi (`en0`, gateway 192.168.110.1), build `29c8636`. A USB iPhone plugged in at 20:46 and 20:49, unplugged at 20:47 and 20:50; sleep at 20:52, wake at 20:53.

**Every failure followed configd flushing the gateway's ARP entry.**

| configd deletes the gateway's ARP entry | connect to the VPS fails (ENETUNREACH) | VPS route deleted and added again | connect works |
|---|---|---|---|
| 20:46:07.343 (iPhone plugged in) | 20:46:07.451 | 20:46:09.586 | 20:46:10.165 |
| 20:46:25.974 (the iPhone's interface gets a 169.254 address) | 20:46:26.508 | 20:46:29.454 | 20:46:29.812 |
| 20:47:07.272 (unplugged) | 20:47:07.422 | 20:47:12.336 | 20:47:12.798 |
| 20:49:07.806 (plugged in) | 20:49:08.352 | 20:49:09.951 | 20:49:09.974 |
| 20:49:27.113 (169.254 address) | 20:49:27.396 | 20:49:29.798 | 20:49:30.112 |
| 20:50:04.858 (unplugged) | 20:50:04.918 | 20:50:10.792 | 20:50:11.347 |
| 20:53:05.838 (wake) | 20:53:06.327 | 20:53:06.715 | 20:53:06.889 |

- All 7 deletions came from the same process (pid 351, configd), each removing the cloned, interface-scoped ARP entries of `en0`, the gateway's among them. None came from the kernel's own expiry.
- Throughout, `route get` for the VPS showed the route unchanged: `en0 via 192.168.110.1 <UP,GATEWAY,HOST,DONE,STATIC>`. The default route, the interface and its address never changed either, which is why neither the path monitor nor the helper reacted.
- In the failure window the kernel repeatedly failed to look up the gateway (45 `RTM_MISS` for 192.168.110.1 in the first one) and never re-learned it, until the VPS route was deleted and added again. Each recovery came exactly then, from the app's `Network is unreachable` request of `94e0a3b`.
- The USB iPhone never became an uplink: its interface (`en12`) only got a self-assigned 169.254 address.

**Fix (`vpn-helper.sh`).**
- The helper runs `route -n monitor` and watches for a process other than the kernel deleting the ARP entry of the current gateway.
- When it sees one, it wakes the watchdog at once (SIGUSR1, which ends the watchdog's 0.5 s wait).
- If the network is otherwise unchanged, the watchdog deletes and re-adds the VPS route, then the interface-scoped split routes through the gateway. A real network change goes straight to the normal network check instead.
- The log shows `[helper] the gateway's ARP entry on en0 was flushed (192.168.110.1); added the routes through it again`.
- The app's request on `Network is unreachable` stays as the fallback.

Run over the round 12 monitor log, the watcher's filter reports exactly the 7 deletions above and nothing else. On the Mac the re-add should follow the flush within tens of milliseconds, where the first failed connect came 60 to 550 ms after it. A worker that writes in that gap can still die, so downloads should usually survive, not always.

## Round 13: what to run (done)

The helper script changed, so the first connect asks for the admin password once.

1. Quit SwiftSshVPN, then `git pull`, `./build-app.sh` and `open build/SwiftSshVPN.app`.
2. Connect in Full VPN mode with 2 workers, on one Wi-Fi for the whole round.
3. Run `Scripts/mac-validate.sh routewatch 900` in one Terminal window.
4. In a second window, for each step below, start a download first and do the step within about 10 s, a minute or so apart, noting the times:
   ```
   date +%T; curl --fail -o /dev/null --max-time 90 'https://sin-speed.hetzner.com/1GB.bin'; date +%T
   ```
   1. plug the iPhone in by USB with Personal Hotspot on
   2. unplug it
   3. plug it in again
   4. unplug it again
   5. sleep the Mac for a minute and wake it
5. Export the support bundle, disconnect, run `Scripts/mac-validate.sh cleanup`, and upload the routewatch folder, the curl output with the times, the support bundle, the cleanup report and `logs/disconnects.log` to `test_results/round13/`.

Expected:
- The log shows `the gateway's ARP entry on en0 was flushed` at each step.
- `timeline.txt` shows no `ENETUNREACH`, or one shorter than half a second.
- curl continues through the USB steps (a slow second or two is fine). Through the sleep it may stall but should not be reset.
- No `all OpenSSH workers exited` at the USB steps.

## Round 13 findings

Build `ace62f5`, 2026-12-06 21:28 to 21:39, home Wi-Fi. USB iPhone plugged in at 21:31 and 21:34, unplugged at 21:33 and 21:35; sleep 21:37 to 21:38. A download ran through each step.

**The watcher works, but it is too slow.** It caught every flush, and the VPS route was re-added this long after each one:

| configd flushes the gateway's ARP entry | VPS route re-added | after | ssh workers |
|---|---|---|---|
| 21:31:29.426 | 21:31:29.531 | 105 ms | survived |
| 21:31:49.546 | 21:31:49.645 | 99 ms | both died (`Network is unreachable` on write) |
| 21:33:03.922 | 21:33:04.266 | 344 ms | one died |
| 21:34:06.275 | 21:34:06.480 | 205 ms | both died |
| 21:34:25.490 | 21:34:25.573 | 83 ms | survived |
| 21:35:03.047 | 21:35:03.147 | 100 ms | both died |
| 21:38:03.409 (wake) | 21:38:04.137 | 728 ms | both died |

- Every download was reset. Routewatch's own connects, twice a second, failed only twice, for 0.6 s each, so the broken window is now short. But a worker carrying a download writes far more often than that and still hits it.
- The time to re-add is mostly the helper's own work: noticing the event, a quick network check, then `route`. It cannot reliably get under the few milliseconds that would be needed.

**So the route must not depend on the flushed entry.** Round 14 measures which kind of route survives a flush, before choosing.

## Round 14: which route survives a flush (done)

`Scripts/mac-validate.sh arpflush [rounds] [watch_secs]` adds two test routes to TEST-NET-3 addresses (packets to them go to the gateway and are dropped upstream), deletes the gateway's ARP entry with `arp -d` (as configd does), and probes every 20 ms for 3 s:

| Probe | Route |
|---|---|
| `host-via-gw` | `route add -host 203.0.113.10 <gateway>`, the form the VPS route has now |
| `host-ifscope` | `route add -ifscope <if> -host 203.0.113.11 <gateway>` |
| `bound-if` | no host route; the socket is bound to the interface (IP_BOUND_IF), as ssh could be |
| `vps` | the VPS through the helper's route (the helper re-adds it on the flush) |
| `gateway` | the gateway itself, on the local link |

Each probe makes a TCP connect (closed at once) and, except for the VPS, sends one small UDP datagram on a connected socket, as an established connection sends. After the rounds it keeps probing for `watch_secs` while you plug a USB iPhone in and out, to check that `arp -d` behaves like the real flush.

Steps:
1. `git pull` on `sprint12/vps-route`. No rebuild: the app and helper are unchanged since round 13.
2. Connect in Full VPN mode on home Wi-Fi.
3. Run `Scripts/mac-validate.sh arpflush 5 120`. It asks for the password (sudo). When it says so, plug the USB iPhone in, wait 20 s, unplug it, and repeat once.
4. Disconnect, run `Scripts/mac-validate.sh cleanup`, and upload the arpflush report from the Desktop to `test_results/round14/`.

What decides the fix:
- If `host-ifscope` or `bound-if` shows no failures while `host-via-gw` does, the VPS route (or ssh's socket) moves to that form.
- If all forms fail, the next candidate is a route that does not need the gateway's ARP entry at all.

## Round 14 findings

2026-12-06 22:00, home Wi-Fi, `arpflush 5 120`.

**Every kind of route failed alike, the gateway itself included.**
- After each `arp -d`, all probes failed together for 48 to 51 ms:
  - every route form, `host-ifscope` and `bound-if` included, got `ENETUNREACH`;
  - the gateway itself got `EHOSTUNREACH`.
- The real flush (USB iPhone plugged in at 22:02:06, its 169.254 address at 22:02:26) did the same for 126 to 127 ms. The VPN's workers died at the plug.
- So the route's form is not the cause. While the gateway's ARP entry is being learned again, macOS refuses every send through the gateway at once rather than queueing it, and OpenSSH exits on that error. Re-adding the route faster cannot close a window that is there for every route.

The user also noted that 20 s was too short to unplug before the watch saw it; the watch now asks for 30 s.

## Round 15: does a pinned ARP entry survive configd's flush? (done)

configd deletes cloned (learned) ARP entries. A static entry set with `arp -s` is not cloned, so it may survive. If it does, the helper can pin the gateway's entry while connected, and no send ever fails.

`Scripts/mac-validate.sh arpflush 0 300 static`:
- reads the gateway's hardware address and pins it with `arp -s`;
- skips the `arp -d` rounds;
- probes every 20 ms for 300 s and prints the gateway's ARP entry and the interface list whenever they change;
- removes the pin at the end.

Setting and removing the pin each cause one blip of about 50 ms, so the VPN may reconnect once at the start and once at the end. That is expected.

Steps:
1. `git pull` on `sprint12/vps-route`. No rebuild.
2. Connect in Full VPN mode on home Wi-Fi.
3. Run `Scripts/mac-validate.sh arpflush 0 300 static`. When it says so, plug the USB iPhone in, unplug it a minute later, plug it in a minute after that and unplug it a minute later again: change something each time the menu bar clock turns a minute. Note the times.
4. Disconnect, run `Scripts/mac-validate.sh cleanup`, and upload the arpflush report and `logs/disconnects.log` to `test_results/round15/`.

What decides the fix:
- If no probe fails during the watch and the entry still shows `permanent` at the end: the helper pins the gateway's ARP entry while connected. It sets the pin again after each network change and removes it on disconnect.
- If the pin is removed or the probes still fail: the fix moves into the app. ssh's connection to the VPS goes through a small relay that retries a send refused with `ENETUNREACH` for up to a second, so ssh never sees the error.

## Round 15 findings

2026-12-07 09:29 to 09:35, home Wi-Fi, `arpflush 0 360 static`, build `ace62f5`. iPhone plugged in at 09:29:42 and 09:31:08, unplugged at 09:30:15 and 09:32:04 (the interface list in the report; the user's notes say 9:29, 9:30, 9:31, 9:32).

**The pin held.**
- `arp -s <gateway> <mac>` worked in its plain form. It added an unscoped `permanent` entry beside the learned, interface-scoped one.
- Through the four steps:
  - `host-via-gw`, `host-ifscope`, `vps` and `gateway` never failed.
  - `bound-if` failed once, for 24 ms, at the first plug. The flush removed the learned, scoped entry, which that probe's scoped path uses.
  - The pin was still `permanent` at the end.
- No worker exited with `Network is unreachable` at any step. Before, every USB step killed them.
- The tunnel stalled twice, at 09:32:35 and 09:34:57 (`independent tunnel liveness probes failed`). These were not routing errors. DNS through the tunnel was already timing out at 09:24, before the pin, and kept timing out after the reconnect. The user also finds this home Wi-Fi unsteady. Round 16's downloads will show whether this is related.
- The script's exit trap could not remove the pin: sudo's 5-minute timestamp had run out (`sudo -n`). The trap now uses `sudo`, which may ask for the password. **The pin left on the Mac must be removed by hand: `sudo arp -d 192.168.110.1`** (until it is, the helper adopts it and removes it on disconnect).

**Fix (`vpn-helper.sh`).**
- While connected, the helper pins the gateway's ARP entry at the hardware address it has learned. The log line is `[helper] pinned the gateway's ARP entry (192.168.110.1 at … on en0) …`.
- It checks the pin every 10 s and after each flush. If the learned, scoped entry shows new hardware at the same address (another router), the pin follows it.
- On a change of interface or gateway, it removes the pin before the VPS route moves and pins the new gateway after. On disconnect, it removes the pin.
- While the pin holds, a flush no longer re-adds the VPS route; the log says `the pin holds`. Without a pin, it re-adds the route as in round 13.

## Round 16: downloads with the helper pinning the gateway (stopped; see findings)

The helper script changed: rebuild, and the first connect asks for the admin password.

1. Remove the pin round 15 left: `sudo arp -d 192.168.110.1`. Check with `arp -n 192.168.110.1`: no `permanent`.
2. Quit SwiftSshVPN, then `git pull`, `./build-app.sh` and `open build/SwiftSshVPN.app`.
3. Connect in Full VPN mode on one Wi-Fi for the whole round. Check that `arp -n 192.168.110.1` now shows `permanent`.
4. For each step below, start a download first and do the step within about 10 s, a minute or two apart, noting the minute:
   ```
   date +%T; curl --fail -o /dev/null --max-time 90 'https://sin-speed.hetzner.com/1GB.bin'; date +%T
   ```
   1. plug the iPhone in by USB with Personal Hotspot on
   2. unplug it
   3. plug it in again
   4. unplug it again
   5. sleep the Mac for a minute and wake it
5. Disconnect, and check that `arp -n 192.168.110.1` no longer shows `permanent`.
6. Run `Scripts/mac-validate.sh cleanup`. Upload the curl output with the times, the cleanup report, `logs/disconnects.log` and the support bundle to `test_results/round16/`.

Expected:
- The log shows `pinned the gateway's ARP entry` at connect and `the pin holds` at the USB steps.
- The downloads continue through the USB steps.
- There is no `Network is unreachable` and no `all OpenSSH workers exited`.

## Round 16 findings

2026-12-07 10:48 to 11:36, build `e0d3acb`, mostly home Wi-Fi. Stopped early: downloads often failed to start. No curl output from the USB steps was uploaded, so whether downloads survive them is still open.

**A bug in the pin.** At 11:24:55 the Mac's address changed from 192.168.110.64 to 192.168.110.190 on the same gateway. The helper kept the pin, because the gateway had not changed. Every ssh then failed with `Can't assign requested address` for 105 s, through 11 requested rebuilds, until the user disconnected.
- Without a pin, three such changes in round 10 (17:34, 17:51, 17:56) recovered in 3 to 11 s.
- The likely reason is that the pinned entry keeps the source address it was created with. That is inferred from the symptoms, not observed directly.
- Fix: every rebuild now removes the pin and the learned entry before moving the VPS route, then pins again. This also covers two phones' hotspots, which share 172.20.10.1 but have different hardware addresses.

**The failed download at 11:31:41** (`Could not resolve host`) came in the same second the app declared the tunnel unresponsive and started reconnecting (back at 11:31:55).
- Such stalls also came at 10:59:54, 11:07:05 and 11:29:35, all on home Wi-Fi with the pin.
- They also happened without the pin (08:40, 08:57 and 09:01 the same day), so the pin is not needed to cause them. Whether it makes them more frequent is not settled; round 16b on a hotspot will help.

**One flush was seen, at 10:55:26.** The pin held and no worker exited.

## Round 16b: what to run (done)

1. Disconnect and quit SwiftSshVPN, then `git pull`, `./build-app.sh` and `open build/SwiftSshVPN.app`. The first connect asks for the admin password.
2. Join phone A's hotspot over Wi-Fi and connect in Full VPN mode. `arp -n 172.20.10.1` should show `permanent`.
3. Start this before each step, and do the step once the progress moves:
   ```
   date +%T; curl --fail -o /dev/null --max-time 90 'https://sin-speed.hetzner.com/1GB.bin'; date +%T
   ```
   1. plug phone B in by USB
   2. unplug it
   3. plug it in again
   4. unplug it again
4. Without a download, switch the Wi-Fi from phone A's hotspot to phone B's. Do not disconnect the VPN. Wait a minute, then run the curl command. Switch back to phone A and do the same.
5. Export the support bundle, disconnect, run `Scripts/mac-validate.sh cleanup`, and upload the curl output, the cleanup report, `logs/disconnects.log` and the support bundle to `test_results/round16b/`.

Expected: the downloads in step 3 continue, and in step 4 the VPN recovers by itself within about 15 s.

## Round 16b findings

2026-12-07 11:54 to 12:14, build `6ae8bab`, phone A's hotspot.

**Downloads survive the USB steps.** All four (plug 11:57, unplug 11:59, plug 12:01, unplug 12:03) ran their full 90 s at 3.9 to 5.3 MB/s. No ssh worker exited between 11:54:33 and the sleep. The log shows `the pin holds` at 11:57:26. It shows no flush at the later steps, because by then there was no learned entry left to flush.

**Switching hotspots recovers by itself.** Both phones use 172.20.10.1, and the Mac's address changed between .3 and .2: the case that failed for 105 s in round 16.

| Switch | Recovered after | New pin |
|---|---|---|
| A to B, 12:07:54 | 4.6 s | 92:2c:9:19:99:64 |
| B to A, 12:10:54 | 6.2 s | 6:bf:d5:48:6b:64 |

The download started at 12:07:26 was reset at 12:07:59 by the first switch. That is expected: ssh cannot carry a connection over to a new network.

**Sleep and wake.** The Mac woke at 12:06:03, joined home Wi-Fi at 12:06:10, where ssh timed out, and moved to the hotspot at 12:06:31. The VPN was back at 12:06:43 without a manual reconnect.

**No tunnel stall** (`liveness probes failed`) in these 20 minutes on the hotspot with the pin.

**A gap found in the log.** After the first flush, macOS uses the pin for everything and learns no entry beside it. So the check that compared the pin with a learned entry could not notice another router. If a new network had the same gateway address and gave the Mac the same address, the old pin would have stayed and cut the VPN off.
- Fix: the helper now also watches for its interface losing its IPv4 address, which forces a rebuild and a fresh pin.
- Replaying the round 12 and 13 monitor logs gives no such event for USB plug, unplug or wake, so those do not trigger it.

## Round 17: what to run (done)

1. Disconnect and quit SwiftSshVPN, then `git pull`, `./build-app.sh` and `open build/SwiftSshVPN.app`. The first connect asks for the admin password.
2. Connect in Full VPN mode on a phone's hotspot.
3. Turn Wi-Fi off in the menu bar, wait 10 s, turn it on and join the same hotspot. Do not disconnect the VPN. Wait a minute, then run the curl command.
4. Start a curl download, and plug in a USB iPhone while it runs. Start another, and unplug it.
5. Export the support bundle, disconnect, run `Scripts/mac-validate.sh cleanup`, and upload the curl output, the cleanup report, `logs/disconnects.log` and the support bundle to `test_results/round17/`.

Expected: after step 3 the log shows `en0 lost its address` and then `pinned the gateway's ARP entry`, and the VPN recovers by itself. Both downloads in step 4 continue.

## Round 17 findings

2026-12-07 12:34 to 12:44, build `a275a7d`. The Wi-Fi step ran on home Wi-Fi, which the Mac rejoins by itself; the USB steps ran on a hotspot.

- **USB steps:** plugged in at 12:40 and unplugged at 12:43. `the pin holds` at 12:40:40, and no ssh worker exited. The curl output was not uploaded.
- **Home Wi-Fi to hotspot, 12:39:23:** recovered in 3.8 s, with a new pin.
- **Wi-Fi off and on, 12:35:57 to 12:36:17:** the VPN recovered by itself in 12 s. But the new check did not fire: no `en0 lost its address` and no fresh pin. It recovered because the router was the same one. The check had been written without a real sample of the event for `en0`.
  - Fix: that check is gone. The app already sees the uplink go and come back: it logged `Path changed (up:)` and then `up:en0` at every Wi-Fi switch in rounds 16b and 17 and at this step, and nothing at the USB steps. It now asks the helper for a rebuild, and so a fresh pin, when the uplink comes back.
- **Cleanup: one FAIL.** A host route for the VPS was left. The report did not say which, so its cause is open: the helper's own route, or one made by the Tailscale exit node, whose egress is the VPS's address. `cleanup` now prints the route.

## Round 17b: what to run (done)

1. Rebuild and reconnect as before, on home Wi-Fi.
2. Without disconnecting the VPN, turn Wi-Fi off, wait 10 s and turn it on. Let the Mac rejoin home Wi-Fi and wait a minute.
3. Export the support bundle, disconnect, wait 10 s and run `Scripts/mac-validate.sh cleanup`.
4. Upload the support bundle, `logs/disconnects.log` and the cleanup report to `test_results/round17b/`.

Expected: `Asked the helper to rebuild bypass routes (the uplink came back)`, then `removed the pin` and `pinned the gateway's ARP entry`. Cleanup passes, or prints the route that is left.

## Round 17b findings

2026-12-07 13:06 to 13:11, build `9e331eb`, home Wi-Fi. The log shows Wi-Fi going and coming back twice.

| Uplink gone | Back | Mac's address | Fresh pin | VPN back |
|---|---|---|---|---|
| 13:07:17 | 13:07:45 | .190 to .64, same gateway (the case that failed for 105 s in round 16) | 13:07:46 | 13:08:00, 15 s after the uplink |
| 13:08:46 | 13:09:25 | .64 both times, same gateway (the case the helper cannot see by itself) | 13:09:26 | 13:09:33, 8 s after the uplink |

- The first time the Mac went from home SSID B to SSID A, two devices with the same gateway address: the pin moved from `58:b4:bb:d:e2:9` to `70:42:d3:79:6f:b1`. So a different router at the same address is handled too. The second time it rejoined A.
- Both times the log shows `the uplink came back`, `removed the pin` and `pinned the gateway's ARP entry`.
- Cleanup, 29 s after disconnecting: 8 passed, 0 failed. The VPS route left in round 17 did not come back. That report was taken 7 s after disconnecting, and the route was gone when checked later. What made it was not found (see finding 3 in [sprint13-mac-validation.md](sprint13-mac-validation.md)).

## Results

| Date | Build | Check | Result | Notes |
|---|---|---|---|---|
| 2026-12-06 | `29c8636` | Round 12: routewatch through USB plug, unplug and sleep | Cause found | All 7 failures followed configd flushing the gateway's ARP entry; `route get` showed the VPS route unchanged throughout; deleting and re-adding the route fixed each one. |
| 2026-12-06 | `ace62f5` | Round 13: downloads through USB plug, unplug and sleep | Fail | The watcher re-added the VPS route 83 to 728 ms after each flush; workers carrying a download died in that window 5 times out of 7, and every download was reset. |
| 2026-12-06 | `ace62f5` | Round 14: arpflush, which route survives a flush | None does | All forms, and the gateway itself, failed together: 48 to 51 ms after `arp -d`, 126 to 127 ms after the real flush. |
| 2026-12-07 | `ace62f5` | Round 14b: arpflush 5 120 again (run without `static`) | Same as 14 | `arp -d`: 46 to 72 ms. Two USB plugs and unplugs: four flushes, 78 to 241 ms each. Ended with `mac: unbound variable` from the exit trap; fixed, as the trap would otherwise not have removed a pin. |
| 2026-12-07 | `ace62f5` | Round 15: arpflush static, does a pinned entry survive | Pass | Through two USB plugs and unplugs, the VPS and the routes through the gateway never failed; the pin stayed `permanent`; no worker died. |
| 2026-12-07 | `e0d3acb` | Round 16: downloads with the helper pinning the gateway | Fail, stopped | A new address on the same gateway left ssh failing for 105 s, as the pin was kept. Downloads through USB steps not shown. |
| 2026-12-07 | `6ae8bab` | Round 16b: USB steps and hotspot switches with the pin reset on every rebuild | Pass | 4 of 4 downloads survived the USB steps; hotspot switches recovered in 4.6 and 6.2 s. |
| 2026-12-07 | `a275a7d` | Round 17: Wi-Fi off and on, same network | Partly | Recovered in 12 s, but without a fresh pin: the address check did not fire. A VPS host route was left after disconnect. |
| 2026-12-07 | `9e331eb` | Round 17b: Wi-Fi off and on, and cleanup | Pass | Fresh pin both times; the VPN was back 15 s and 8 s after the uplink. Cleanup 8 of 8. |
