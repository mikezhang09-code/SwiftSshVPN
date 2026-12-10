# Sprint 18: change VPS by hand without traffic leaving the VPN

## The problem (round 22)

A change of VPS by hand disconnected first, then connected to the other VPS. In between, without the system kill switch, traffic took the Mac's own route: 4 s at the soak's two hourly changes. A failover did not have this gap: since Sprint 15 it keeps the tunnel up, with traffic blocked, until the next VPS is connected.

## The change

A change by hand now takes the failover's path when both profiles use the Full VPN and its tunnel is running:

1. While names can still be looked up through the VPN, the app looks up the next VPS's address.
2. It keeps the tunnel up, moves the VPS route to the next VPS, and connects there. Traffic sent meanwhile is refused, not sent outside the VPN.
3. If the next profile needs other tunnel settings, the tunnel is replaced with traffic blocked by PF, as in a failover.

It falls back to disconnecting first, with a log line saying so, when the next address cannot be looked up, the next profile uses a jump host, or either profile is not a Full VPN.

**Where:**
- `swiftsshvpnctl connect <profile>` while connected to another VPS. It answers "Switching to …".
- The window: with another VPS connected, the panel of the selected profile shows **Switch to *name*** and **Disconnect**. Before, it showed the connected VPS's buttons under the other profile's name.

If the next VPS cannot be reached, the change ends in an error, as a failed connect did before: it does not go back to the previous VPS.

## New test: `vpsswitch`

`Scripts/autotest.sh vpsswitch` changes VPS four times through the tool: VPS 1 to VPS 2 and back, twice. It needs no one at the Mac and takes about 3 minutes.

- **PASS:** no traffic outside the VPN in any change, and each change takes at most 30 s.
- It also checks the log says each change kept the tunnel up, and counts the seconds traffic was blocked.

`vpsswitch` is now part of a plain run. The soak's hourly changes now report traffic outside the VPN as a WARN.

## Round 24 (about 10 minutes)

1. **Mac:** any one network. Keep System Kill Switch off, since that is the case that leaked.
2. **Mac:** in the project folder:
   ```bash
   git fetch && git switch sprint18/seamless-switch && git pull
   ./build-app.sh && open build/SwiftSshVPN.app
   ```
3. **App:** Preferences, then turn on **Allow command-line control**.
4. **Mac:** `caffeinate -dis Scripts/autotest.sh vpsswitch`
5. **App, after it finishes:** select the other VPS in the sidebar, click **Switch to …**, and check that it connects there. Then switch back the same way.
6. **Upload** the run folder to `test_results/round24/`.

## Round 24 results (2026-12-10, build `c33d969`)

**vpsswitch: passed.** Each change logged "Switching to …; keeping utun25 up", moved the VPS route, and came back on the same utun25.

| Change | Took | Traffic checks blocked | Outside the VPN |
|---|---|---|---|
| VPS 1 to VPS 2 | 5 s | 3 | none |
| VPS 2 to VPS 1 | 2 s | 1 | none |
| VPS 1 to VPS 2 | 3 s | 2 | none |
| VPS 2 to VPS 1 | 2 s | 1 | none |

The window's **Switch to** button was tried after the script had finished, so it is not in these logs. The user confirmed it switched to the other VPS and back.

**Sprint 18 is done.**
