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

## Results

| Date | Build | Check | Result | Notes |
|---|---|---|---|---|
| | `8d913d5` | Strict PF faults | Not yet run | |
| | `8d913d5` | Soak | Not yet run | |
