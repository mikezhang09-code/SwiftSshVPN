# Sprint 13 Mac validation (release gates, N11)

Sprint 13 works on N11 of the [execution plan](ssh-vpn-stability-comprehensive-execution-plan.md): check every release gate against evidence, and fix what the check turned up.

> **Next to run: round 18b**, below. Round 18 found a new fault, so the app has to be built again.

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

## Round 18: what to run (partly done)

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

## Round 18 findings

2026-12-07 16:55 to 18:09, build `cdee7f7`, from `disconnects.log` and a support bundle exported while the soak was still running. The upload, cleanup and soak reports (to 20:47) came later and are covered at the end.

**Switches with the iPhone plugged in:**

| Switch | To | VPN back | Notes |
|---|---|---|---|
| 16:57:29 | hotspot | 5 s | |
| 16:59:06 | home | 39 s | Two attempts to start ssh timed out on home Wi-Fi |
| 17:01:06 | hotspot | 8 s | |
| 17:03:23 | home | **not before the next switch** | The helper stood still for 105 s (below) |
| 17:05:11 | hotspot | 6 s | |
| 17:08:24 | home | 12 s | Kept the tunnel: `checking again in 2 s` |

- **Finding 1's fix works.** The moment that ended the VPN in round 15 came 3 times (17:08:27, 17:26:16 and 17:41:42). Each time the helper kept the tunnel, and its next check passed.
- **Finding 2's fix works in those retries.** The second read of "iPhone USB" still logged `orig_dns=Empty`.

**New fault: the helper stood still for 105 s.** At 17:03:25 it deleted the bypass routes, and its next line, pinning the new gateway, came at 17:05:10, as the Mac left that network. Meanwhile every ssh failed with `Can't assign requested address`, and 11 requests from the app for a rebuild went unanswered. Every rebuild in rounds 16b to 17b took 2 s at most.
- Between those two lines it restores the DNS servers (`networksetup`), flushes the DNS cache (`dscacheutil`, `killall`) and pings the gateway. The log does not say which one hung.
- A second gap in the same place, 12 s at 17:26:17, was during a sleep and proves nothing.
- Fix: each of these commands now has a limit of 2 or 5 s. One that is given up on, or takes 3 s or more, is named in the log. A switch from one Wi-Fi network to another no longer restores the DNS servers only to set them again.

**The download on home Wi-Fi (17:25 to 17:29) failed because of the network, as far as the log shows.**
- The Mac slept at about 17:26:10 and woke at 17:27:00. The download was reset at 17:26:40, when the workers on the old path were retired.
- One worker was running from 17:26:40 and two from 17:28:03 and again from 17:28:49, but streams through them took so long to open that DNS ran into its 5 s limit, and curl reported `Could not resolve host`. At 17:29:39 the app's own check passed, 9 s after it started.
- The same timeouts were there before the sleep (17:24:21, 17:25:57), and on another Wi-Fi (gateway 192.168.71.1) with `main`'s build and another VPS (15:06 to 15:08). On the hotspot, ssh started in 1 to 2 s each time.
- So this does not show how a wake behaves on a working network. Round 18b repeats it on the hotspot.

**`idletcp` was not tested:** the script could not be told which key to use. It now takes a key file.

**Second fault: a failed failover ended the VPN (20:09 to 20:37, during the soak).**
- The Mac had just moved to the hotspot. ssh to the Seoul VPS timed out or was closed for a minute and a half, so after 3 failed attempts the app failed over to the Tokyo VPS. Tokyo reset the first handshake, and the app stopped there.
- The VPN stayed off until 20:37, when the user had moved to another iPhone's hotspot and connected by hand (the gateway's hardware address changed from `6:bf:d5:48:6b:64` to `92:2c:9:19:99:64`). Connecting by hand on the first hotspot had failed for two VPSes from 20:34. In 22 of those 27 soak samples traffic left through the Tailscale exit node; in the other 5, from 20:32, there was no internet at all.
- Fix: when the VPS chosen by a failover cannot be reached, the app goes on to the next one, after 2 s at first and up to 60 s later, until one works or the user cancels. A changed host key or a cancelled prompt still stops it.
- The fix keeps the app trying; it cannot make a bad hotspot carry ssh. Whether ssh would have worked on the first hotspot between 20:10 and 20:31, when Tailscale did, is not known. From 20:32 nothing got through. With the fix, changing the hotspot should be enough, without connecting by hand.
- Still open: a failover takes the tunnel down before the backup is up, so traffic is outside the VPN, and outside the system kill switch, until a VPS answers. This was so before and needs its own change.

**The rest of the soak (3 h, 123 samples):**
- Memory and open files level off: app 130 to 172 MB, hev back to 20 to 30 MB after peaks.
- On the hotspot there were 2 failed samples with the tunnel up: 18:24, right after a switch, and 20:09, above. The other 21 were on two Wi-Fi networks (gateways 192.168.71.1 and 192.168.110.1), with the same ssh timeouts as at 17:25. The gate "one sample per outage" is not met there, and this round cannot tell a fault of the app from a slow network.

**Upload:** passed, 240 MB in 10 minutes on the hotspot, no worker lost. **Cleanup:** passed twice, no DNS servers left behind.

## Round 18b: what to run (done)

After the soak and its cleanup have finished:

1. Disconnect and quit SwiftSshVPN, then `git pull`, `./build-app.sh` and `open build/SwiftSshVPN.app`. The first connect asks for the admin password.
2. Repeat the Wi-Fi switches with the iPhone plugged in: hotspot and back to home, 3 times, two minutes apart. If the VPN is not back a minute after a switch, wait the full two minutes and note the time.
3. On the hotspot, start a download, sleep the Mac for a minute, wake it, and join the hotspot again if the Mac picked home Wi-Fi.
   ```
   date +%T; curl --fail -o /dev/null --max-time 300 'https://sin-speed.hetzner.com/1GB.bin'; date +%T
   ```
   Once the Mac is on the hotspot again, run it once more for a few seconds and note when it works.
