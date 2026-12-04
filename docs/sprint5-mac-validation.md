# Sprint 5 Mac validation (round 6)

Sprint 5 (PR #12) implements the execution plan's N2 and N3:

- **N2:** the DNS forwarder answers SERVFAIL when a query fails or reaches its 5 s deadline, and limits how much work it queues.
- **N3:** the helper-only repair keeps the kill switch on when activation fails.

This round checks both on the Mac. The scripts and checks are described in [sprint4-mac-validation.md](sprint4-mac-validation.md).

## What to run

About 30 minutes plus a 3-hour soak. Run every command in Terminal from the repository folder.

### 0. Prepare (5 min)

1. Quit SwiftSshVPN.
2. Update and rebuild:
   ```
   git fetch
   git checkout sprint5/dns-limits-repair-protection
   git pull
   ./build-app.sh
   open build/SwiftSshVPN.app
   ```
3. Quit **Tailscale** (System Settings → VPN, switch Tailscale off) and **Cloudflare WARP** for steps 1 and 2.

### 1. Strict Kill Switch faults (about 10 min)

Choose the **Strict Kill Switch** profile and click **Connect**. The app asks for the admin password, because the helper changed.

1. In a second Terminal window, start a capture:
   ```
   Scripts/mac-validate.sh leak 90
   ```
2. In the first window, straight away:
   ```
   Scripts/mac-validate.sh fault kill-hev
   ```
3. When both have finished, repeat with the helper daemon:
   ```
   Scripts/mac-validate.sh leak 90
   ```
   and in the first window:
   ```
   Scripts/mac-validate.sh fault restart-helper
   ```

Expected:

- Both `leak` captures: PASS, or only flows marked "opened before the capture". Nothing leaves outside the SSH connection while the tunnel is repaired.
- `kill-hev`: traffic back within a few seconds.
- `restart-helper`: traffic back, and the kill switch rules unchanged. If the app rebuilds the run, its log should say "the replacement takes it over before starting" instead of the old warning "system kill switch activation before repair failed".

Click **Disconnect**, then run `Scripts/mac-validate.sh cleanup`.

### 2. Soak with network switches (3 hours)

1. Start Tailscale again if you use it. Choose **Recommended**, click **Connect**, and run:
   ```
   sudo -v
   Scripts/mac-validate.sh soak 180
   ```
2. Use the Mac normally. Switch between home Wi-Fi and the hotspot at least four times, and sleep the Mac once for 20 minutes or more.
3. When it ends, click **Disconnect** and run `Scripts/mac-validate.sh cleanup`.

Expected:

- **Main point of this round:** hev's sockets after each switch stay well below a full table (`hev udp 2046 tcp 1026` means full). Round 5 filled it twice.
- Outages only during switches and the wake, each one sample long.
- No run of failed samples reading `udp53:fail tcp53:ok`.

If you keep the session for an overnight check as well, that is a bonus, not required.

### 3. What to send back

Put everything in `test_results/round6/`:

- From the Desktop: `swiftsshvpn-leak-*.txt` (two), `swiftsshvpn-fault-*.txt` (two), `swiftsshvpn-cleanup-*.txt` (two), `swiftsshvpn-soak-*.txt`, `swiftsshvpn-soak-*.csv`, and `swiftsshvpn-soak-*-outages.txt` if one was written.
- `disconnects.log` and `disconnects.log.1` from `logs/` in the repository folder.
- A support bundle exported after the soak (**Diagnostics → Export Support Bundle…**). Its counters show how often DNS answered SERVFAIL, hit a limit or reached its deadline.

## Round 6 findings (2026-12-04)

Build `9446f65` (code from `8d913d5`).

**Strict Kill Switch, `kill-hev`: passed.**
- The leak capture was clean (only LAN packets).
- The helper noticed the kill in 349 ms, and traffic was back after 2 s.

**Strict Kill Switch, `restart-helper`: failed. 119 packets left en0 outside the tunnel.** They included:
- new UDP flows (WebKit QUIC to Meta)
- new TCP connections (Google)
- Tailscale's own traffic

The N3 part worked as designed:
- The app logged "keeping traffic blocked and retrying" while the old daemon shut down.
- It then logged "the replacement takes it over before starting".
- Traffic was back 6 s after the restart.

The gap was in the daemon:
- Its SIGTERM handler stopped the run and **released the PF anchor and token**.
- The journal it left had no app PID, so the new daemon chose cleanup rather than keepProtection.
- PF stayed off from the restart (about 09:23:58) until the app's protected start at 09:24:01.

The script reported "kill switch rules unchanged (17)", because it only compared the counts before and after.

**Fixed in `2a6bb07`:**
- **On SIGTERM**, the daemon keeps PF loaded when the app that owns it is still alive.
- **The owner's app PID** is recorded with PF ownership, so the next daemon keeps protection for the app's repair.
- **Uninstall** releases the anchor and token itself.
- **`fault restart-helper`** now samples the anchor every ~0.1 s through the restart and fails on any sample with no rules.

**Soak: passed, with one finding for N4.**

The run lasted 176 samples:
- 120 against e2-ubuntu
- then, from 11:32, 54 against a second VPS, after a manual reconnect

There were three network changes:
- 09:31: hotspot → home Wi-Fi
- 09:39: back to the hotspot
- 11:31: the hotspot gave the Mac a new address on the same gateway

There was no sleep of 20 minutes or more.

Outages and DNS:
- **Two samples without traffic**, each one sample long at a switch.
- **No run of `udp53:fail tcp53:ok`.**
- **The 5 s DNS deadline answered SERVFAIL three times**, all inside switch windows (09:31:17, 11:31:08, 11:31:09).
- The support bundle covers only the session after 11:32:
  - DNS answered 325 queries.
  - 49 upstream failures were all retried successfully.
  - There were no overloads and no expired deadlines.

**hev's table:**
- **After the 11:31 address change, it was full:** 2,046 UDP and 1,029 TCP at 11:31:55, with `udp53:fail tcp53:ok` in that sample.
- **After the two Wi-Fi switches, it was half full:** 1,148 and 816 UDP.

Each switch stopped traffic for about 20 s:
1. Fresh workers failed with "Can't assign requested address".
2. For about 10 s, nothing retried them.
3. The liveness probes then escalated to a full reconnect, which took 3–6 s.

Every UDP flow that started during the outage held a hev slot for the 30 s association lifetime. SERVFAIL ends DNS retries sooner, but QUIC and other UDP still open a new session per attempt. This is N4's trigger: shorten the association lifetime, and shorten the switch outage itself.

**Cleanup: passed both times.**

## Round 6b: what to run (about 10 minutes)

Only the Strict Kill Switch helper restart needs repeating.

1. Quit SwiftSshVPN, then update and rebuild:
   ```
   git pull
   ./build-app.sh
   open build/SwiftSshVPN.app
   ```
2. Choose **Strict Kill Switch** and click **Connect**. The app asks for the admin password, because the helper changed.
3. In a second Terminal window, run `Scripts/mac-validate.sh leak 90`. Wait for `INFO  capturing en0 for 90 s`.
4. In the first window, straight away, run `Scripts/mac-validate.sh fault restart-helper`.
5. When both have finished, click **Disconnect** and run `Scripts/mac-validate.sh cleanup`.

Expected:
- **`leak`:** PASS, or only flows marked "opened before the capture". Tailscale's traffic counts if Tailscale is on, so switch it off in System Settings → VPN first.
- **`fault restart-helper`:** a new PASS line, "kill switch rules stayed loaded throughout the restart".
- **The daemon log section** shows "keeping kill-switch protection for hand-over".
- The WARN "the live run did not survive the restart" is still expected; adopting the run is separate work.

Put the three reports and `disconnects.log` in `test_results/round6b/`.

## Round 6b findings (2026-12-04)

Build `a35bde3`. Passed.

**The capture was clean** (`PASS no packets to the internet outside the SSH connection`):
- The restart at 14:03:29 fell inside the 90 s capture.
- Tailscale was still running. Under the Strict Kill Switch none of its traffic got out, because PF stayed loaded.

**The anchor kept its 17 rules in all 287 samples** taken over the 10 s around the restart.

The daemon log shows the hand-over:
- **64 ms:** "Stopping with the app still connected; keeping the kill switch for the next daemon"
- **908 ms:** "Previous run is gone but its app is alive; keeping kill-switch protection for hand-over"

The app's repair:
- waited while the old daemon shut down
- then logged "the replacement takes it over before starting"
- had traffic back 4 s after the restart

The run is still rebuilt rather than adopted (WARN, as expected). That is tracked in the plan.

## Results

| Date | Build | Check | Result | Notes |
|---|---|---|---|---|
| 2026-12-04 | `9446f65` | Strict PF `kill-hev` + leak | Passed | Leak capture clean; traffic back after 2 s |
| 2026-12-04 | `9446f65` | Strict PF `restart-helper` + leak | **Failed** | 119 packets left en0: the daemon released PF on SIGTERM. Fixed in `2a6bb07` |
| 2026-12-04 | `9446f65` | Soak | Passed, N4 triggered | Outages one sample each at switches; hev's UDP table full once after an address change |
| 2026-12-04 | `9446f65` | Cleanup ×2 | Passed | |
| 2026-12-04 | `a35bde3` | Strict PF `restart-helper` + leak (6b) | Passed | Capture clean through the restart (14:03:29); rules loaded in all 287 samples; traffic back after 4 s |
| 2026-12-04 | `a35bde3` | Cleanup (6b) | Passed | |
