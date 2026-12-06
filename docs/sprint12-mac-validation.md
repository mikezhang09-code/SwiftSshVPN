# Sprint 12 Mac validation (the VPS route, N10)

Sprint 12 works on N10 of the [execution plan](ssh-vpn-stability-comprehensive-execution-plan.md): the route to the VPS stops working when a USB iPhone is plugged in or unplugged, or on wake, while the default route looks unchanged.

## Round 12: record the moment the route fails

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

## Round 13: what to run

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

## Results

| Date | Build | Check | Result | Notes |
|---|---|---|---|---|
| 2026-12-06 | `29c8636` | Round 12: routewatch through USB plug, unplug and sleep | Cause found | All 7 failures followed configd flushing the gateway's ARP entry; `route get` showed the VPS route unchanged throughout; deleting and re-adding the route fixed each one. |
| | (this branch) | Round 13: downloads through USB plug, unplug and sleep | Not yet run | |
