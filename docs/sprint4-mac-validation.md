# Sprint 4 Mac validation procedure

This document covers the Sprint 4 release checks that need a real Mac: the integration matrix, the packet-leak checks and the extended soak. They are listed under "macOS integration tests", "Packet and route validation" and "Release gates" in [the execution plan](ssh-vpn-stability-comprehensive-execution-plan.md).

Most checks are automated by `Scripts/mac-validate.sh`:

- Each run prints `PASS`, `FAIL`, `WARN` and `INFO` lines and ends with a count.
- It saves a copy as `~/Desktop/swiftsshvpn-<check>-<date>.txt`.
- Commands that need root ask for your password once through `sudo`.

## Setup

1. Build and open the app from `main` (`./build-app.sh`, then open `build/SwiftSshVPN.app`). Quit any older copy first. If the app asks for an admin password on Connect, that is the helper re-authorizing the new build.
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
| `leak [secs] [recovery]` | VPN connected | Captures the physical interface with `tcpdump` while generating HTTPS, DNS, IPv6 and ICMP traffic. Every outbound packet to the internet that is not SSH to the VPS is a leak, and DNS sent to the router is flagged. With `recovery`, it freezes the SSH workers for the middle third of the capture, so the capture also covers a repair. |
| `fault freeze-ssh` | VPN connected | Freezes every SSH worker, so the tunnel looks blackholed. Expects bounded detection, new workers and traffic back. |
| `fault kill-hev` | VPN connected | Kills `hev-socks5-tunnel`. Expects the helper to repair the tunnel. |
| `fault restart-helper` | VPN connected | Restarts the privileged helper daemon. Expects traffic to keep flowing and the kill-switch rules to stay unchanged. |
| `soak [minutes]` | VPN connected | Every 60 s: app and hev memory, the app's open files, the SSH worker set, tunnel state, and reachability with latency. Writes a CSV, then summarizes it. |
| `cleanup` | After Disconnect | No utun, tunnel routes, VPS host route, kill-switch rules, hev or SSH workers left behind. Lists DNS per network service and the Tailscale exit node state, and checks that the internet works without the VPN. |

If the script cannot find the VPS address, set it explicitly, for example `VPS_IP=138.2.31.190 Scripts/mac-validate.sh routes`.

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
| | | 1 Recommended | | |
| | | 2 Strict PF | | |
| | | 3 Soak | | |
| | | Tailscale user change | | |
