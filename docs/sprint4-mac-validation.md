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
3. Quit Tailscale for sessions 1 and 2. Its own encrypted traffic leaves on Wi-Fi and would show up in the leak check, and the Strict PF profile blocks it anyway.

## Script commands

| Command | Run when | What it checks |
|---|---|---|
| `routes` | VPN connected | The VPS SSH route bypasses the tunnel. IPv4, IPv6 and DNS go through the tunnel. The LAN gateway stays on the physical interface. Tailscale addresses stay on Tailscale's interface. With the Kill Switch on, its PF rules allow the live tunnel. Exactly one hev process, SSH workers running, and traffic flowing. |
| `leak [secs] [recovery]` | VPN connected | Captures the physical interface with `tcpdump` while generating HTTPS, DNS, IPv6 and ICMP traffic. Every outbound packet to the internet that is not SSH to the VPS is a leak, listed with the process that owned the connection when it can be found. DNS sent to the router is flagged. Traffic to on-link IPv6 neighbors counts as LAN. If every leaked packet belongs to Tailscale, the result is a warning rather than a failure. With `recovery`, it freezes the SSH workers for the middle third of the capture, so the capture also covers a repair. |
| `fault freeze-ssh` | VPN connected | Freezes every SSH worker, so the tunnel looks blackholed. Expects bounded detection, new workers and traffic back. |
| `fault kill-hev` | VPN connected | Kills `hev-socks5-tunnel`. Expects the helper to repair the tunnel, and that the tunnel is still up 10 s later. Times each stage: the helper's cleanup, the app's new tunnel, traffic back. Prints the end of the killed run's helper log. |
| `fault restart-helper` | VPN connected | Restarts the privileged helper daemon. Expects traffic to keep flowing, the tunnel to still be up 10 s later, and the kill-switch rules to stay unchanged. Prints only the daemon log written since the restart. |
| `soak [minutes]` | VPN connected | Every 60 s: app and hev memory, the app's open files, the SSH worker set, tunnel state, reachability with latency, and the physical network. Writes a CSV, then summarizes it: outages, longest outage, network changes. Ctrl-C stops early and still prints the summary. |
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

## Manual check: Tailscale user change during VPN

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
| | | Tailscale user change | Not run | |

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
4. The **Tailscale user-change check**.
