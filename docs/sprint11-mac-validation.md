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
3. **Normal use.** Reconnect, run `Scripts/mac-validate.sh soak 30` while browsing normally (a video call, if you have one, exercises UDP), then export a support bundle.
4. Put the two `idle` reports, the soak files and the support bundle in `test_results/round11/`.

Expected:
- **`idle`, connected against disconnected:** the difference shows what the VPN costs while idle. If the helper script and exited processes add more than a few ms of CPU per second, or more than about 10 wakeups per second, slowing the watchdog is worth a helper change in a later sprint.
- **Association peak:** if `udpAssociationsPeak` passes 100, the `[UDP] … a new peak` lines in `disconnects.log` show when, and the kill switch state shows whether it came from a broken pool or a kill-switch window.
- **Support bundle:** `udpTruncatedDatagrams` is 0. `udpRelayQueueDrops` is 0 unless a worker stalled while the UDP relay was on.

## Results

| Date | Build | Check | Result | Notes |
|---|---|---|---|---|
| | (this branch) | Round 11: idle cost, soak | Not yet run | |
