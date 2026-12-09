# Sprint 15, part 2: slow networks and file transfer

## What changed

- **A slow connection is not mistaken for a dead one.** When every worker looks stuck, the app tests the tunnel with two connections. They now run at the same time and may take 4 s each; before, they ran one after the other with 2.5 s each. If both fail but data still arrived from the VPS in the last 5 s, the app keeps the connection. The log then says "keeping the SSH pool on a slow network". A connection with no data at all is still given up after one 4 s wait.
- **A transfer reconnects soon after a network change.** The file window watches the network itself. After a change it asks the server for an answer and closes the connection if none arrives within 8 s, so the transfer reconnects at once. In round 19 it waited 29 s each time for ssh's keepalive. The log says "[Files] no answer for 8 s after the network changed; reconnecting the transfer".
- **Small files are copied faster.** Up to 32 files of 256 KB or less go at once; large files stay at 6. A small upload now needs three round trips instead of five. In round 19, 200 small files took 27 s.
- **A command-line tool, `swiftsshvpnctl`.** It is in the app's `Contents/Resources` folder and is off until Preferences > Allow command-line control is on. It works only from your own macOS account. It can report the status, connect (switching VPS if needed), disconnect, write a support bundle, show the log and copy files. It cannot change profiles, passwords or settings. Every command it sends is written to the app's log as a `[CLI]` line. `swiftsshvpnctl help` lists the commands.

## Round 21: steps (automatic)

`Scripts/autotest.sh` runs the whole round through `swiftsshvpnctl`. It drives the app, uses ssh to block and check VPS 1, records everything once a second, and marks each check PASS, WARN or FAIL. It takes about 35 minutes. You are needed three times: your Mac password at the start, one hotspot switch in the middle, and one switch in the app at the end.

### Once, before the first run

1. **Mac:** check that the script can reach VPS 1 by key, with sudo there needing no password:

   ```bash
   ssh ubuntu@168.138.193.187 sudo -n true && echo ok
   ```

   Use the user name of your VPS 1 profile in place of `ubuntu`; the script takes it from the profile. Expected: `ok`, without being asked for anything. If ssh needs something else, give it to the script, for example `VPS1_SSH=myuser@168.138.193.187`, or the name of a `Host` from `~/.ssh/config`.

2. **Mac:** join the first iPhone's hotspot. Make sure the Mac knows the second one too. Leave **System Kill Switch off** in the profiles.

### Run

3. **Mac:** quit the app, then build and open this branch:

   ```bash
   git fetch && git switch sprint15/poor-network-and-transfers && git pull
   ./build-app.sh && open build/SwiftSshVPN.app
   ```

4. **App:** Preferences (the gear) > turn on **Allow command-line control**. You don't need to connect; the script does.
5. **Mac:** start the round. `caffeinate` keeps the Mac awake until it ends:

   ```bash
   caffeinate -dis Scripts/autotest.sh
   ```

   Enter your Mac password when sudo asks. It is needed for the lossy line in the first test.

6. **When it says "Get ready to switch hotspots"** (after about 15 minutes): open the Wi-Fi menu so that the other iPhone's hotspot is one click away, then press Enter. The upload starts. **When it says "Switch now"** a few seconds later, click the other hotspot, then press Enter.
7. **When it beeps again at the end:** in the app, turn **Allow command-line control** off. Then press Enter. Turn it back on afterwards.
8. Upload the folder named on the last line, `~/swiftsshvpn-autotest/run-<date>-<time>`, to `test_results/round21/`.

Ctrl-C stops the script at any point and turns the lossy line off. A block on VPS 1 ends by itself 5 minutes after it began.

### What the script does

