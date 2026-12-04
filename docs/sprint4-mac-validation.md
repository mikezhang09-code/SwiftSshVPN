# Sprint 4 Mac validation procedure

This document covers the Sprint 4 release checks that need a real Mac: the integration matrix, the packet-leak checks and the extended soak. They are listed under "macOS integration tests", "Packet and route validation" and "Release gates" in [the execution plan](ssh-vpn-stability-comprehensive-execution-plan.md).

Most checks are automated by `Scripts/mac-validate.sh`:

- Each run prints `PASS`, `FAIL`, `WARN` and `INFO` lines and ends with a count.
- It saves a copy as `~/Desktop/swiftsshvpn-<check>-<date>.txt`.
- Commands that need root ask for your password once through `sudo`.

## Setup

1. Build and open the app from the branch under test (`./build-app.sh`, then open `build/SwiftSshVPN.app`). For the second round, that is `test/sprint4-mac-validation`, which carries the fixes. Quit any older copy first. If the app asks for an admin password on Connect, that is the helper being updated or re-authorizing the new build.
2. Get the script:
   ```
   git fetch origin && git checkout test/sprint4-mac-validation
   ```
   Once PR #11 is merged, use `main` instead.
3. Quit Tailscale and Cloudflare WARP for sessions 1 and 2. Their own encrypted traffic leaves on Wi-Fi and would show up in the leak check, and the Strict PF profile blocks it anyway.

## Script commands

| Command | Run when | What it checks |
|---|---|---|
| `routes` | VPN connected | The VPS SSH route bypasses the tunnel. IPv4, IPv6 and DNS go through the tunnel. The LAN gateway stays on the physical interface. Tailscale addresses stay on Tailscale's interface. With the Kill Switch on, its PF rules allow the live tunnel. Exactly one hev process, SSH workers running, and traffic flowing. |
| `leak [secs] [recovery]` | VPN connected | Captures the physical interface with `tcpdump` while generating HTTPS, DNS, IPv6 and ICMP traffic. Every outbound packet to the internet that is not SSH to the VPS is a leak, listed with the process that owned the connection when it can be found, and marked when the connection was already open before the capture. DNS sent to the router is flagged. Traffic to on-link IPv6 neighbors counts as LAN. If every leaked packet belongs to another VPN client (Tailscale, Cloudflare WARP), or to connections opened before the capture, the result is a warning rather than a failure. With `recovery`, it freezes the SSH workers for the middle third of the capture, so the capture also covers a repair. |
| `fault freeze-ssh` | VPN connected | Freezes every SSH worker, so the tunnel looks blackholed. Expects bounded detection, new workers and traffic back. |
| `fault kill-hev` | VPN connected | Kills `hev-socks5-tunnel`. Expects the helper to repair the tunnel, and that the tunnel is still up 10 s later. Follows the killed run's helper log live, with each line in ms since the kill, and times each stage: the helper noticing, its cleanup, the app's new tunnel, traffic back. |
| `fault restart-helper` | VPN connected | Restarts the privileged helper daemon. Expects traffic to keep flowing, the tunnel to still be up 10 s later, the kill-switch rules to stay unchanged, and the new daemon to adopt the live run (a warning if the app had to rebuild it). Follows the daemon log live during the restart. |
| `soak [minutes]` | VPN connected | Every 60 s: app and hev memory, open files of the app and of hev, the SSH worker set, tunnel state, reachability with latency, and the physical network. When traffic fails with the tunnel up, it tests each layer on its own and records the results in the `diag` column: a lookup the way apps do it, a lookup over UDP and over TCP straight to 1.1.1.1, HTTPS to an IP through the tunnel, and HTTPS straight through the app's SOCKS port. It also records the nameserver in use. At the start of each outage, it saves hev's sockets and the end of hev's log to `…-outages.txt`. Writes a CSV, then summarizes it: outages, longest outage, network changes, failed layers. Ctrl-C stops early and still prints the summary. |
| `cleanup` | After Disconnect | No utun, tunnel routes, VPS host route, kill-switch rules, hev or SSH workers left behind. Lists DNS per network service and the Tailscale exit node state, and checks that the internet works without the VPN. |

The script reads the VPS address from the SSH workers' own TCP connections. If it cannot, set the address explicitly, for example `VPS_IP=138.2.31.190 Scripts/mac-validate.sh routes`.

## Session 1: Recommended profile (about 20 minutes)

Profile: **Recommended**. Tailscale: quit. Connect the VPN, then run:

```
Scripts/mac-validate.sh routes
Scripts/mac-validate.sh leak 60
Scripts/mac-validate.sh fault freeze-ssh
Scripts/mac-validate.sh fault kill-hev
Scripts/mac-validate.sh fault restart-helper
```