4. `Scripts/mac-validate.sh idletcp user@host 35 ~/.ssh/KEY`, on the hotspot.
5. Export the support bundle, disconnect, wait 10 s, run `Scripts/mac-validate.sh cleanup`, and upload everything to `test_results/round18b/`.

Expected: every switch recovers by itself. `gave up on a command` or `a command took` in the log names what hung in round 18.

## Round 18b findings

2026-12-07 21:27 to 22:29, build `75ba5ba`. "Home" is the Wi-Fi with gateway 192.168.71.1.

**Switches with the iPhone plugged in.** Every one recovered without a reconnect by hand:

| Switch | To | New ssh workers in use | Afterwards |
|---|---|---|---|
| 21:30:18 | hotspot | 5 s | steady |
| 21:32:20 | home | 20 s | lost 21:33:24, back 14 s later |
| 21:34:08 | hotspot | 5 s | steady |
| 21:36:06 | home | 17 s | lost 21:37:53, back 27 s later |
| 21:38:22 | hotspot | 6 s | steady |
| 21:40:05 | home | 20 s | lost 21:41:18, back 14 s later |
| 21:42:49 | hotspot | 5 s | steady |

- The helper never stood still. No command was given up on or took 3 s, so what hung in round 18 is still not known, and the new time limits were not needed.
- Three times the route check failed while the Mac passed through "iPhone USB" (21:34, 21:38, 21:42). The helper kept the tunnel each time and the next check passed.
- The hotspot was the first one, whose gateway is `6:bf:d5:48:6b:64`: the one that failed at 20:09 in round 18. It carried ssh without trouble this time, so that failure was temporary.

**Home Wi-Fi is slow for ssh with or without a switch.** The VPN was also lost twice there before the first switch (21:28:46 and 21:29:45).
- ssh took 4 to 12 s to start on home Wi-Fi, and several starts were given up on after 12 s. On the hotspot it took 1 to 2 s every time, with the same VPS and the same build.
- New connections are slow too, so this points to the network and not to the app's state after a switch. It is not proven: there is no measurement of that network without the VPN.
- The app may still make it worse. It gives up the whole pool when two test connections get no answer within 2.5 s each, without looking at whether the workers still receive data. The log does not say whether they did. To be looked at separately.

**Wake during a download, on the hotspot:** passed. The Mac woke at 21:46:31 and joined home Wi-Fi; new workers were in use at 21:46:52. The user moved it back to the hotspot at 21:46:57, and new workers were in use at 21:47:04. The first download was reset, as expected when the network changes. The second, started at 21:47:33, ran at once, at 4.7 MB/s on average.

**Idle connection:** passed, 2103 s. The bundle has no event at all from 21:47:04 to its export at 22:25:18. **Cleanup:** passed, 9 of 9.

**Not tested:** no failover happened, so the fix for round 18's second fault has only its unit test. The soak was not repeated.

**Added on 2026-12-08:**
- **The failover fix worked on the Mac** (build `57d25b7`, which contains this sprint). At 12:02:14, after three failed attempts, the app failed over to a second VPS. That one did not answer, and at 12:02:57 the app logged `could not be reached either; trying GCP-central in 2 s`. The third VPS was connected at 12:04:26. The line was still poor, and the user changed the hotspot and the VPS by hand at 12:05.
- **Home internet loses packets to the VPSes without the VPN.** Late on 2026-12-07, on the home Wi-Fi with gateway 192.168.110.1: router 0 of 20 pings lost, Seoul 10 of 20, Tokyo 38 of 50, 168.138.193.187 50 of 50. From a server elsewhere all three answered every ping. The Wi-Fi of round 18b (192.168.71.1) was not measured.

## Results

| Date | Build | Check | Result | Notes |
|---|---|---|---|---|
| 2026-12-07 | `cdee7f7` | Round 18: 6 Wi-Fi switches with a USB iPhone | Failed once | 5 recovered in 5 to 39 s; at 17:03 the helper stood still for 105 s. The tunnel was kept 3 times where round 15 lost it. |
| 2026-12-07 | `cdee7f7` | Round 18: wake during a download, home Wi-Fi | Inconclusive | The network was too slow before the sleep too. |
| 2026-12-07 | `cdee7f7` | Round 18: upload, 10 min | Passed | 240 MB, no worker lost, no failed request. |
| 2026-12-07 | `cdee7f7` | Round 18: cleanup, twice | Passed | 9 of 9 checks, no DNS servers left. |
| 2026-12-07 | `cdee7f7` | Round 18: soak, 180 min | Failed | A failed failover left the VPN off from 20:09 to 20:37. Memory is fine. Many outages on home Wi-Fi. |
| 2026-12-07 | `cdee7f7` | Round 18: idletcp | Not tested | Login failed: the script could not be given the key. |
| 2026-12-07 | `75ba5ba` | Round 18b: 7 Wi-Fi switches with a USB iPhone | Passed | Hotspot 5 to 6 s, home 17 to 20 s. Home Wi-Fi lost the VPN again after each switch, and recovered by itself. |
| 2026-12-07 | `75ba5ba` | Round 18b: wake during a download, hotspot | Passed | Download works again after the wake. |
| 2026-12-07 | `75ba5ba` | Round 18b: idletcp, 35 min | Passed | 2103 s idle. |
| 2026-12-07 | `75ba5ba` | Round 18b: cleanup | Passed | 9 of 9 checks. |
