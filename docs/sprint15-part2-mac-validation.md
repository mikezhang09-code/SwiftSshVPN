# Sprint 15, part 2: slow networks and file transfer

## What changed

- **A slow connection is not mistaken for a dead one.** When every worker looks stuck, the app tests the tunnel with two connections. They now run at the same time and may take 4 s each; before, they ran one after the other with 2.5 s each. If both fail but data still arrived from the VPS in the last 5 s, the app keeps the connection. The log then says "keeping the SSH pool on a slow network". A connection with no data at all is still given up after one 4 s wait.
- **A transfer reconnects soon after a network change.** The file window watches the network itself. After a change it asks the server for an answer and closes the connection if none arrives within 8 s, so the transfer reconnects at once. In round 19 it waited 29 s each time for ssh's keepalive. The log says "[Files] no answer for 8 s after the network changed; reconnecting the transfer".
- **Small files are copied faster.** Up to 32 files of 256 KB or less go at once; large files stay at 6. A small upload now needs three round trips instead of five. In round 19, 200 small files took 27 s.
- **A command-line tool, `swiftsshvpnctl`.** It is in the app's `Contents/Resources` folder and is off until Preferences > Allow command-line control is on. It works only from your own macOS account. It can report the status, connect (switching VPS if needed), disconnect, write a support bundle, show the log and copy files. It cannot change profiles, passwords or settings. Every command it sends is written to the app's log as a `[CLI]` line. `swiftsshvpnctl help` lists the commands.

## Round 21: steps

About 30 minutes, on a hotspot, with the VPN in Full VPN mode. Use your usual preset, with **System Kill Switch off**.

### Prepare

1. **Mac:** quit the app, then build and open this branch:

   ```bash
   git fetch && git switch sprint15/poor-network-and-transfers && git pull
   ./build-app.sh && open build/SwiftSshVPN.app
   ```

2. **App:** connect to VPS 1.

### Test 1: a lossy line keeps the VPN (10 minutes)

The commands make macOS drop 10% of the packets to VPS 1's ssh port and delay the rest by 100 ms, for this test only.

3. **Mac, window 1:** start a long download through the VPN and leave it running:

   ```bash
   curl -o /dev/null 'https://speed.cloudflare.com/__down?bytes=500000000'
   ```

4. **Mac, window 2:** turn the lossy line on, and write down the time:

   ```bash
   sudo dnctl pipe 1 config plr 0.1 delay 100
   echo 'dummynet out proto tcp from any to 168.138.193.187 port 22 pipe 1' | sudo pfctl -a com.apple/swiftsshvpn-test -f -
   sudo pfctl -E
   date
   ```

   `pfctl -E` prints a line with `Token : <number>`. Write the number down.

5. **Mac:** browse GitHub for 3 minutes. Pages will be slower.
6. **Mac, window 2:** turn the lossy line off. Replace `NUMBER` with the token:

   ```bash
   sudo pfctl -a com.apple/swiftsshvpn-test -F all
   sudo dnctl -q flush
   sudo pfctl -X NUMBER
   date
   ```

Expected: the download in window 1 keeps going, and the VPN stays connected to VPS 1 throughout. The log may say "keeping the SSH pool on a slow network". It should not say "escalating to full reconnect" while the line is only lossy.

### Test 2: a dead VPS is still noticed (5 minutes)

7. **VPS 1:** block ssh for 5 minutes, as in round 20:

   ```bash
   sudo systemd-run --on-active=5min --timer-property=AccuracySec=1s iptables -D INPUT -p tcp --dport 22 -j DROP && sudo iptables -I INPUT -p tcp --dport 22 -j DROP
   ```

Expected: the app switches to VPS 2 about as fast as in round 20 (from the block to "Auto-failing over", 44 s to 54 s there).

### Test 3: a transfer after a network change (10 minutes)

8. **Mac:** make a 200 MB file:

   ```bash
   dd if=/dev/urandom of=$HOME/big.bin bs=1m count=200
   ```

9. **App:** after the 5 minutes of test 2, connect to VPS 1 again. Open the file window and upload `big.bin` to VPS 1's home folder.
10. **Mac:** after about a minute, switch to the other iPhone's hotspot, and write down the time.
11. **App:** wait until the upload has finished.
12. **Mac and VPS 1:** compare the checksums:

    ```bash
    shasum -a 256 ~/big.bin        # Mac
    sha256sum ~/big.bin            # VPS 1
    ```

Expected: the log says "no answer for 8 s after the network changed; reconnecting the transfer", and the upload goes on about 10 to 15 s after the switch (29 s in round 19). Both checksums are the same.

### Test 4: many small files (5 minutes)

13. **Mac:** make a folder with 500 small files:

    ```bash
    mkdir -p ~/small && for i in $(seq 1 500); do echo "file $i" > ~/small/f$i.txt; done
    ```

14. **App:** upload the folder `small` to VPS 1's home folder. Then download it back into the Mac's `Downloads` folder.
15. **Mac and VPS 1:** count the files:

    ```bash
    ls ~/Downloads/small | wc -l   # Mac
    ls ~/small | wc -l             # VPS 1
    ```

Expected: both show 500. The log's "upload started" and "finished" lines are well under 67 s apart (500 files at round 19's 0.13 s each).

### Test 5: the command-line tool (10 minutes)

16. **App:** Preferences (the gear) > turn on **Allow command-line control**.
17. **Mac:** make a short name for the tool, then look at the state and the profiles:

    ```bash
    alias vpnctl="$PWD/build/SwiftSshVPN.app/Contents/Resources/swiftsshvpnctl"
    vpnctl status
    vpnctl profiles
    ```

    Expected: `state: connected`, and a `*` next to the VPS in use. Use the names `profiles` shows in the next steps.

18. **Mac:** switch to VPS 2 and back, timing each:

    ```bash
    date +%T; vpnctl connect e2-ubuntu --wait 90
    date +%T; vpnctl connect a1-ubuntu --wait 90
    ```

    Expected: each ends with `state: connected` and the right profile, and says how long it waited.

19. **Mac:** copy a folder up and back, then write a bundle:

    ```bash
    cp -R ~/small ~/cli-small
    vpnctl upload ~/cli-small --to '~' --wait 300
    vpnctl download '~/cli-small' --to ~/Downloads --wait 300
    ls ~/Downloads/cli-small | wc -l
    vpnctl bundle ~/round21-cli.json
    ```

    Keep the quotes around `'~'` and `'~/cli-small'`: they mean VPS 1's home folder, not the Mac's. The folder after `--to` must exist already. Expected: both transfers end with `transfer: finished`, and the count is 500.

20. **App:** turn **Allow command-line control** off. **Mac:** `vpnctl status; echo "exit $?"`. Expected: it refuses, with exit 3.

### Finish

21. **App:** export a support bundle while still connected.
22. Upload the bundle, `~/round21-cli.json` and `logs/disconnects.log` to `test_results/round21/`, with the times you wrote down.
