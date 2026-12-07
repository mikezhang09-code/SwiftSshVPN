# Sprint 13 Mac validation (release gates, N11)

Sprint 13 works on N11 of the [execution plan](ssh-vpn-stability-comprehensive-execution-plan.md): check every release gate against evidence, and fix what the check turned up.

> **Next to run: round 18**, below.

## What the review found

**1. A Wi-Fi switch with a USB iPhone plugged in could end the VPN.** In round 15 (2026-12-07 09:25:59, build `ace62f5`) the default route was on the iPhone (`en9`) for a moment during a switch to a hotspot, while the VPS route already resolved to Wi-Fi (`en0`).
- The helper checked its routes twice, 0.25 s apart. Both checks failed, so it exited with `Route verification failed after network refresh`.
- ssh was down too, so the app did not try a repair. It disconnected with an error, and the next connect started 8 s later.
- Fix: while only the VPS route is wrong, the helper keeps the tunnel and rebuilds the routes for the network it finds 2 s later, up to 8 times. If traffic, DNS or IPv6 would bypass the tunnel, it still stops at once, as before.

**2. The helper could save its own DNS servers as the original ones.** "iPhone USB" has had `1.1.1.1 8.8.8.8` in every cleanup report since round 14, and none before.
- The retry in finding 1 set the DNS servers a second time without restoring them first. It then read back the helper's own servers as the original, and disconnecting "restored" those for good. A crash followed by a new connect had the same effect.
- The logs do not show the moment it happened: at 09:26 the servers were already there. So this is a fault that produces exactly this result, not a proven cause.
- Fix: the original servers are saved in `/var/db/swiftsshvpn/dns_journal` until they read back correctly. A second read keeps the saved value, and the next connect restores what a crash left. A service the user changed meanwhile is left alone.
- The value already on "iPhone USB" cannot be recognized as the helper's. It needs the one command in round 18, step 1.

**3. The VPS route left in round 17 was probably not the helper's.** The helper's route is static (`UGHS en0`). macOS also clones host routes for ordinary traffic: round 12's snapshots hold `158.247.219.151 link#44 UHWIig utun13`. In round 17 the Tailscale exit node was that same VPS. The report did not print the route, so this is not proven. `cleanup` now counts only static routes as left over, and lists the others.

**4. The idle-connection gate could not pass.** It asks for 30 minutes, and the default timeout was 10. The default had been kept low because hev uses the same timer for its small UDP table. Since Sprints 6 and 8 the app ends UDP sessions itself, so the default is now 60 minutes. Saved profiles that carry the old 2- or 10-minute default move to it once. A value chosen afterwards is kept.

**5. hev is now stopped before Tailscale is restored.** The daemon kills the script 3.5 s after asking it to stop, and one Tailscale command can take 4 s. A hev left running would have kept its utun. Not seen on the Mac.

## Round 18: what to run

Any order, on different days if that is easier. Each `mac-validate.sh` command saves its report on the Desktop.

1. **Build.** Disconnect and quit SwiftSshVPN. Then:
   ```
   networksetup -setdnsservers "iPhone USB" Empty
   git fetch && git checkout sprint13/release-gates && git pull
   ./build-app.sh && open build/SwiftSshVPN.app
   ```
   The first connect asks for the admin password.
2. **Wi-Fi switch with the iPhone plugged in.** Connect in Full VPN mode on home Wi-Fi. Plug the iPhone in by USB with Personal Hotspot on, and wait a minute. Switch Wi-Fi to that iPhone's hotspot, wait a minute, switch back to home Wi-Fi, and wait a minute. Do this 3 times. Do not disconnect the VPN.
3. **Cleanup.** Unplug the iPhone, disconnect, wait 10 s and run `Scripts/mac-validate.sh cleanup`.
4. **Upload (10 minutes).** Connect on the hotspot and run `Scripts/mac-validate.sh upload`. It uses up to a few GB on a fast uplink; `upload 3` is enough if the data plan is small.
5. **Idle connection (35 minutes).** Connect on home Wi-Fi and run `Scripts/mac-validate.sh idletcp user@host 35 ~/.ssh/KEY`, with another server of yours, not the VPS the VPN is connected to, and the key file its profile in the app uses. Leave the Mac alone.
6. **Wake during a download.** On home Wi-Fi A, start the Cloudflare download, sleep the Mac for a minute and wake it. Note the times and curl's output.
   ```
   date +%T; curl --fail -o /dev/null --max-time 300 'https://speed.cloudflare.com/__down?bytes=50000000'; date +%T
   ```
7. **Soak (3 hours).** Run `Scripts/mac-validate.sh soak 180` and use the Mac normally, with a few Wi-Fi switches and one sleep.
8. Export the support bundle, disconnect, run `cleanup` once more, and upload the reports, the soak CSV, `logs/disconnects.log` and the support bundle to `test_results/round18/`.

Expected:
- **Step 2:** the VPN never disconnects by itself. The log may show `keeping the tunnel and checking again in 2 s`, followed by `network refresh complete`. The moment is short, so it may not occur.
- **Cleanup:** no FAIL, and no WARN about DNS servers.
- **Steps 4 and 5:** PASS.
- **Step 6:** the download continues, or is cut and the VPN is back within seconds.
- **Soak:** every outage is at a switch or a wake and lasts one sample.

## Results

| Date | Build | Check | Result | Notes |
|---|---|---|---|---|
