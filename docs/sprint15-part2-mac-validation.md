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

6. **When it beeps and says "Switch to the other hotspot now"** (after about 15 minutes): switch the Mac's Wi-Fi to the other iPhone's hotspot. Press Enter in Terminal as you click it.
7. **When it beeps again at the end:** in the app, turn **Allow command-line control** off. Then press Enter. Turn it back on afterwards.
8. Upload the folder named on the last line, `~/swiftsshvpn-autotest/run-<date>-<time>`, to `test_results/round21/`.

Ctrl-C stops the script at any point and turns the lossy line off. A block on VPS 1 ends by itself 5 minutes after it began.

### What the script does

| Step | What happens | PASS when |
|---|---|---|
| Prepare | Checks the tool, the profiles, ssh to VPS 1 and sudo. Disconnects for 5 s to learn the Mac's own public address, then connects to VPS 1. Starts the recorders. | Stops with a message if a check fails |
| lossy | Starts a 500 MB download, then drops 10% of packets to VPS 1's ssh port and delays the rest by 100 ms. For 3 minutes it loads github.com every 5 s, then turns the loss off. | The VPN stays on VPS 1. There is no "full reconnect", and the download keeps going. github.com loads at least 80% of the time. |
| failover | Blocks ssh on VPS 1 for 5 minutes with `systemd-run`, then waits for VPS 2. Once the block has ended, it connects back to VPS 1. | On VPS 2 within 75 s (round 20: about 50 to 60 s). The Mac's own address never appears while the VPN is switching. |
| switch | Uploads a 200 MB file. At a quarter of the way it asks you to switch hotspots, then waits for the upload to end. | The longest stall after the switch is 20 s or less (round 19: 29 s), and the checksums on the Mac and VPS 1 match. |
| small | Uploads 500 small files to VPS 1 and downloads them back. | The upload takes under 40 s (round 19's rate: 67 s), and there are 500 files on both sides. |
| cli-off | You turn command-line control off. | The tool is refused, with exit 3. |
| Finish | Writes a support bundle while connected and copies `disconnects.log`. Removes its test files from VPS 1. | |

`Scripts/autotest.sh lossy small` runs only the tests named, in that order. Settings are environment variables, listed at the top of the script. For example, `SWITCH_SSID="Other iPhone"` makes the script try to join that hotspot itself. If macOS refuses, it asks you instead.

### What the results folder holds

- `summary.txt`: every PASS, WARN, FAIL and INFO line. `report.txt`: everything the script printed.
- `status.csv`: once a second, the VPN state, the profile, whether the tunnel is held, and the transfer's progress.
- `egress.csv`: once a second, the public address traffic leaves from (`blocked` if none), and the interface.
- `app.log`: the app's log for the whole run. The app itself keeps only its last 300 lines.
- `events.txt`: the time of each step.
- `support-bundle.json`, `disconnects.log`, and the output of each wait.