| Step | What happens | PASS when |
|---|---|---|
| Prepare | Checks the tool, the profiles, ssh to VPS 1 and sudo. Disconnects for 5 s to learn the Mac's own public address, then connects to VPS 1. Starts the recorders. | Stops with a message if a check fails |
| lossy | Starts a download capped at 1 MB/s, then drops 10% of packets to VPS 1's ssh port and delays the rest by 100 ms. For 3 minutes it loads github.com every 5 s, then turns the loss off. | The VPN stays on VPS 1. There is no "full reconnect", and the download keeps going. github.com loads at least 80% of the time. |
| failover | Blocks ssh on VPS 1 for 5 minutes with `systemd-run`, then waits for VPS 2. Once the block has ended, it connects back to VPS 1. | On VPS 2 within 75 s (round 20: about 50 to 60 s). While it switches, no traffic gets out on any interface but the VPN's utun. |
| switch | Asks you to get ready, then uploads a 300 MB file. At a tenth of the way it says "Switch now", then waits for the upload to end. | The upload was still running when the switch was done. The longest stall, counted from "Switch now", is 20 s or less (round 19: 29 s). The checksums on the Mac and VPS 1 match. |
| small | Uploads 500 small files to VPS 1 and downloads them back. | The upload takes under 40 s (round 19's rate: 67 s), and there are 500 files on both sides. |
| cli-off | You turn command-line control off. | The tool is refused, with exit 3. |
| Finish | Writes a support bundle while connected and copies `disconnects.log`. Removes its test files from VPS 1. | |

`Scripts/autotest.sh lossy small` runs only the tests named, in that order. Settings are environment variables, listed at the top of the script. For example, `SWITCH_SSID="Other iPhone"` makes the script try to join that hotspot itself. If macOS refuses, it asks you instead.

### What the results folder holds

- `summary.txt`: every PASS, WARN, FAIL and INFO line. `report.txt`: everything the script printed.
- `status.csv`: once a second, the VPN state, the profile, whether the tunnel is held, the transfer's progress and the VPN's interface.
- `egress.csv`: once a second, the public address traffic leaves from (`blocked` if none), and the interface.
- `app.log`: the app's log for the whole run. The app itself keeps only its last 300 lines.
- `events.txt`: the time of each step.
- `support-bundle.json`, `disconnects.log`, and the output of each wait.

## Round 21 results (2026-12-09, build `7600ced`, run by `Scripts/autotest.sh`)

Ten checks passed, two failed and one gave a warning. Neither failure was the slow-network or transfer work. One is a race in the app, now fixed; the other was the test itself.

- **lossy: passed.** The VPN stayed on VPS 1 through 3 minutes of 10% loss and 100 ms delay. There was no full reconnect, and github.com loaded 25 times out of 25. The pool never looked stuck, so the new "slow network" rule was not needed this time. The download was refused with HTTP 403: Cloudflare's speed test now refuses 100 MB or more, from any address. The script now downloads Hetzner's Singapore test file at 1 MB/s.
- **failover: passed.** VPS 2 was in use 56 s after the block; "Auto-failing over" came at 52 s (round 20: 44 to 54 s). The tunnel was held for 3 s, and no traffic got out while the VPN switched.
- **Back to VPS 1: failed at the first try, a race in the app.** `swiftsshvpnctl connect a1-ubuntu` disconnected from VPS 2 and connected in the same instant. The helper stops the old run in the background, so the first ssh connection to VPS 1 still went into VPS 2's tunnel. That tunnel was being taken down and reset the connection: "kex_exchange_identification: Connection reset by peer", then `LIBSSH2_ERROR_SOCKET_RECV`. VPS 1's sshd logged nothing for that connection, which confirms the reset never reached it. The next try, 3 s later, worked. Clicking Disconnect and then Connect quickly in the app could do the same.
  - **Fix:** a connect now waits, for up to 8 s, until the helper has answered the previous run's stop. The log says "Waited N ms for the previous tunnel to be removed".
  - **Test change:** the script marks a failed connect as WARN and tries once more, so later tests still run.
- **switch: not tested.** The 200 MB upload took 30 s at about 8 MB/s. It finished at 21:32:47, while the network changed at 21:32:54, so the transfer never met a switch. The "VPS none" checksum came from the script's ssh running right after the change, while the new network settled.
  - **Test change:** the script asks you to get ready before the upload starts. It uploads 300 MB and says "Switch now" at a tenth of the way. It checks that the upload was still running when the switch was done, and retries the checksum for 90 s.
- **small: passed.** 500 files went up in 12 s and came back in 16 s, against 67 s at round 19's rate. All 500 arrived on both sides.
- **cli-off: passed.** With the setting off, the tool was refused with exit 3.
- **The leak check now looks at the interface, not the address.** Today the Mac's own route was Tailscale's `utun24`, through an exit node with VPS 2's address (138.2.31.190). An address cannot tell that path from the VPN on VPS 2. The script now counts any traffic outside the VPN's own utun as a leak. This run had none: during the failover every request either failed or went through `utun25`.

**Seen, not yet explained: 27 s without traffic after the hotspot switch.**
- The helper noticed the new network at 21:32:55. It pinned the new hotspot's gateway, and fresh workers logged in to VPS 1 at 21:32:59 (VPS 1's sshd confirms this).
- About 4 s later traffic stopped. macOS reported the gateway only at 21:33:11; that path change started no refresh.
- At 21:33:21 the liveness probes gave up on all workers and started a full reconnect. Its ssh login took 8 s, and traffic came back at 21:33:30.
- The new hotspot may simply have been settling: its gateway came late, and the logins were slow. Round 21b repeats the switch, this time during a transfer.