Click **Disconnect**, then run:

```
Scripts/mac-validate.sh cleanup
```

Expected results:

- `routes`: every line passes. IPv6 shows `n/a` on a network without IPv6.
- `leak 60`: no packets to the internet outside the SSH connection, and no DNS to the router. Other LAN packets are expected, since LAN bypass is on.
- `fault freeze-ssh`: traffic recovers within about 30–60 s, and new SSH workers replace the frozen ones. In the app's **Diagnostics**, the recent events show one `recovery_started`/`recovery_ended` pair, not a loop.
- `fault kill-hev` and `fault restart-helper`: traffic recovers. After the helper restart, its log mentions adopting the live run.
- `cleanup`: every line passes, and DNS is back to what it was before connecting.

## Session 2: Strict PF profile (about 15 minutes)

Profile: **Strict Kill Switch**. Tailscale: quit. Connect the VPN, then run:

```
Scripts/mac-validate.sh routes
Scripts/mac-validate.sh leak 120 recovery
Scripts/mac-validate.sh fault restart-helper
```

Optional: run `Scripts/mac-validate.sh leak 90` in a second Terminal window, start `Scripts/mac-validate.sh fault kill-hev` in the first, and confirm the leak capture stays clean during the repair.

Click **Disconnect**, then run `Scripts/mac-validate.sh cleanup`.

Expected results:

- `routes`: "System Kill Switch: on (N rules)", and the rules allow the live tunnel.
- `leak 120 recovery`: no internet packets outside the SSH connection, even while the workers are frozen and the app is repairing the tunnel. **This is the key Kill Switch test.**
- `fault restart-helper`: "kill switch rules unchanged by the restart" passes.
- `cleanup`: "kill switch rules removed" passes.

## Session 3: Extended soak (3 hours or more)

Profile: **Recommended**. Tailscale can run normally. Connect the VPN, then run:

```
Scripts/mac-validate.sh soak 180
```

Use the Mac normally while it runs: browsing, video, a large download. During the run, also:

- Sleep the Mac (close the lid) for at least 5 minutes, then wake it. The script pauses while the Mac sleeps.
- Switch networks once, for example iPhone hotspot to home Wi-Fi.

When it finishes, click **Disconnect** and run `Scripts/mac-validate.sh cleanup`.

Expected results:

- Few samples without traffic, mostly around the sleep and the network switch.
- App and hev memory, and the app's open files, level off instead of climbing steadily.
- The SSH worker set changes only after real events (sleep, network switch), not repeatedly while idle. Repeated changes would mean a recovery loop.

Also export a support bundle (**Diagnostics → Export Support Bundle…**). `disconnects` should match the outages you noticed. Recovery episodes should each have one start and one end.

## Manual check: Tailscale exit-node change during VPN

1. Turn on a Tailscale exit node (A), then connect the VPN. The app logs that it paused the exit node.
2. While connected, pick a different exit node (B) in Tailscale's menu.
3. Disconnect.

Expected: Tailscale keeps exit node B, your newer choice. The app log says "Tailscale Exit Node changed by user during session (…); preserving user choice".

Known limit: if you choose "None" while connected, the app cannot tell that apart from its own pause, so exit node A is restored.

## What to send back

- Each Session's Desktop reports (`swiftsshvpn-*.txt`). For the soak, also send the summary lines and the CSV.
- Anything that fails or looks odd, with the time it happened.
- If the script itself errors (it was written on Linux and syntax-checked on CI, so its first Mac run may need fixes), paste the error.

## If the network gets stuck

If a test leaves the Mac without internet after Disconnect, collect evidence before rebooting:

```
Scripts/mac-validate.sh cleanup
sudo tail -60 /var/log/swiftsshvpn-helper.log
```

Then remove the app's kill-switch rules, which restores traffic without a reboot:

```
sudo pfctl -a com.apple/swiftsshvpn.killswitch -F all
```

## Results

Record outcomes here, with the commit tested.

