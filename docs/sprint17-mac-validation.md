# Sprint 17: fail over sooner when a new network cannot reach the VPS

## The problem (round 21b)

The Mac switched to a hotspot that could not reach VPS 1 at 22:10:22.

| Time | After the switch | What happened |
|---|---|---|
| 22:10:23 | 1 s | Fresh workers failed at once: no usable source address while the network settled. Retried. |
| 22:10:33 to 22:10:55 | 11 to 33 s | Three more fresh attempts timed out reaching VPS 1. Each time the app kept the existing workers. |
| 22:11:01 | 39 s | The periodic liveness check found the existing workers dead, and the full reconnect began. |
| 22:11:33 | 71 s | Three reconnects failed; failover to VPS 2 began. |
| 22:11:46 | 84 s | On VPS 2. |

The existing workers were dead from the switch on: their address had gone. Nothing tested them until the periodic check, 28 s after the first fresh attempt timed out.

## The change

When fresh workers **time out** reaching the VPS after a network change, the app tests the existing workers at once, before any retry. The test is the same liveness probe as before: two connections through the workers, 4 s at most.

- **They answer, or data still arrives:** they are kept and the retry goes ahead, as before. This is the settling-network case of Sprint 13 and the slow line of Sprint 15.
- **Nothing gets through:** the full reconnect starts at once. The log says "existing workers failed their liveness probes after fresh workers could not reach the VPS".

An instant failure from the Mac's own network (no usable source address, no route) still only retries: it comes while the network settles and says nothing about the VPS. Probing before the retry, not during it, keeps the probe's result current; a retry would replace the pool it measured.

The failover rule is unchanged: three failed reconnects (the profile's "fail over after" setting).

**Expected in round 21b's case:** the full reconnect at about 15 s instead of 39 s, failover at about 46 s instead of 71 s, and VPS 2 at about 60 s instead of 84 s.

## New test: `netfail`

`Scripts/autotest.sh netfail` recreates round 21b on any two networks that work:

1. It connects to VPS 1 and asks you to have the other network one click away.
2. It blocks ssh on VPS 1 for 5 minutes, then says **"Switch now"**. You switch and press Enter.
3. It waits for VPS 2 and reports:
   - the time from the switch to VPS 2: PASS up to 65 s, WARN up to 90 s;
   - when the existing workers were tested, when the full reconnect began, and when failover began;
   - any traffic outside the VPN.
4. It waits for the block to end and connects back to VPS 1.

`netfail` is not part of a plain run; ask for it by name. With `SWITCH_SSID` set, it joins that network by itself.

## Round 23 (about 20 minutes)

1. **Mac:** start on the first iPhone's hotspot, with the second network you used in round 21c ready in the Wi-Fi menu. Keep System Kill Switch off.
2. **Mac:** in the project folder:
   ```bash
   git fetch && git switch sprint17/failover-sooner && git pull
   ./build-app.sh && open build/SwiftSshVPN.app
   ```
3. **App:** Preferences, then turn on **Allow command-line control**.
4. **Mac:** `caffeinate -dis Scripts/autotest.sh netfail failover`
   - **netfail:** at "Switch now", click the other network and press Enter straight away.
   - **failover:** runs by itself on the new network; it checks that the usual failover (no network change) is as fast as before.
5. **Upload** the run folder to `test_results/round23/`.
