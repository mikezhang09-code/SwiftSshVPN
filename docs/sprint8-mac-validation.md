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

## Results

| Date | Build | Check | Result | Notes |
|---|---|---|---|---|
| | (this branch) | Round 9: DNS check, soak, association counters | Not yet run | |
