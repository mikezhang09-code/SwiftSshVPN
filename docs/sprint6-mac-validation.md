# Sprint 6 Mac validation (round 7)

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

## Results

| Date | Build | Check | Result | Notes |
|---|---|---|---|---|
| | `b152062` | Soak with switches and a sleep | Not yet run | |