| Date | Commit | Session | Result | Notes |
|---|---|---|---|---|
| 2026-12-02 | `b2552d7` | 1 Recommended | Partly passed | `freeze-ssh` recovered in 27 s with new workers. `kill-hev` recovered in 22 s. `cleanup` passed. `restart-helper` failed: the VPN disconnected (bug 2). `routes` and `leak` failures were the script's mistake (see script fixes). With that removed, 16 packets to two HTTPS hosts were left unattributed while Tailscale was running. Re-run with Tailscale quit. |
| 2026-12-02 | `b2552d7` | 2 Strict PF | Passed after review | "17 rules", allowing the live tunnel. In `leak 120 recovery`, every flagged packet was SSH to the real VPS (the script's mistake) or ICMPv6 to the on-link router. Nothing else escaped during the forced recovery. `restart-helper` passed, rules unchanged. `cleanup` passed. |
| 2026-12-02 | `b2552d7` | 3 Soak | Failed, stopped at ~85 min | Memory and open files were flat: app 206–230 MB, hev 17–45 MB, open files back to 160–260 after each outage. Two outages never recovered on their own, after a hotspot rejoin and after a switch to home Wi-Fi (bug 1). The summary was lost because Ctrl-C also stopped the report writer (fixed). |
| 2026-12-02 | `347649d` | 1 Recommended | Partly passed | `routes` 13/13. `freeze-ssh` recovered in 30 s with new workers. `kill-hev` recovered in 23 s and stayed up (bug 2 fixed). `restart-helper` passed, but the app rebuilt the run instead of the daemon adopting it. `cleanup` passed. `leak 60` failed: 47 packets from Chrome, Electron apps, `node`, Cloudflare WARP and Tailscale left Wi-Fi. The capture began 30 s after Connect, so these are probably connections opened before Connect (round 3 checks this). |
| 2026-12-02 | `347649d` | 2 Strict PF | Passed | `routes` 14/14. `leak 120 recovery` was clean, including the forced repair: **the key Kill Switch test passed**. `restart-helper` passed, rules unchanged (the run was again rebuilt, not adopted). `cleanup` passed. |
| 2026-12-02 | `347649d` | 3 Soak | Failed (173 min) | Memory and open files level off: app 188–221 MB, hev back to 19 MB, open files back to 180–300. The bug 1 fix works: after a network switch, reconnects that failed with `Can't assign requested address` recovered in 15 s and 7 s, against 3–19 min in round 1. Two long outages remain (bug 3), plus a needless failover after a wake (bug 4). |
| 2026-12-02 | `3564234` | 1 Recommended | Inconclusive | Built from `3564234`, not the latest commit, so the cleanup and log fixes were not in it. `leak 60`: the script's attribution step crashed on macOS awk, so its warning that 120 packets were all Tailscale's was never checked (script bug, fixed). Tailscale was still running. `kill-hev` recovered in 22 s; the helper's cleanup still took 20 s, as expected without the fix. `restart-helper`: traffic in 8 s, run rebuilt, not adopted. `cleanup` passed. |
| 2026-12-02 | `3564234` | 2 Strict PF | Passed | `leak 90` while `restart-helper` ran: no packet left Wi-Fi outside the SSH connection, and no DNS to the router. `restart-helper`: traffic in 0 s, 17 rules unchanged, run rebuilt, not adopted. `cleanup` passed. |
| 2026-12-02 | `3564234` | 3 Soak | Failed (180 min) | 148 samples, two outages: 24 min after a hotspot → home Wi-Fi → hotspot switch, and 17 min after a 22-minute sleep. Both were DNS only: every failed sample with the tunnel up read `dns:fail ip:ok socks:ok` (bug 3, narrowed). After the sleep the app reconnected to the same VPS (bug 4 fix held). Memory flat: app 140–236 MB, hev 18–74 MB. Left connected overnight after the soak, it failed over twice to backup servers during dark wakes (bug 5). |
| 2026-12-03 | `7fcf39e` | 1 Recommended | Partly passed | `kill-hev`: the helper noticed in 398 ms and finished its cleanup in 471 ms ("utun11 is already gone"), and traffic was back in 2 s; **the 20 s cleanup is fixed**. `restart-helper`: traffic in 8 s, run rebuilt, not adopted (still open). `cleanup` passed. `leak 60` failed: 23 packets, from Chrome to Google and GitHub and from Tailscale (still running). Three of the five destinations were connections opened before the capture. Chrome's 7 packets to Google over IPv6 had no SYN marker, so they were either a new TCP connection or UDP (QUIC), which the script always counted as new. The script now prints each flow's protocol. |
| 2026-12-03 | `7fcf39e` | Tailscale exit-node change | Passed | The exit node chosen while the VPN was connected was kept after Disconnect. |
| 2026-12-03 | `7fcf39e` | 3 Soak | Failed (180 min) | 171 samples, 4 outages. Three lasted one sample each, during hotspot ↔ home Wi-Fi switches. Two longer ones (10:35–10:44, and 10:49–10:56 after a 4-minute recovery) were **UDP DNS only**: `udp53:fail tcp53:ok ip:ok socks:ok`. hev's open files reached 3,096, so the 10,240 limit took effect, and the cause was hev's fixed table of UDP sessions, not its file limit (bug 3, found; see below). Memory flat: app 114–213 MB, hev 8–60 MB. |
| 2026-12-03 | `7fcf39e` | Overnight | Moved to round 5 | Run on the round 5 build instead, which has the same failover code. |
| 2026-12-03 | `b88a9d5` | 1 Leak, Chrome restarted | Passed (script said failed) | 14 packets. Tailscale's network extension and WARP's background service (both still running after their menu-bar apps quit): 12 packets on connections opened before the capture. One packet to 185.45.5.35 on an old connection. The one "new UDP" packet was the kernel's ICMPv6 port-unreachable reply to a QUIC packet from Meta for a socket that had closed; the script took it for UDP because the line mentions "udp port". **Chrome's IPv6 traffic to Google stayed in the tunnel**, so round 4's leak was connections opened before Connect. The script now reports ICMP error replies separately and labels QUIC as UDP (tcpdump prints it as `quic, protected`). |
| 2026-12-03 | `b88a9d5` | 2 Soak | Passed (180 min) | 71 samples (the Mac slept for part of it, once for 71 min), 6 network changes, 4 outages: each one sample, all at a network switch or a wake. **No DNS-only outage**: no sample read `udp53:fail tcp53:ok`. hev's UDP table still filled twice, right after the switches at 17:22–17:25 and 17:47 (2,046 UDP and 1,026 TCP sockets, which is 1,023 sessions), but drained within the next sample, against 10 minutes in round 4. Memory flat: app 215–281 MB, hev 13–48 MB. From 18:46 the hev columns are empty because the sudo ticket expired during a sleep; the soak now says so. |
| 2026-12-04 | `b88a9d5` | 3 Overnight | Passed | Stayed on the Tokyo VPS all night. Dark wakes at 05:04, 05:38, 06:04, 06:38, 07:34 and 07:50 hit "Network is unreachable" or "no usable source address", and each was logged as "retrying without counting toward failover". No "Auto-failing over" anywhere. **Bug 5 is fixed.** |
| 2026-12-04 | `b88a9d5` | Cleanup | Passed (script said failed) | Everything removed. The internet check ran 3 s after Disconnect, while the helper was turning the Tailscale exit node back on, and failed on its one 6 s try. Round 4 had the exit node off and passed. The check now retries for up to 30 s. |

### First round findings (2026-12-02)

**Bug 1: stale bypass routes after a network rejoin.**
- At 13:45 the hotspot rejoined, and at 14:20 the Mac moved to home Wi-Fi. After both, every SSH reconnect failed at once with `Can't assign requested address`.
  - The first outage lasted 3 minutes, until a manual reconnect.
  - The second lasted 19 minutes, through a sleep, then failed over to a backup VPS that refused the connection.
- The helper had rebuilt its routes at 14:20:25 for the new network. When macOS later re-applied an address with the same value, the VPS host route kept the old address object, and the helper saw no change to react to.
- Fix: when a reconnect or fresh worker fails this way, the app asks the helper (`refresh_routes`) to delete and re-add its bypass routes and DNS bindings. It asks at most every 10 s.

**Bug 2: only one helper repair per connection.**
- `kill-hev` used the only repair, so the helper restart 8 s later disconnected the VPN.
- Repairs now share a budget of 3 per 10 minutes.

**Script fixes.**
- The VPS address came from the first `@` argument on the SSH command line, which was not the destination. As a result, `routes` reported "VPS SSH traffic bypasses the tunnel" as failed, and `leak` counted the real SSH packets as leaks. The address now comes from the SSH workers' TCP connections.
- ICMPv6 to the router's global address (the same /64 as the Mac) counted as a leak; on-link neighbors now count as LAN.
- `restart-helper` printed old helper-log lines from earlier builds, so the "rejected … peer code identity" lines were not from this test.
- The soak now survives Ctrl-C.

**Still open.**
- `kill-hev` took 22 s from the kill to the repair starting, while a helper restart is repaired in 1–3 s. The new stage timings in `fault kill-hev` will show whether the helper's cleanup or the app's detection takes the time.

### Second round: what to run

Build from `test/sprint4-mac-validation`. The app asks for an admin password once to update the helper (protocol 10). Then:

1. **Session 1** in full, with Tailscale quit. `fault kill-hev` and `fault restart-helper` should now both pass, including "tunnel still up 10 s later".
2. **Session 2**: `routes` and `leak 120 recovery`. Both should now pass outright.
3. **Session 3** with at least one hotspot ⇄ Wi-Fi switch. After each switch, the app log should show "Asked the helper to rebuild bypass routes" and then "route rebuild requested by the app", and traffic should come back within about 30 s without a manual reconnect.
4. The **Tailscale exit-node change check** (same Tailscale account; you switch the exit node while connected).

### Second round findings (2026-12-02)

**Bug 1 fix confirmed.** Every `Can't assign requested address` failure was followed by "route rebuild requested by the app" and a reconnect within 7–15 s.

**Bug 3: long outages with a healthy-looking tunnel.**
- After switching from home Wi-Fi back to the hotspot, system traffic failed for about 19 min (16:01–16:20), and later for 13 min (17:02–17:15) after a wake.
- During both, the app saw nothing wrong. It recorded no events, and its own website check through its SOCKS port passed 10/10 at 16:02:45, while the script's request through the tunnel interface failed.
- The app held about 1,150 open files (normally 200–400), and hev used 50–60 MB (normally 20–35 MB). Both outages ended on their own, with the same SSH workers.
- So the SSH side worked, and the fault was between the system and the app: DNS, the utun routes, or hev. The data cannot yet tell which. The soak now tests each layer whenever a sample fails (see the `diag` column below).

**Bug 4: failover to a slower backup VPS after a wake.**
- At 18:15, right after a 33-minute sleep, two reconnect attempts failed with `Network is unreachable` before Wi-Fi was back. They counted as server failures, so the app moved from the Tokyo VPS (114 ms) to the GCP backup (230 ms) for the rest of the session.
- Fix: `Network is unreachable` and `Network is down` are now local faults, like `Can't assign requested address`. They never count toward failover. Only a missing source address asks the helper to rebuild routes.

**Leaks in the Recommended profile.**
- The 47 packets came from Chrome, Electron apps, `node`, Cloudflare WARP and Tailscale.
- macOS keeps a TCP connection on the interface it started on, so connections opened before Connect stay outside the tunnel until they close. The capture began 30 s after Connect, and Strict PF blocked all of it.
- The leak check now marks connections whose opening (SYN) it did not see as "opened before the capture". If all leaked traffic is like that, it reports a warning that explains it. Any new connection outside the tunnel still fails.
- Cloudflare WARP is treated like Tailscale: another VPN client whose own traffic uses Wi-Fi by design.
- One packet was SSH to the second VPS, from a terminal `ssh`, not from the app.

**`restart-helper` rebuilds rather than adopts.**
- Both runs ended with the app repairing the tunnel ("tunnel helper stopped unexpectedly", repaired in 1–12 s), not with the new daemon adopting the run, and the daemon log showed nothing.
- The likely cause: launchd ends the daemon's whole process group when it restarts the daemon, so the run dies with it.
- The script now reports adoption as PASS or WARN, and follows the daemon log live.

**Script fixes.**
- `kill-hev` printed "cleanup after ? ms" and no log. The helper deletes the killed run's folder within a second of the repair, before the script polled it. The script now follows the run's log live from before the kill, with each line stamped in ms since the kill. This will show where the 21–23 s goes.

**From the round 2 app log (`logs/disconnects.log`).**
- **The `kill-hev` delay is the helper's cleanup.** The helper noticed the kill within 1 s (15:43:48), but its cleanup took 20 s (until 15:44:08). Once the app saw the run stop, it rebuilt the tunnel in under 1 s. When hev dies, macOS removes its utun along with every route bound to it. The six `route delete … -interface utun8` commands in the cleanup could not find the interface, so `route` fell back to looking up "utun8" as a host name, and each delete stalled. Fix: the cleanup skips those deletes when the interface is already gone. This changes `vpn-helper.sh`, so the app asks for the admin password once on Connect to update the helper.
- **The log shows nothing during either long outage**, but that proves nothing. The SOCKS server could log only 30 trace lines and 40 error lines per connection, and both budgets had run out within minutes. Fix: at most 10 trace and 20 error lines per minute, refilled every minute. Each new minute's first line notes how many lines the previous minute dropped.
- **Both outages began right after the same sequence.** The Mac moved from home Wi-Fi to the hotspot. A fresh worker failed with `Can't assign requested address`. The helper rebuilt its routes twice in one second: once for the network change, once on the app's request. Then the pool swapped to 2 fresh workers, which passed the website check. In round 3, the per-minute log, the soak's `diag` column and a support bundle exported during an outage should show which layer stops.

### Third round: what to run

Pull the branch, quit the app, rebuild and open it. The app asks for the admin password once on Connect, to update the helper. Then:

1. Copy `logs/disconnects.log` from the repository folder on the Mac into `test_results/` (done for round 2).
2. **Session 1**, with Tailscale **and Cloudflare WARP** quit. Connect, wait a minute, then run `leak 60`. Expected: PASS, or at most the "opened before the capture" warning. Then run `fault kill-hev`: the helper's cleanup should now finish in about 1 s, and traffic should be back in a few seconds instead of 23 s. Then run `fault restart-helper`. Keep the full output of both.
3. **Session 2**: `leak 90` in a second Terminal window while `fault restart-helper` runs in the first. This checks for leaks while the run is rebuilt.
4. **Session 3**: `soak 180`, with at least one home Wi-Fi → hotspot switch and one sleep of 20 minutes or more. When a sample fails, note the `diag` column:
   - `dns:fail ip:ok socks:ok`: DNS through the tunnel is broken.
   - `dns:fail ip:fail socks:ok`: the tunnel interface or hev is broken.
   - `socks:fail`: the SSH side is broken.

   After a long sleep, the app should reconnect to the same VPS, not a backup. During an outage, also export a support bundle.
5. The **Tailscale exit-node change check** (same Tailscale account; you switch the exit node while connected).

### Third round findings (2026-12-03)

**The Mac ran the previous build.** The helper's "Killed: 9" message points at line 1042 of `vpn-helper.sh`, which is the main loop's end only in `3564234`, and the SOCKS server stopped logging after 30 trace lines, as in that build. So the 20 s cleanup fix and the per-minute log limit in `273d860` were not tested. Round 4 starts by checking the build.

**Bug 3 narrowed to DNS.**
- In both outages, new TCP connections through the tunnel worked (`ip:ok`, `socks:ok`), but name lookups failed (`dns:fail`). Apps fail because they cannot resolve names.
- As in round 2, the app held 1,100–1,230 open files during each outage, against 170–540 otherwise, and hev's memory rose to 46–74 MB. Neither outage's end matched anything the app did: the first ended about a minute after a routine pool refresh, the second with nothing in the app's log.
- A lead, not yet proven: hev runs with launchd's default limit of 256 open files. Its own attempt to raise the limit asks for more than macOS allows, so it fails. hev uses two descriptors for every UDP session, DNS included, and keeps each session for its 10-minute read-write timeout. After a network change, DNS retries could fill its descriptors, so new lookups fail. This lead does not explain why new TCP connections still worked.
- Fix: the helper now starts hev with a limit of 10,240 open files, and says so in its log if it cannot raise it.
- To prove or rule out the lead:
  - The soak records hev's open files (`fds app/hev`).
  - `diag` separates the lookup layers: `udp53` (hev's UDP relay and the app's DNS forwarder), `tcp53` (TCP, skipping the forwarder), and `ns` (the nameserver macOS uses).
  - At the start of each outage, the soak saves hev's sockets by kind and the end of hev's own log to `…-outages.txt`.

**Bug 5: failover during dark wakes.**
- Overnight, with the Mac asleep, the app moved from the Tokyo VPS to GCP-east at 03:07, then to GCP-central at 06:49.
- Each time, the failing attempts happened while the network was down (`up:` with no interface) or within 12 s of it coming back. ssh exited with status 255 and no message, so the attempts counted as server failures.
- Two causes, both fixed:
  - ssh's last error line could be dropped. The app stopped reading ssh's error output as soon as the process exited, sometimes before reading its last line. The reader now runs until the end of the output, and the app waits up to 0.5 s for that line instead of 0.1 s.
  - A failed attempt now never counts toward failover if the path has no physical uplink, or if the path changed during the attempt or in the 15 s before it.
- Otherwise the session stayed up all night through repeated dark wakes, reconnecting each time.

**Script fixes.**
- `leak`: the step that names each leaking process used `x == "old" ? … : …` unparenthesized inside `printf`. macOS awk rejects that, and the step crashed. With no attribution, the verdict fell through to "only other VPN clients leaked". The expression is fixed, and every awk program in the script now parses with the one true awk (the awk macOS ships). If attribution ever produces nothing again, the check fails and lists the raw destinations instead.
- `soak`: hev's open files, the extra `diag` layers, and the outage details file, as above.

### Fourth round: what to run

About 30 minutes plus a 3-hour soak; the overnight check can follow the soak directly. Run every command in Terminal from the repository folder on the Mac.

#### 0. Prepare (5 min)

1. Quit SwiftSshVPN.
2. Update and rebuild:
   ```
   git checkout test/sprint4-mac-validation
   git pull
   ./build-app.sh
   open build/SwiftSshVPN.app
   ```
3. Quit **Tailscale** and **Cloudflare WARP**.
4. Optional: move the old `swiftsshvpn-*` files off the Desktop, so this round's reports are easy to pick out.

#### 1. Session 1: Recommended profile (about 15 min)

1. Choose the **Recommended** profile and click **Connect**. **The app must ask for the admin password**, because the helper changed. If it does not, the old build is still running: go back to step 0.
2. Wait 1 minute, then run:
   ```
   Scripts/mac-validate.sh leak 60
   Scripts/mac-validate.sh fault kill-hev
   Scripts/mac-validate.sh fault restart-helper
   ```
3. Click **Disconnect**, then run:
   ```
   Scripts/mac-validate.sh cleanup
   ```

Expected:

- `leak 60`: PASS, or at most the "opened before the capture" warning, and no awk error.
- `fault kill-hev`: the killed run's helper log includes "utunN is already gone". The cleanup finishes in about 1 s, not 20 s, and traffic is back within a few seconds.
- `fault restart-helper`: traffic keeps flowing. A WARN that the run was rebuilt rather than adopted is still expected (an open issue).
- `cleanup`: every line passes.

#### 2. Tailscale exit-node change check (about 5 min)

The same Tailscale account throughout; only the exit node changes. This needs two exit nodes in the tailnet; skip it with only one.

1. Start Tailscale and choose exit node **A**.
2. Click **Connect** in SwiftSshVPN.
3. While connected, choose exit node **B** in Tailscale's menu.
4. Click **Disconnect**.

Expected: Tailscale still shows **B**. Note what it shows. From here on, use Tailscale as usual.

#### 3. Soak (3 hours)

1. With the **Recommended** profile, click **Connect**, then run:
   ```
   Scripts/mac-validate.sh soak 180
   ```
2. Leave that Terminal window open and use the Mac normally. During the run, also:
   - switch from home Wi-Fi to the hotspot (and back, if you like)
   - sleep the Mac for **20 minutes or more**, then wake it
3. Optional: if the internet fails during the soak, export a support bundle (**Diagnostics → Export Support Bundle…**) while it is failing.
4. When the soak ends, **do not disconnect**. Go straight to step 4.

#### 4. Overnight check

1. Leave the VPN connected and let the Mac sleep overnight.
2. The next morning, before anything else, note the server the app shows. It should still be the Tokyo VPS (e2-ubuntu, 138.2.31.190). The log should show no "Auto-failing over".
3. Click **Disconnect**, then run:
   ```
   Scripts/mac-validate.sh cleanup
   ```

#### 5. What to send back

Put everything in `test_results/round4/` on the review machine, so the round 3 files with the same names are not overwritten:

- From the Desktop:
  - `swiftsshvpn-leak-*.txt`
  - `swiftsshvpn-fault-*.txt` (two files)
  - `swiftsshvpn-cleanup-*.txt`
  - `swiftsshvpn-soak-*.txt` and `swiftsshvpn-soak-*.csv`
  - `swiftsshvpn-soak-*-outages.txt`, if one was written. If none exists, the soak had no outages.
- `disconnects.log` and `disconnects.log.1` from `logs/` in the repository folder, copied after the overnight check.
- The support bundle, if one was exported.
- What Tailscale showed in step 2.

If the internet does not work after Disconnect at any point, follow "If the network gets stuck" above before rebooting.

### Fourth round findings (2026-12-03)

**Confirmed fixed.** The helper's cleanup after a hev crash now takes 0.5 s instead of 20 s. The Tailscale exit node chosen during the VPN survives Disconnect.

**Bug 3 found: hev runs out of UDP session slots.**
- The vendored hev's lwIP has a fixed table of 1,024 UDP slots (`MEMP_NUM_UDP_PCB` in `third-part/lwip/src/ports/include/lwipopts.h`, with `MEMP_MEM_MALLOC` off). Its listener takes one; every UDP flow (one per DNS query source port) takes another.
- hev keeps a UDP session, and its slot, until the session's SOCKS control connection closes or its 10-minute read-write timeout passes.
- When the table is full, `udp_input` drops each new flow without a log line. TCP has its own table of 4,096, so TCP keeps working.
- The soak matches this exactly:
  - After the network flapped at 10:35–10:37, hev's open files held flat at 3,084–3,096 until 10:44. Each UDP session holds three descriptors (one TCP control connection and a UDP socket, which hev duplicates), so this is 1,023 sessions plus hev's own files.
  - hev logged nothing from 10:37 to 10:47: the dropped flows never reached its SOCKS code.
  - DNS worked again at 10:44–10:48 as the first sessions timed out, failed again from 10:49 while those freed slots filled, and recovered for good at 10:56, when hev's open files fell from 2,632 to 417.
- Flows pile up fastest while DNS is failing. After the network switch at 10:26, retries with new source ports took hev from 1,127 to 3,081 open files in 80 s.
- Full reconnects hid the problem: the kill switch closes every SOCKS connection, so all of hev's UDP sessions end with it. A pool refresh does not close them, and the long outages followed pool refreshes.
- hev's file limit was not the cause. With the round 3 fix, hev went well past 256 open files.
- The vendored hev binds its UDP listener to port 53 and answers other UDP with "port unreachable", so every hev UDP session is DNS.

**Fix.** The app closes each UDP ASSOCIATE's control connection 30 s after opening it (120 s when the udpgw relay is on). This ends hev's session and frees its slot. A DNS exchange takes seconds. If a client sends again on the same flow, hev opens a new association. At most about 30 s of flows now hold slots, against 10 minutes before.

**Script changes.**
- `leak` prints each leaked flow's protocol. A UDP flow is marked "the capture cannot tell when it started", because there is no SYN to see.
- `soak` records hev's UDP and TCP sockets separately (`hev udp N tcp N`, CSV columns `hev_udp` and `hev_tcp`). With the fix, hev's TCP sockets should stay in the hundreds.

### Fifth round: what to run

About 15 minutes plus a 3-hour soak, then the overnight check. The round 4 overnight check moved here: this build has the same dark-wake failover fix (`8f9041a`), and the UDP change does not touch failover.

#### 0. Prepare (5 min)

1. Quit SwiftSshVPN.
2. Update and rebuild:
   ```
   git checkout test/sprint4-mac-validation
   git pull
   ./build-app.sh
   open build/SwiftSshVPN.app
   ```
3. Check the build: this command must print `1`.
   ```
   grep -c "The app ends each UDP session" build/SwiftSshVPN.app/Contents/Resources/vpn-helper.sh
   ```
4. Quit **Tailscale** and **Cloudflare WARP** for step 1.

#### 1. Leak check with fresh connections (about 5 min)

1. Choose the **Recommended** profile and click **Connect**. The app asks for the admin password, because the helper changed.
2. Quit Chrome completely (**⌘Q**) and open it again, so that its connections start inside the tunnel. Browse a few Google pages.
3. Wait 1 minute, then run:
   ```
   Scripts/mac-validate.sh leak 60
   ```

Expected: PASS, or only flows marked "opened before the capture". Any other leaked flow now shows TCP or UDP. A Chrome flow opened after the restart means Chrome is bypassing the tunnel's routes.

#### 2. Soak (3 hours)

1. Start Tailscale again if you use it. Stay connected with **Recommended** and run:
   ```
   Scripts/mac-validate.sh soak 180
   ```
2. Use the Mac normally. As in round 4, switch between home Wi-Fi and the hotspot a few times, and sleep the Mac for 20 minutes or more once.
3. When the soak ends, **do not disconnect**. Go straight to step 3.

Expected:

- Outages only during the network switches and the wake, each a sample or two long.
- No run of failed samples reading `udp53:fail tcp53:ok`.
- hev's TCP sockets (`hev udp N tcp N`) stay in the hundreds and fall back within a minute after a switch.

#### 3. Overnight check

1. Leave the VPN connected and let the Mac sleep overnight.
2. The next morning, before anything else, note the server the app shows. It should still be the Tokyo VPS (e2-ubuntu, 138.2.31.190).
3. Click **Disconnect**, then run:
   ```
   Scripts/mac-validate.sh cleanup
   ```

Expected: the night's dark wakes show reconnects in `disconnects.log`, but no "Auto-failing over to backup VPS" and no switch away from Tokyo.

#### 4. What to send back

Put everything in `test_results/round5/`:

- From the Desktop: `swiftsshvpn-leak-*.txt`, `swiftsshvpn-soak-*.txt`, `swiftsshvpn-soak-*.csv`, `swiftsshvpn-soak-*-outages.txt` if one was written, and `swiftsshvpn-cleanup-*.txt`.
- `disconnects.log` and `disconnects.log.1` from `logs/` in the repository folder, copied after the overnight check.
- The server the app showed in the morning.

### Fifth round findings (2026-12-04)

**The UDP slot fix works.** In round 4, two DNS-only outages lasted 10 and 7 minutes. In round 5 every outage lasted one sample, at a switch or a wake, and DNS never failed on its own.

**hev's UDP table can still fill for under a minute.** Right after a network switch, clients re-resolve everything and retry from new source ports. hev reached 1,023 DNS sessions twice within 30 s, which means more than 34 new DNS flows a second. While the table is full, new DNS queries are dropped until older sessions end, which can add up to 30 s to a recovery. It no longer causes long outages. Two changes would lower the peak (execution plan, N2 and N4): answer failed queries with SERVFAIL so clients stop retrying, and end each association sooner, about 10 s, since a DNS exchange takes seconds.

**Dark-wake failover (bug 5) is fixed.** Overnight, every dark-wake error was a local network fault, and none counted toward failover.

**Script changes.**
- `cleanup` retries the internet check for up to 30 s, because Disconnect turns the Tailscale exit node back on and Tailscale takes a few seconds to carry traffic.
- `soak` prints a note when the sudo ticket expires during a sleep, since hev's sockets and log can no longer be read.
- `leak` (during the round): ICMP error replies are not leaks, and QUIC counts as UDP.

**Still open:** a helper daemon restart rebuilds the run instead of adopting it (execution plan, Defer).

