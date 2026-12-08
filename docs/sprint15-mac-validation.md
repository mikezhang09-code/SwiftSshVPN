# Sprint 15: no gap while switching to a backup VPS

On 2026-12-08 an automatic switch took the tunnel down at 12:02:14, before the backup was tried, and the next one came up at 12:04:26. For those 2 min 12 s the Mac's traffic went out without the VPN.

## What changed

- **The tunnel stays up during the switch.** utun, its routes and DNS stay as they are. Nothing serves the tunnel until the next VPS is connected, so traffic sent into it is refused. This holds in Full VPN mode whether or not a kill switch is turned on.
- **The helper moves only the VPS route.** A new helper command, `move_vps`, replaces the route to the old VPS with one to the backup and answers when it is in place. With the system kill switch on, the PF rule for ssh moves first.
- **The backup takes over the same tunnel** when both profiles have the same SOCKS port, DNS servers, bypassed and tunnelled networks, and tunnel settings. Otherwise the app replaces the tunnel after the backup is connected, and PF blocks traffic for those few seconds.
- **Host names.** Names cannot be looked up while traffic is blocked, so the app looks up the other profiles' names while connected. ssh then connects to that address and still checks the host key saved for the name. A backup with an unknown address is skipped.

The protocol version is now 11, so macOS asks for the admin password once on the first connect.

## What this means in use

If no VPS can be reached, the Mac stays offline (apart from bypassed networks) while the app keeps trying. **Disconnect** ends that at once. Before, traffic went out unprotected.

Traffic can still go out without the VPN in these cases:

- The backup uses a jump host. The app takes the tunnel down first, and the log says so.
- The backup is not in Full VPN mode.
- The switch stops for good, for example because the backup's host key does not match. The app then shows an error and disconnects, as before.
- The tunnel itself crashes during the switch and the system kill switch is off.
- System Proxy mode: the macOS proxy settings are still restored during a switch.

## Round 20: steps on the Mac

About 20 minutes, on a hotspot. Turn on "Auto-failover to backup VPS", and have at least two working Full VPN profiles.

1. **Mac:** quit the app, then build and open this branch:

   ```bash
   git fetch && git switch sprint15/failover-gap && git pull
   ./build-app.sh && open build/SwiftSshVPN.app
   ```

2. **App:** connect to the first VPS. Enter the admin password when macOS asks for it.
3. **Mac:** in Terminal, start the recorder and leave it running. Each line has the time, the interface that traffic uses, and the public address:

   ```bash
   while true; do
     i=$(route -n get 198.51.100.1 | awk '/interface:/{print $2}')
     a=$(curl -s -m 2 https://1.1.1.1/cdn-cgi/trace | sed -n 's/^ip=//p')
     echo "$(date +%T) $i ${a:-blocked}"; sleep 1
   done | tee ~/failover.txt
   ```

4. **First VPS:** block ssh for 5 minutes. The rule removes itself. Your own ssh session to that VPS freezes too. Change 22 if its ssh port is different:

   ```bash
   sudo nohup sh -c 'iptables -I INPUT -p tcp --dport 22 -j DROP; sleep 300; iptables -D INPUT -p tcp --dport 22 -j DROP' >/dev/null 2>&1 &
   ```

5. **App:** wait, without touching anything, until it is connected to another VPS. Expected in the recorder: `utunN` on every line, never `en0`. The address goes from the first VPS to `blocked` to the backup.
6. **Mac:** open a few web pages. They should load.
7. **Disconnect during a switch.** Wait until the 5 minutes are over and reconnect to the first VPS. Repeat step 4, and press **Disconnect** when the log says "Keeping utunN up". Expected: the recorder shows `en0` within about 5 s, and web pages load without the VPN.
8. **System kill switch.** Turn it on in both profiles and repeat steps 2, 4 and 5 once. Then disconnect and check that web pages load.
9. Stop the recorder with Ctrl-C. Export a support bundle and upload it with `~/failover.txt` to `test_results/round20/`.
