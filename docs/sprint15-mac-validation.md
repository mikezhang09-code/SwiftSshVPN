# Sprint 15: no gap while switching to a backup VPS

On 2026-12-08 an automatic switch took the tunnel down at 12:02:14, before the backup was tried, and the next one came up at 12:04:26. For those 2 min 12 s the Mac's traffic went out without the VPN.

## What changed

- **The tunnel stays up during the switch.** utun, its routes and DNS stay as they are. Nothing serves the tunnel until the next VPS is connected, so traffic sent into it is refused. This holds in Full VPN mode whether or not a kill switch is turned on.
- **The helper moves only the VPS route.** A new helper command, `move_vps`, replaces the route to the old VPS with one to the backup and answers when it is in place. With the system kill switch on, the PF rule for ssh moves first.
- **The backup takes over the same tunnel** when both profiles have the same SOCKS port, DNS servers, bypassed and tunnelled networks, and tunnel settings. Otherwise the app replaces the tunnel after the backup is connected, and PF blocks traffic for those few seconds.
- **Host names.** Names cannot be looked up while traffic is blocked, so the app looks up the other profiles' names while connected. ssh then connects to that address and still checks the host key saved for the name. A backup with an unknown address is skipped.

The protocol version is now 11, so macOS asks for the admin password once on the first connect.

## What this means in use

If no VPS can be reached, the Mac stays offline (apart from bypassed networks) while the app keeps trying. **Disconnect** ends that at once. Before, traffic went out unprotected.

Traffic can still go out without the VPN in these cases:

- The backup uses a jump host. The app takes the tunnel down first, and the log says so.
- The backup is not in Full VPN mode.
- The switch stops for good, for example because the backup's host key does not match. The app then shows an error and disconnects, as before.
- The tunnel itself crashes during the switch and the system kill switch is off.
- System Proxy mode: the macOS proxy settings are still restored during a switch.

## Round 20: steps on the Mac

About 20 minutes, on a hotspot. Turn on "Auto-failover to backup VPS", and have at least two working Full VPN profiles.

1. **Mac:** quit the app, then build and open this branch:

   ```bash
   git fetch && git switch sprint15/failover-gap && git pull
   ./build-app.sh && open build/SwiftSshVPN.app
   ```

2. **App:** connect to the first VPS. Enter the admin password when macOS asks for it.
3. **Mac:** in Terminal, start the recorder and leave it running. Each line has the time, the interface that traffic uses, and the public address:

   ```bash
   while true; do
     i=$(route -n get 198.51.100.1 | awk '/interface:/{print $2}')
     a=$(curl -s -m 2 https://1.1.1.1/cdn-cgi/trace | sed -n 's/^ip=//p')
     echo "$(date +%T) $i ${a:-blocked}"; sleep 1
   done | tee ~/failover.txt
   ```

4. **First VPS:** block ssh for 5 minutes. The rule removes itself. Your own ssh session to that VPS freezes too. Change both 22s if its ssh port is different:

   ```bash
   sudo systemd-run --on-active=5min --timer-property=AccuracySec=1s iptables -D INPUT -p tcp --dport 22 -j DROP && sudo iptables -I INPUT -p tcp --dport 22 -j DROP
   ```

5. **App:** wait, without touching anything, until it is connected to another VPS. Expected in the recorder: `utunN` on every line, never `en0`. The address goes from the first VPS to `blocked` to the backup.
6. **Mac:** open a few web pages. They should load.
7. **Disconnect during a switch.** Wait until the 5 minutes are over and reconnect to the first VPS. Repeat step 4, and press **Disconnect** when the log says "Keeping utunN up". Expected: the recorder shows `en0` within about 5 s, and web pages load without the VPN.
8. **System kill switch.** Turn it on in both profiles and repeat steps 2, 4 and 5 once. Then disconnect and check that web pages load.
9. Stop the recorder with Ctrl-C. Export a support bundle and upload it with `~/failover.txt` to `test_results/round20/`.

