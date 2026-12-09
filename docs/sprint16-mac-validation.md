# Sprint 16: the 3-hour soak, on a Mac

Sprint 16 adds one test to `Scripts/autotest.sh`: `soak`. It repeats the 3-hour soak that failed in round 18, on the code merged in Sprint 15, and runs by itself through `swiftsshvpnctl`. The app does not change, so there is nothing new to build beyond `main`.

## What the soak does

`Scripts/autotest.sh soak` keeps the VPN on for 3 hours (`SOAK_MINUTES`, default 180) and changes VPS once an hour (`SOAK_SWITCH_MINUTES`, default 60; 0 for never): VPS 1, then VPS 2 after an hour, then VPS 1 again after two.

| Recorded | How often | File |
|---|---|---|
| VPN state, profile, interface | every second | `status.csv` |
| Where traffic leaves from, and on which interface | every second | `egress.csv` |
| Whether VPS 1 answers directly | every 5 s | `reach.csv` |
| github.com over HTTPS | every 15 s | `web.csv` |
| The app's CPU, memory and open files; hev's CPU and memory; SSH workers | every 30 s | `resources.csv` |
| The app's log | every 3 s | `app.log` |

Every 5 minutes it prints a line with the time, the state and the seconds without traffic so far.

## How it is judged

| Check | Pass | Warn | Fail |
|---|---|---|---|
| Gaps in traffic of 5 s or more, outside the hourly VPS changes | none, or none over 30 s | longest 31 to 120 s | longest over 120 s |
| Each such gap has a reason in the log (a network change, a wake, a reconnect or a failover) | all have one | any without | |
| Traffic outside the VPN, outside the hourly changes | none | | any |
| Memory and open files, the first 10 minutes against the last 10 | grow by under 150 MB and 300 files | more | |
| github.com loads | 98% or more | fewer | |
| Connected at the end | yes | | no |

`soak-outages.txt` lists every gap with the app's log lines around it. The hourly changes are a change by hand, which disconnects for a moment: traffic in that moment is counted apart, as a known gap (see the plan, "a manual VPS change drops the VPN for a few seconds").

## Round 22: steps (about 3 hours 10 minutes)

1. **Mac:** use one network for the whole run, the one you use most. Plug the Mac in and keep the lid open. Keep System Kill Switch off.
2. **Mac:** in the project folder:
   ```bash
   git fetch && git switch sprint16/soak && git pull
   ./build-app.sh && open build/SwiftSshVPN.app
   ```
3. **App:** Preferences, then turn on **Allow command-line control**.
4. **Mac:**
   ```bash
   caffeinate -dis Scripts/autotest.sh soak
   ```
   It asks for nothing after it starts. Normal use of the Mac is fine; avoid sleep and network changes, so that any gap the soak finds is the app's own.
5. **Upload** the folder named on the last line to `test_results/round22/`.

Ctrl-C stops it early; the report is still written for the part that ran.
