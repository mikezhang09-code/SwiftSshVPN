# Sprint 12 Mac validation (the VPS route, N10)

Sprint 12 works on N10 of the [execution plan](ssh-vpn-stability-comprehensive-execution-plan.md): the route to the VPS stops working when a USB iPhone is plugged in or unplugged, or on wake, while the default route looks unchanged.

## Round 12: record the moment the route fails

This round changes nothing in the app. It records what macOS does to the routing table at the moment ssh starts getting `Network is unreachable`, so that the fix can be chosen from evidence.

`Scripts/mac-validate.sh routewatch [secs]` (default 600 s, Ctrl-C stops it early) writes a folder on the Desktop:
- `timeline.txt`: twice a second, every change in:
  - the immediate result of a connect to the VPS's SSH port (the socket closes before any SSH exchange, so the server logs nothing)
  - `route get` for the VPS
  - the physical default route
  - the interfaces' IPv4 addresses
- `snapshots.txt`: the routing table (without the tunnel's bulk prefixes), the interfaces and the ARP table at the start, whenever the VPS becomes unreachable, and at the end.
- `monitor.txt`: `route -n monitor`, every routing change macOS makes, timestamped.

It needs no root.

Steps:
1. Quit SwiftSshVPN. Then `git fetch`, `git checkout sprint12/vps-route`, `./build-app.sh` and `open build/SwiftSshVPN.app`. The app's code is the same as `main`; the build only refreshes the scripts.
2. Connect in Full VPN mode with 2 workers, on the Wi-Fi you will use for the whole round.
3. Run `Scripts/mac-validate.sh routewatch 600` and keep it running. While it runs, a minute or so apart, noting the time of each:
   1. plug the iPhone in by USB with Personal Hotspot on
   2. unplug it
   3. plug it in again, then unplug it again
   4. sleep the Mac for a minute and wake it
4. After routewatch ends, export the support bundle from the Diagnostics tab, disconnect, and run `Scripts/mac-validate.sh cleanup`.
5. Upload the routewatch folder, the routewatch report, the support bundle, the cleanup report and `logs/disconnects.log` to `test_results/round12/`, with the times from step 3.

Expected: `timeline.txt` shows `connect ENETUNREACH` at some of the steps, and `snapshots.txt` and `monitor.txt` show what the routing table held, and what changed, at that moment. The VPN recovers on its own each time, as in round 10b.

## Results

| Date | Build | Check | Result | Notes |
|---|---|---|---|---|
| | (this branch) | Round 12: routewatch through USB plug, unplug and sleep | Not yet run | |