## Round 21b

These are the same steps as above, with the fixed build. The switch now asks you to get ready first (step 6).

## Round 21b results (2026-12-09, build `642faca`)

The user reported that the second iPhone's hotspot, the one switched to, was unstable that day.

- **lossy: passed.** With a working download this time (Hetzner, capped at 1 MB/s), the download kept going for its full 240 s through the loss: 251 MB. The VPN stayed on VPS 1 with no full reconnect, and github.com loaded 27 times out of 27.
- **failover: passed.** VPS 2 was in use 55 s after the block ("Auto-failing over" at 51 s). The tunnel was held for 4 s, and no traffic got out on any interface but the VPN's.
- **The reconnect fix works.** Both connects after a disconnect logged "Waited 2861 ms" and "Waited 2979 ms for the previous tunnel to be removed". The one back to VPS 1 after the block connected at the first try.
- **switch and small: not valid tests. The second hotspot could not reach VPS 1.**
  - The Mac changed hotspot at 22:10:22, 16 s before the upload started, while the script was still waiting for Enter.
  - From then on, every new ssh connection from that hotspot to VPS 1 timed out. VPS 1's sshd shows no connection from it, while VPS 1 accepted connections through VPS 2's address (the Tailscale exit node) at the same time.
  - So the upload, the small files and the download all stopped with "Operation timed out".
- **cli-off: passed.**

**What the app did when VPS 1 could not be reached after the switch (for later work).**
- After the switch, the fresh workers failed three times, at about 10 s each. Each time the app kept the old workers, which belonged to the old hotspot's address and could not work.
- The liveness check found them dead only at 22:11:01, 38 s after the switch. The full reconnect then failed three more times, and failover to VPS 2 began at 22:11:33, 70 s after the switch.
- Testing the old workers as soon as the first fresh attempt fails would start the full reconnect about 25 s sooner in this case. That check cannot run while a refresh is retried, so it needs the recovery steps reordered. Planned after Sprint 15, see the plan.

**Script changes after round 21b:**
- **No interfering:** a connect waits for a recovery or failover in progress instead of cutting it short. The script cut the app's failover to VPS 2 short at 22:11:35 by connecting back to VPS 1. The last step no longer connects at all.
- **New record:** `reach.csv` says every 5 s whether VPS 1's ssh port answers, and on which interface. A failed transfer says so when the network could not reach VPS 1.
- **Switch test:** it notices a network change before the upload begins. An upload that stopped with an error is a FAIL with its reason, not "try a larger BIG_MB". It reports when VPS 1 first answered directly after the switch.
- **Small test:** a failed transfer no longer gets a PASS for its time.

