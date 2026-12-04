# Sprint 6 Mac validation (rounds 7 and 7b)

Sprint 6 implements the first part of the execution plan's N4, using what round 6 showed ([sprint5-mac-validation.md](sprint5-mac-validation.md)):

- **Shorter switch outage.** After a network switch, fresh SSH workers often fail for a few seconds with "Can't assign requested address". The app used to keep the old (dead) workers and wait about 10 s for the liveness probes. It now retries fresh workers after 2, 3 and 4 s, and asks the helper to rebuild routes when the source address is missing.
- **Shorter DNS associations.** hev's UDP sessions (DNS only) end after 10 s instead of 30 s.

Together these should keep hev's UDP table well below full after a switch.

## What to run

About 5 minutes of setup plus a 3-hour soak. Run every command in Terminal from the repository folder.

### 0. Prepare

1. Quit SwiftSshVPN.
2. Update and rebuild:
   ```
   git fetch
   git checkout sprint6/faster-switch-recovery
   git pull
   ./build-app.sh
   open build/SwiftSshVPN.app
   ```
   The helper did not change, so no password prompt is expected.

### 1. Soak with network switches (3 hours)

1. Choose **Recommended** (the profile you normally use), click **Connect**, and run:
   ```
   sudo -v
   Scripts/mac-validate.sh soak 180
   ```