## Round 20: results (2026-12-08, build `5388ab5`, hotspot)

The log, the recorder and VPS 1's own log agree. ssh on VPS 1 was blocked at 21:25:21, 21:32:10 and 21:39:12. The second block came while the app was already on the backup, so nothing had to switch.

| | Switch 1 | Switch 2 |
|---|---|---|
| ssh blocked on VPS 1 | 21:25:21 | 21:39:12 |
| App gave up on VPS 1 and started the switch | 21:26:05 | 21:39:59 |
| Backup took over | 21:26:18 | 21:40:07 |
| Tries at the backup | 3 | 2 |
| Recorder | `utun24` on every line | `utun24` on every line |

- **Passed: no gap.** In both switches traffic went from VPS 1 to blocked to the backup, and never out on `en0`. On 2026-12-08 at 12:02 the gap was 2 min 12 s.
- **Passed: PF released.** The bundle shows that PF rules were loaded for the second switch and released when the backup took over.
- **Fault: the first try at the backup always failed** with "Network is unreachable", straight after the route move. The move removed the pin on the gateway's ARP entry, and the helper could not learn the gateway again for 2 to 5 s. In switch 1 the retry removed the pin again and failed the same way.
- **Fixed, not yet tested on the Mac:** the move keeps the pin. The app now watches the network during a switch and asks the helper for a rebuild when the uplink comes back, because a pin must not outlive its network.
- **Before switch 1** the connection to VPS 1 was lost from about 21:24:36 to 21:25:19, before any block. The app reconnected to VPS 1 by itself. The cause is not known.
- **Changing VPS by hand is not covered.** At 21:38:17 the backup was disconnected and VPS 1 connected by hand. The recorder shows `en0` at 21:38:20 and 21:38:26. Disconnecting takes the tunnel down, as before.
- **Not done:** Disconnect during a switch (step 7), and the system kill switch in both profiles (step 8).

## Round 20b: steps on the Mac

Build the branch again as in step 1 above; macOS asks for the admin password once. Then do steps 2 to 9, and upload to `test_results/round20b/`. Reconnect to the first VPS before each block. Expected in the log after "Keeping utunN up": the backup connects on the first try, with no "Network is unreachable".

## Rounds 20b and 20c: results (2026-12-08 and 2026-12-09, build `cb03577`, hotspot)

The recorder, the support bundles and VPS 1's own log agree. Without this VPN the Mac uses a Tailscale exit node (`utun23`), so after a Disconnect the recorder shows that, not `en0`.

| Test | Started the switch | Took over | Recorder during the switch | After Disconnect |
|---|---|---|---|---|
| 20b test 1: normal switch | 23:01:11 | VPS 2 after 5 s, first try | `utun24` only | |
| 20b test 2: VPS 2 blocked too | 23:09:46 | GCP-east after 47 s; VPS 2 timed out | `utun24` only | internet back after 11 s |
| 20b test 3: normal switch | 23:15:57 | VPS 2 after 3 s, first try | `utun24` only | internet back after 15 s |
| 20c A: system kill switch in both profiles | 16:28:45 | VPS 2 after 7 s, first try | `utun24` only | internet back after 12 s |
| 20c B: Disconnect during a switch | 16:36:31 | Disconnect pressed at 16:37:13, while trying GCP-east | `utun24` only | `en0` at 16:37:16, internet back at 16:37:18 |

- **Passed: the fix from round 20.** Every reachable backup connected on the first try. "Network is unreachable" did not appear.
- **Passed: no gap.** In all five tests traffic stayed in the tunnel until a backup took over or the user disconnected.
- **Passed: the system kill switch.** In 20c A the bundle shows PF `blocking` on the backup after the switch, so PF stayed in force across it. After the Disconnect the internet came back.
- **Passed: Disconnect during a switch.** The tunnel went down at once, GCP-east was never used, and the internet came back within 5 s.
- **Not covered:** changing VPS by hand still takes the tunnel down for a few seconds (20b, 23:04:50 and 23:10:49).