## Round 21c

Only the two tests the hotspot spoiled, on a day both hotspots work:

1. **Mac, on the second iPhone's hotspot:** check that it reaches VPS 1, then join the first hotspot again:

   ```bash
   nc -z -G 3 168.138.193.187 22 && echo ok
   ```

2. **Mac:** `git pull && ./build-app.sh && open build/SwiftSshVPN.app`, and turn on Allow command-line control.
3. **Mac:** `caffeinate -dis Scripts/autotest.sh switch small`
4. Upload the run folder to `test_results/round21c/`.

## Round 21c results (2026-12-09, build `4059f39`)

The second network was a different one, since the second hotspot had stopped working. A check with `nc -b en0` showed it reached VPS 1 directly.

- **small: passed.** 500 files went up in 11 s and came back in 23 s. All 500 arrived on both sides.
- **switch: not tested again.** The network changed at 22:40:17, 18 s after the "get ready" request; Enter came about 13 s later. The gateway's hardware address changed from 92:2c:9:19:99:64 to 4e:9f:f1:22:f:64. As in round 21b, the request to get ready was taken for the switch itself. The fault is in the request, not the tester.
- **By the way, the VPN came through that switch well.** The app saw the change at 22:40:17, and fresh workers were ready at 22:40:19. Traffic was blocked from 22:40:19 to 22:40:21, about 2 s. VPS 1 answered directly throughout.

**Script change:** the switch test now asks once. It says "Upload starting, do not switch yet", starts a 500 MB upload at once, and says "Switch now" at a tenth of the way.

## Round 21d

Just the switch: `caffeinate -dis Scripts/autotest.sh switch`. Start on the first network. Switch only when it says **"Switch now"**, then press Enter. Upload the run folder to `test_results/round21d/`.

## Round 21d results (2026-12-09, build `4059f39` app, `3f3b794` script)

- **switch: the upload came through the switch, and it arrived intact.**

  | Time | What happened |
  |---|---|
  | 22:58:16 | Last progress on the first network, at 65 MB. macOS lost the network. |
  | 22:58:17 | macOS reported the new one. |
  | 22:58:19 | The VPN had fresh workers. Traffic was blocked for 7 s in all. |
  | 22:58:24 | The file window logged "no answer for 8 s after the network changed; reconnecting the transfer". |
  | 22:58:28–30 | The upload was moving again, from 66 MB on, using the partial copy. |

  - **The stall was about 12 s,** within the target of 10 to 15 s; round 19 took 29 s. VPS 1 answered directly 3 s after the switch. The checksums on the Mac and VPS 1 match.
  - **The FAIL in the summary is the script's.** The second network gave about 0.6 MB/s instead of 6 MB/s, so the 500 MB took until 23:14:19, past the script's fixed 15-minute wait.
- **Script change:** while it waits, it shows the transfer's progress every 10 s. It gives up only after 6 minutes without progress.

## Sprint 15 on the Mac: done

| Change | Round | Result |
|---|---|---|
| A slow connection is not mistaken for a dead one | 21, 21b | The VPN stayed through 3 minutes of 10% loss and 100 ms delay, twice, with no full reconnect. The pool never looked stuck, so the "slow network" rule itself was not needed. |
| A transfer reconnects soon after a network change | 21d | It stalled for about 12 s (round 19: 29 s), and the checksums match. |
| Small files are copied faster | 21, 21c | 500 files went up in 11 to 12 s, against 67 s at round 19's rate. |
| Failover still works | 21, 21b | VPS 2 was in use after 55 to 56 s. No traffic got out off the VPN. |
| `swiftsshvpnctl` and `Scripts/autotest.sh` | 21 to 21d | Every round was run through them; the tool is refused while off. |
| A connect waits for the previous tunnel to be removed | 21b | It waited 2.9 s, and the connect after it worked at the first try. |