2. During the soak, without reconnecting or changing server:
   - Switch between home Wi-Fi and the hotspot **at least four times**, a few minutes apart.
   - Once, turn the hotspot off and on again while connected to it, so the Mac rejoins it (round 6's full table came from such a rejoin).
   - Sleep the Mac once for 20 minutes or more.
3. When it ends, click **Disconnect** and run `Scripts/mac-validate.sh cleanup`.

Expected:

- **hev's UDP sockets stay well below full** (`hev udp 2046` is full) in every sample, switches included.
- **Each switch recovers within a few seconds.** The log should show `retrying in 2 s`, then `network refresh complete`, instead of waiting for "independent tunnel liveness probes failed". I measure this from `disconnects.log`.
- At most one sample without traffic per switch or wake.
- No `udp53:fail tcp53:ok` sample.

### 2. What to send back

Put everything in `test_results/round7/`:

- From the Desktop: `swiftsshvpn-soak-*.txt`, `swiftsshvpn-soak-*.csv`, `swiftsshvpn-soak-*-outages.txt` if one was written, and `swiftsshvpn-cleanup-*.txt`.
- `disconnects.log` and `disconnects.log.1` from `logs/` in the repository folder.
- A support bundle exported before you disconnect (**Diagnostics → Export Support Bundle…**).

## Round 7 findings

A 3-hour soak on `ff0689c`, 14:49 to 17:50, with a 76-minute sleep. The app log shows at least 11 network changes; the soak, which samples once a minute, counted 6. 101 samples: 89 had traffic and 12 did not, in 6 outages. The tunnel never went down. The leak, fault and cleanup files from 14:02 to 14:04 are round 6b's, copied again, so they are not counted here. No support bundle came back.

**Where Sprint 6 worked:**

- **Switch with live workers.** When the old workers survived the switch, the new retries did their job. At 15:16 the log shows `retrying in 2 s`, then fresh workers, then `network refresh complete` 5 s after the switch, with no failed sample.
- **DNS answers.** No sample read `udp53:fail tcp53:ok`.
- **hev's table drained quickly.** Outside one sample, hev's UDP sockets stayed at 204 or fewer, and usually under 15.
- **Wake from sleep.** The 76-minute sleep cost one failed sample.

**What was still slow.** Most switches here dropped the interface for 1 to 3 s (`Path changed (up:)`). That kills the old workers with "Network is unreachable", so the app does a full reconnect instead of the refresh Sprint 6 changed. Those reconnects took 22 to 29 s (14:51, 15:17, 17:46, 17:47) for two reasons:

1. **The helper adds the VPS route too early.** The helper notices a switch as soon as the new gateway and address appear, while macOS is still changing the interface's addresses. The VPS route it adds then keeps a source address that disappears a moment later, so SSH fails with "Can't assign requested address".
   - Across rounds 6 and 7, the first SSH attempt after the helper's own refresh failed this way 31 times out of 34.
   - The first attempt after a rebuild about a second later worked 30 times out of 31.
   - The app asks for that rebuild, but only once every 5 s, and sometimes before the helper's own refresh has even run.
2. **The reconnect loop backed off.** It waited 1, 2, 4 and then 8 s between attempts, although every failure was local and instant. At 17:47 the route was fixed at :22, but the next attempt waited until :29.

At 17:56, after the soak, a hotspot rejoin happened to get its rebuild one second after the switch. That reconnect took 7 s, which is what these fixes aim to make normal.

**hev near full once.** At 14:51:42, hev held 1,696 UDP and 848 TCP sockets (full is 2,046 UDP). That was the moment the 28 s reconnect finished. The kill switch had been blocking until then, and every DNS query was answered with SERVFAIL at once. Even so, each association, one per retry, held a slot for 10 s. By the next sample the count was 204, and then 12.

**The home Wi-Fi was poor this time.** All 4 samples taken on home Wi-Fi failed, against 7 good samples there in round 6. ssh's own TCP connect to the VPS took 10 to 12 s or timed out ("Connection timed out during banner exchange", "Operation timed out"). The liveness probes failed twice in 3 minutes there (17:09, 17:10), and 5 of 10 website checks passed at 15:15. These are failures before SSH starts, on that network's path to the VPS, so the app cannot fix them. Round 7b checks that path without the VPN.

**Fixes on `sprint6/faster-switch-recovery`:**

- **Helper:** about 1 s after a network change, the helper adds the VPS route again (`tick_vps_route_followup`). It logs `added the VPS route again now that the network change has settled`. It does not log `network refresh complete`, so the app does not start another set of fresh workers.
- **App:** while reconnect attempts fail for local reasons, they are spaced 2 s apart for the first 20 s instead of 1, 2, 4, 8 s. A Mac that stays offline goes back to the ladder after that.
- **SOCKS server:** a DNS association opened while the kill switch blocks closes after 2 s instead of 10 s.

## Round 7b: what to run

The helper changed, so macOS asks for your administrator password once after the rebuild.

1. Quit SwiftSshVPN, then:
   ```
   git pull
   ./build-app.sh
   open build/SwiftSshVPN.app
   ```
2. Choose **Recommended**, click **Connect**, then:
   ```
   sudo -v
   Scripts/mac-validate.sh soak 120
   ```
3. During the soak, without reconnecting or changing server:
   - Switch between home Wi-Fi and the hotspot **at least six times**, a few minutes apart.
   - Twice, turn the hotspot off and on again while connected to it.
   - Stay on home Wi-Fi for at least 5 minutes once.
   - The sleep is optional; round 7 covered it.
4. Before you disconnect, export a support bundle (**Diagnostics → Export Support Bundle…**).
5. Click **Disconnect** and run `Scripts/mac-validate.sh cleanup`.
6. Optional, to check the home Wi-Fi's path to the VPS. On home Wi-Fi with the VPN disconnected, run this three times and note the `real` time of each:
   ```
   time ssh -o ConnectTimeout=15 -o BatchMode=yes <user>@<your VPS> true
   ```
   On a good path each run takes about 1 s. A run of 10 s or more, or a timeout, means the network is slow to reach the VPS. An authentication error is fine as long as it comes back quickly.

Expected:

- **Each switch recovers within about 10 s, including those that drop the interface.**
  - When the old workers die, the log shows `added the VPS route again`, then `Auto-reconnected OpenSSH pool` within a few seconds.
  - When they survive, it shows `network refresh complete (N fresh workers…)`.
- **hev's UDP sockets stay well below full** (2,046) in every sample.
- **At most one sample without traffic per switch.** Samples on home Wi-Fi count only if that network's own check (step 6) was fast.
- **No `udp53:fail tcp53:ok` sample.**

Put these in `test_results/round7b/`:

- From the Desktop: the soak `.txt`, `.csv` and `-outages.txt` files, the cleanup report, and the support bundle.
- From `logs/` in the repository folder: `disconnects.log` and `disconnects.log.1`.
- The three times from step 6, if you ran it.

## Round 7b findings

A 2-hour soak on `26c0a77`, 18:41 to 20:41, with a 3-minute sleep, then about 45 minutes of use until 21:26. The app log shows 12 network changes in the soak and 2 after it. 110 samples: 89 had traffic, 16 did not (7 outages), and 5 were taken while the VPN was off. The support bundle and cleanup came back clean (8 passed).

**Switches to the hotspot now recover in 3 to 7 s.** Round 7 took 22 to 29 s when a switch dropped the interface. Recovery times, from the switch to working workers:

| Time | Old workers | Recovery | Failed samples |
|---|---|---|---|
| 18:52 | survived | 6 s (fresh workers) | 0 |
| 18:59 | survived | 3.5 s | 0 |
| 19:04 | already reconnecting | 9 s | 0 |
| 19:33 | died (interface dropped) | 5 s (full reconnect) | 0 |
| 20:07 | died (interface dropped) | 6 s (full reconnect) | 2, see below |
| 21:23 (after the soak) | died | 7 s | not sampled |

- **The route follow-up works.** The helper logged `added the VPS route again` after each change. An attempt that failed with "Can't assign requested address" was followed by a working one within 2 to 4 s.
- **Local failures retry fast.** At 20:07:10 a reconnect failed locally, and the pool was back at 20:07:14.
- **hev's table stayed well below full.** The peak was 950 UDP sockets, once, just after the 18:52 switch. Round 7's peak was 1,696. Every other sample was under 620, and most were under 30.
- **DNS answers.** No sample read `udp53:fail tcp53:ok`.
- **Wake from sleep** (20:06, 208 s) recovered in 23 s on home Wi-Fi.
- **20:07 on the hotspot.** After the reconnect, the liveness probes failed twice in the next 90 s (20:07:53, 20:08:44). Each recovery took 3.5 s with fresh workers on the first try, so the hotspot was briefly not passing traffic.

**One switch failed: 19:10, to the hotspot with a new address (172.20.10.2).**
- From 19:10:13 to 19:11:32, five SSH attempts to the Seoul VPS (two sets of fresh workers, then three reconnects) all timed out. None failed with "Can't assign requested address".
- After the third reconnect the app failed over to Tokyo. The tunnel came down (5 samples), and plain HTTPS over the hotspot worked in every one of them.
- OpenSSH to Tokyo also timed out. The CSSH fallback then got a TCP connection but no SSH handshake, until the server closed it 2 minutes later (19:13:45).
- The connect to e2-ubuntu at 19:14 sat in "TCP preparing" until it was stopped at 19:15. At 19:16 it connected in 1 s.

So the hotspot carried HTTPS but not SSH to two VPSes for over a minute. That points to the network, not the routes. But it exposed a gap in the app: **the CSSH fallback had no deadline for the TCP connect and the SSH handshake.** It waited for the server, or forever.

**Home Wi-Fi is slow to the VPS regardless of the app.**
- With the VPN off, `ssh` to the tunnel's VPS took 10.8 s on home Wi-Fi. To another server, it took 8.8 s on home Wi-Fi and 1.4 s on the hotspot.
- With the VPN on, switches to home Wi-Fi took 14 to 32 s. Most attempts waited out the app's 12 s limit, or ssh reported "Connection timed out during banner exchange".
- The liveness probes escalated 4 times in the first 7 minutes there.
- After the soak, at 21:13, home Wi-Fi could not reach e2-ubuntu at all. The app failed over to GCP-east, which came up in 10 s.

These failures happen before SSH starts, on that network's path to the VPS, so the app cannot fix them.

**Tailscale.** At 18:40 no exit node was in use. From 19:16 an exit node was on (the helper paused it while connected), so the cleanup found it on.

**Fix on `sprint6/faster-switch-recovery`:**
- **CSSH sessions give up after 30 s without a finished handshake** (`SocketSession.defaultHandshakeDeadlineSeconds`).
- The deadline covers only the TCP connect and the SSH handshake. Host key approval and password prompts come after it, so the user's time is not counted.
- A failover target that does not carry SSH now fails in about 40 s (12 s of OpenSSH, then 30 s of CSSH), not after 2 minutes or never.
- The reason is classified as a timeout, not an authentication failure.

## Results

| Date | Build | Check | Result | Notes |
|---|---|---|---|---|
| 2026-12-04 | `ff0689c` | Soak with switches and a sleep (round 7) | Partly passed | Switches with live workers recovered in about 5 s. Wake cost one sample. No `udp53:fail tcp53:ok`. Switches that dropped the interface took 22 to 29 s: the helper added the VPS route too early, and the reconnect loop backed off. hev reached 1,696 UDP once, at the end of a 28 s reconnect. Home Wi-Fi was too slow to the VPS for SSH. |
| 2026-12-04 | `26c0a77` | Soak with switches and a sleep (round 7b) | Passed, with one network-caused failure | Switches to the hotspot recovered in 3 to 7 s, including those that dropped the interface (round 7: 22 to 29 s). hev peaked at 950 UDP. No `udp53:fail tcp53:ok`. One hotspot switch could not reach SSH on two VPSes for over a minute while HTTPS worked; the CSSH fallback then hung for 2 minutes, now bounded at 30 s. Home Wi-Fi took 10.8 s to open SSH to the VPS without the VPN. |
