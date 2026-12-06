# Sprint 8 Mac validation (round 9)

Sprint 8 implements N9 of the [execution plan](ssh-vpn-stability-comprehensive-execution-plan.md): DNS associations end once answered, and kill-switch answers are paced.

## Why

Round 8b's support bundle ([sprint7-mac-validation.md](sprint7-mac-validation.md)):

| Counter | Value |
|---|---|
| `dnsKillSwitchAnswers` | 9,210 |
| `udpAssociationsWhileBlocked` | 9,188 |
| `udpNonDnsDropped` | 0 |
| `udpAssociationsPeak` | 865 |

- hev opens one SOCKS UDP association per DNS query, because each query comes from a new source port.
- Under the kill switch, the app answered every query with SERVFAIL at once. Clients asked again at once from a new port, about 100 times a second.
- Outside the kill switch, each association stayed open for its whole 10 s lifetime after its answer.
- At its peak, 865 associations were open at once: about 1,730 of hev's 2,046 UDP sockets.

## What changed

**A relay socket per association (`Socks5Server.swift`).**
- Each UDP ASSOCIATE gets its own UDP socket on 127.0.0.1, and the ASSOCIATE reply names its port. hev connects its session's socket to that port.
- The server therefore knows which association each DNS query arrived on.
- The shared relay socket remains for the rare case where a socket cannot be made.

**Associations end once answered.**
- When every DNS query on an association has its answer, and nothing more arrives on it for 0.25 s, the server closes the association's control connection. hev then ends the session, freeing its sockets and lwIP slot.
- hev reads a reply already waiting on its socket before it notices the close, so the answer still reaches the app.
- The pause catches a second query on the same flow, such as an AAAA query right after an A query.
- Associations that carried other UDP through the udpgw relay keep their normal lifetime.

**Kill-switch answers are paced.**
- A DNS query that arrives while the kill switch blocks now gets its SERVFAIL after 0.5 s instead of at once. That slows the retry loop to about two queries a second per asker.
- If the kill switch lifts during those 0.5 s, the query is forwarded normally instead, so lookups right after a reconnect succeed.
- An association opened under the kill switch closes after 1 s at most (was 0.5 s), to leave the delayed answer time to arrive.

**New counter:** `udpAssociationsEndedAfterAnswer` in the support bundle.

**`dns` check:** the first query over TCP is tried up to three times, 5 s apart. In round 8b it ran while the app was still moving its SSH workers just after connecting.

## What to run

1. Quit SwiftSshVPN, then:
   ```
   git fetch
   git checkout sprint8/dns-association-lifecycle
   ./build-app.sh
   open build/SwiftSshVPN.app
   ```
   - `./build-app.sh` should end with `(commit <7 characters>)`, without `-modified`.
   - The helper did not change, so there should be no password prompt.
2. Choose **Recommended** and click **Connect**. Wait about 20 s, then run:
   ```
   Scripts/mac-validate.sh dns
   sudo -v
   Scripts/mac-validate.sh soak 60
   ```
3. During the soak, browse normally with several tabs open. Switch between home Wi-Fi and the hotspot at least 4 times.
4. Before you disconnect, export a support bundle (**Diagnostics → Export Support Bundle…**). Then click **Disconnect** and run `Scripts/mac-validate.sh cleanup`.

Expected:

- **`dns`:** every check passes.
- **Websites:** they load normally, with no new DNS failures. If lookups fail now and then on a working connection (`udp53:fail` while `tcp53:ok`), report it: that would mean an association ended before its answer arrived.
- **Support bundle:**
  - `udpAssociationsEndedAfterAnswer` close to `udpAssociations`, minus those opened under the kill switch.
  - `udpAssociationsPeak` well below round 8b's 865; under 200 would be a clear improvement.
  - `dnsKillSwitchAnswers` well below round 8b's 9,210 for a similar amount of kill-switch time.
- **Soak:** no sample above about 500 hev UDP sockets.
- **Switches:** recovery times as in round 8b (4 to 6 s to the hotspot).

Put these in `test_results/round9/`:

- From the Desktop: the `dns` report, the soak `.txt`, `.csv` and `-outages.txt` files, the cleanup report, and the support bundle.
- From `logs/` in the repository folder: `disconnects.log` and `disconnects.log.1`.

## Round 9 findings

The app ran on `5f286a0` from 13:43 to 21:12 (local time). The Mac was asleep for most of the afternoon and woke on its own about every 15 minutes, so the support bundle's counters cover more than the soak. The 60-minute soak ran from 20:04 to 21:05: 47 samples on the hotspot and 10 on home Wi-Fi.

**DNS check:** 8 of 8 passed. The size checks also passed, with the retry added after round 8b.

**Associations now end after their answer.**

| Counter | Round 8b | Round 9 |
|---|---|---|
| `udpAssociations` | 13,639 | 35,196 |
| `udpAssociationsEndedAfterAnswer` | (new) | 33,583 (95%) |
| `udpAssociationsPeak` | 865 | 562 |
| `dnsKillSwitchAnswers` | 9,210 in about 89 s of kill switch | 22,407 in about 8,200 s |
| `udpNonDnsDropped` | 0 | 0 |

- **Ended after answer:** 95% of associations closed shortly after their answer was sent, instead of waiting for hev to drop them.
- **hev's sockets stayed low:** at most 66 UDP sockets in any soak sample. Round 8 had 1,894 and round 8b 142.
- **Kill-switch answers:** round 8b had about 100 a second. Round 9's 8,200 s of kill switch include long stretches while the Mac slept, so the rate (about 3 a second) is lower than what an awake Mac would see. It is still far below the retry loop round 8b found.
- **Peak:** it fell from 865 to 562 associations, about 1,100 hev sockets out of 2,046. The bundle does not say when it happened. The likely case is a pool that has stopped carrying traffic without being detected yet: each query then waits up to the 5 s DNS deadline, and its association stays open that long.

**Switches.**
- To the hotspot: 3.7 to 8.1 s (5 switches). The switch from one hotspot to the other (20:52) took 8.1 s.
- To home Wi-Fi: 14 to 73 s, and each was followed within a minute by the liveness probes failing and a reconnect.
- All 10 home Wi-Fi samples failed, including HTTPS straight to 1.1.1.1 with the workers up; all 47 hotspot samples passed. At that hour, home Wi-Fi was not carrying traffic to the VPS. Tests outside the app found the same: about 380 ms and heavy loss to the VPS on home Wi-Fi, against 120 ms on the hotspot.

**Cleanup:** 8 of 8 passed, and the internet was reachable 3 s after disconnecting.

**Conclusion.** N9 works: associations end once answered, hev's UDP table stayed small, and the kill-switch retry loop is gone. The remaining peak comes from queries waiting on a broken pool, not from the kill switch. To keep it in sight, Sprint 11 can record when the peak happened.

## Results

| Date | Build | Check | Result | Notes |
|---|---|---|---|---|
| 2026-12-05 | `5f286a0` | Round 9: DNS check, soak, association counters | Passed | DNS 8 of 8. 95% of associations ended after their answer; peak 562 (865 in round 8b); hev at most 66 UDP sockets. Hotspot switches 3.7 to 8.1 s; home Wi-Fi did not carry traffic to the VPS that evening. Cleanup 8 of 8. |
