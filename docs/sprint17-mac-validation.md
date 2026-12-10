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

## Round 23 results (2026-12-10, build `ae5a31b`)

**netfail: did not test the new code, but found a bigger delay.**

| Time | After the switch | What happened |
|---|---|---|
| 20:08:23 | | ssh blocked on VPS 1 |
| 20:08:43 | −4 s | The periodic liveness check found the workers dead; the full reconnect began. This was before the switch, so the new check after a fresh timeout had no part. |
| 20:08:47 | 0 | The switch (the network's address changed from .2 to .3). |
| 20:08:52, 20:09:02, 20:09:13 | 5, 15, 26 s | Reconnect attempts #1 to #3 timed out. Each was excused as "the network changed during the attempt", because the path had changed within 15 s of its start (path events at 20:08:45 and 20:08:50). |
| 20:09:29 to 20:10:10 | 42 to 83 s | Attempts #4 to #6 timed out and counted. |
| 20:10:10 | 83 s | Failover to VPS 2 began. |

So after a switch, every attempt that starts within 15 s of any path event is excused, and each takes 8 s to time out. One switch reports several path events within about 5 s.

**plain failover: passed.** VPS 2 was in use 61 s after the block, and failover began 57 s after it (round 20: 44 to 54 s; the hotspot was slower). Three counted attempts, nothing leaked.

**Fix (build after `ae5a31b`):** a reconnect attempt that **timed out** reaching the VPS is excused for a network change only if the network changed again since the last timeout excused this way. Quick local failures (no source address, no route, no uplink) are excused as before. In round 23 this counts attempts #2 onward, so failover would have begun at about 42 s instead of 83 s. Both reconnect loops (OpenSSH and the libssh2 fallback) use the rule.

**Script fixes:** `netfail` now says "Switch now" two seconds after sending the block, not after confirming it (which took 18 s). Times before the switch show as negative, not as 86,396 s.

## Round 23b (about 15 minutes)

Same as round 23, with the new build: start on the first hotspot, with the other network one click away.

```bash
git pull && ./build-app.sh && open build/SwiftSshVPN.app
caffeinate -dis Scripts/autotest.sh netfail
```

Turn on **Allow command-line control**, switch when it says **"Switch now"** and press Enter straight away. Upload the run folder to `test_results/round23b/`.

## Round 23b results (2026-12-10, build `8726806`)

**netfail: both changes worked; VPS 2 at 67 s (WARN by 2 s).**

| Time | After the switch | What happened |
|---|---|---|
| 20:48:04 | 0 | The switch (address .3 to .2); the block went in at 20:48:05 |
| 20:48:05 | 1 s | Fresh workers: no usable source address; retried |
| 20:48:16 | 12 s | Fresh workers timed out. **New:** the existing workers were tested at once |
| 20:48:20 | 16 s | They were dead; the full reconnect began (round 21b: 39 s) |
| 20:48:29 | 25 s | Reconnect #1 timed out, excused as the network settling |
| 20:48:39 to 20:49:08 | 35 to 64 s | #2 to #4 timed out and counted (**new:** only one excused, round 23 had three) |
| 20:49:08 | 64 s | Failover began; VPS 2 in use at 67 s (round 21b: 84 s) |

Nothing left outside the VPN.

**Fix (build after `8726806`):** the fresh worker's timeout at 20:48:16 already was the one timeout this network change excuses, so the reconnect no longer excuses its own first one. Here, failover would have begun at about 47 s and VPS 2 been in use at about 50 s.

## Round 23c (about 10 minutes)

As round 23b:

```bash
git pull && ./build-app.sh && open build/SwiftSshVPN.app
caffeinate -dis Scripts/autotest.sh netfail
```

Upload the run folder to `test_results/round23c/`.

## Round 23c results (2026-12-10, build `0bb871b`): passed

| Time | After the switch | What happened |
|---|---|---|
| 21:35:28 | 0 | The switch; the block went in at 21:35:29 |
| 21:35:38 | 10 s | Fresh workers timed out; the existing workers were tested at once |
| 21:35:42 | 14 s | They were dead; the full reconnect began |
| 21:35:51 to 21:36:14 | 23 to 46 s | Reconnects #1 to #3 timed out, and all three counted |
| 21:36:14 | 46 s | Failover began |
| 21:36:21 | 53 s | On VPS 2 (49 s by the script's clock, from the Enter after the click) |

Nothing left outside the VPN.

## Sprint 17 on the Mac

| Round | Switch to VPS 2 | Full reconnect began | Excused timeouts |
|---|---|---|---|
| 21b (before) | 84 s | 39 s | none, but the old workers were kept for 38 s |
| 23 (first fix) | 86 s | before the switch (the plain check) | 3 |
| 23b (second fix) | 67 s | 16 s | 1 |
| 23c (third fix) | 49 s | 14 s | 0 (the fresh worker's timeout was the one) |

The plain failover, with no network change, was unchanged in round 23: VPS 2 at 61 s, failover at 57 s.
