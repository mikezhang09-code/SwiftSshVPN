# Sprint 11 Mac validation (UDP limits and idle cost)

Sprint 11 implements N8 of the [execution plan](ssh-vpn-stability-comprehensive-execution-plan.md): UDP limits, and a measurement of the idle cost before any change to the helper's watchdog.

## What changed

**Bounded udpgw queue (`UdpgwRelay.swift`).**
- **Before:** with the full UDP relay on, every datagram for the remote udpgw was queued for the ssh worker without limit. A stalled worker let that queue grow for as long as apps kept sending.
- **Now:**
  - At most 1 MB may wait, or be in flight on the libssh channel. Past that, new datagrams are dropped, as UDP allows, and counted as `udpRelayQueueDrops`.
  - A send completing on a libssh channel that was already replaced no longer tears down the current one.

**UDP receive buffer (`Socks5Server.swift`).**
- **Before:** the relay read each datagram from hev into a 4,096-byte buffer, allocated on every read. A larger datagram was cut short without notice.
- **Now:**
  - The buffer is 64 KB, enough for any UDP payload, and reused.
  - Reads use `recvmsg`, so a datagram that does not fit is detected (`MSG_TRUNC`). It is dropped, logged and counted as `udpTruncatedDatagrams`, rather than forwarded cut.

**When the association peak happened.**
- **Why:** round 9 found a peak of 562 UDP associations open at once, but not when it happened or whether the kill switch was on.
- **Now:**
  - The support bundle gives the peak's time (`udpAssociationsPeakAtUnix`) and whether the kill switch was blocking then (`udpAssociationsPeakWhileBlocked`).
  - Each time the peak reaches another 100, the log says so: `[UDP] 300 associations open at once, a new peak (kill switch off)`.

**Idle CPU of the app (`VPNManager`, `UiUpdateCoalescer`).**
- **Found:** bench1 showed the app at about 30% CPU at any load. With the main window closed and the Mac idle, `ps` still gave 9 to 37%. A 15 s `sample` of the app showed the main thread busy about two thirds of the time, almost all in SwiftUI recomputing views, including `MainView`'s log panel in its closed window.
- **Cause:** every change to a published property of `VPNManager` makes SwiftUI recompute every view that observes it, in open and closed windows alike. Each log line was published on its own, and the SOCKS server's traffic counters every 250 ms.
- **Now:**
  - Log lines and traffic counters are held back and reach the UI together, at most once a second, in the same update as the 1 s metrics.
  - Disconnect snapshots and support bundles read the log lines directly, so they still get every line at once.
  - The **Clear** button in the log panel clears both.

**Idle measurement (`Scripts/mac-validate.sh idle`).**
- **Why:** the helper's watchdog wakes every 250 ms and checks the network every 2 s with external commands. The plan says to measure before changing it, and changing it means a password prompt.
- **What it does:**
  - Takes one `powermetrics` sample of every process.
  - Prints the CPU time (ms per second) and wakeups per second of the app, the helper daemon, the helper script, hev and ssh.
  - Prints the same for exited processes, which include the helper's short-lived commands.

The helper is unchanged, so there is no password prompt.

## What to run

1. Build and open the app from this branch:
   ```
   git fetch
   git checkout sprint11/udp-limits
   ./build-app.sh
   open build/SwiftSshVPN.app
   ```
2. **Idle cost.** Connect in Full VPN mode, close the browser and other busy apps, and leave the Mac alone while this runs:
   ```
   Scripts/mac-validate.sh idle 120
   ```
   Then disconnect and run the same command again.

   Also, while connected and idle, with the main window closed, run:
   ```
   for i in 1 2 3 4 5 6; do ps -o %cpu= -p $(pgrep -x SwiftSshVPN); sleep 5; done
   ```
   Before this change it gave 9 to 37%.
3. **Normal use.** Reconnect, run `Scripts/mac-validate.sh soak 30` while browsing normally (a video call, if you have one, exercises UDP), then export a support bundle.
4. Put the two `idle` reports, the soak files and the support bundle in `test_results/round11/`.

Expected:
- **`idle`, connected against disconnected:** the difference shows what the VPN costs while idle. If the helper script and exited processes add more than a few ms of CPU per second, or more than about 10 wakeups per second, slowing the watchdog is worth a helper change in a later sprint.
- **Association peak:** if `udpAssociationsPeak` passes 100, the `[UDP] … a new peak` lines in `disconnects.log` show when, and the kill switch state shows whether it came from a broken pool or a kill-switch window.
- **App CPU while idle:** the `ps` loop should stay at a few percent, against 9 to 37% before. If it does not, run `/usr/bin/sample SwiftSshVPN 15 -file ~/Desktop/swiftsshvpn-sample.txt` and add the file.
- **Support bundle:** `udpTruncatedDatagrams` is 0. `udpRelayQueueDrops` is 0 unless a worker stalled while the UDP relay was on.

## Results

| Date | Build | Check | Result | Notes |
|---|---|---|---|---|
| 2026-12-06 | `52ecd72` | App CPU while idle, main window closed (`ps`, 6 readings) | Passed | 7.0, 3.6, 3.8, 3.7, 3.2, 3.9%, against 9 to 37% before the UI update change. |
| | (this branch) | Round 11: idle cost, soak | Not yet run | |
