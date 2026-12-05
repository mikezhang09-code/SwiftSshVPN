# Sprint 7 Mac validation (round 8)

Sprint 7 implements N5 of the [execution plan](ssh-vpn-stability-comprehensive-execution-plan.md): DNS cache correctness. It also makes every build record its commit, and stops a build from modifying the tracked hev binary.

## What changed

**DNS cache (`DnsResponseCache` in `Socks5Server.swift`).** The forwarder used to:
- raise a TTL of 0 to 5 s
- keep every NXDOMAIN for 15 s
- keep a NOERROR answer with no records (NODATA) for 300 s
- share one cache entry between queries that asked for different things

Now:

- **Positive answers** are kept for their smallest record TTL, up to 1 hour. A TTL of 0 is not cached. A TTL with the top bit set counts as 0 (RFC 2181).
- **Negative answers** (NXDOMAIN and NODATA) are kept for the SOA's negative TTL: the smaller of the SOA record's TTL and its MINIMUM field (RFC 2308), up to 5 minutes. An answer without an SOA is kept for 5 s.
- **Not cached:** SERVFAIL, REFUSED and truncated upstream replies.
- **Cache and coalescing key.** It is the question plus the RD, AD and CD flags, whether EDNS is used, the DO bit and the EDNS options. A DNSSEC query no longer gets the reply cached for a plain one, and the reverse. Queries carrying a client subnet or cookie only share an entry with identical ones. The transaction ID and UDP size are not part of the key.
- **UDP size.** A reply larger than the client accepts (its EDNS size, or 512 bytes without EDNS) is sent as header and question with TC set, plus the OPT record when it fits. The client then asks again over TCP, which reaches the resolver through the tunnel without the forwarder.
- **Counter:** the support bundle has a new `dnsTruncatedReplies` counter.

**Build commit.**
- `build-app.sh` writes the commit into the app (`SwiftSshVPNGitCommit` in Info.plist), with `-modified` when tracked files had uncommitted changes.
- The app logs it when connecting: `Starting Full VPN (utun) for … (build abc1234)`.
- It also appears on the first lines of each disconnect snapshot (`| build: abc1234`) and as `build` in the support bundle.

**hev binary.**
- `build-app.sh` now builds hev into `build/hev/` and copies it into the app. The copy in `Sources/SwiftSshVPN/Resources/` stays as committed, so `git status` stays clean after a build.
- The app runs the freshly built hev exactly as before.
- To replace the committed copy on purpose (after a change in `vendor/hev-socks5-tunnel`), run `UPDATE_TRACKED_HEV=1 ./build-app.sh`.

## What to run

1. Quit SwiftSshVPN, then:
   ```
   git checkout -- Sources/SwiftSshVPN/Resources/hev-socks5-tunnel
   git fetch
   git checkout sprint7/dns-cache-correctness
   ./build-app.sh
   git status --short
   open build/SwiftSshVPN.app
   ```
   - The first line undoes the earlier builds' change to that file. It is needed only once.
   - `./build-app.sh` should end with `Built app at: … (commit <7 characters>)`, without `-modified`.
   - `git status --short` should print nothing.
   - The helper did not change, so there should be no password prompt.
2. Choose **Recommended**, click **Connect**. The log's `Starting Full VPN …` line should end with `(build <the same commit>)`.
3. Run the DNS checks:
   ```
   Scripts/mac-validate.sh dns
   ```
   - A 1,187-byte `TXT google.com` answer, asked without EDNS, comes back truncated with TC set. dig then gets all of it over TCP.
   - The same answer asked with an EDNS size of 1232 comes back whole.
   - A `+dnssec` query right after a plain one gets RRSIG records, and a plain query after that gets none.
   - A name that does not exist returns NXDOMAIN twice.
4. Run a soak of at least 60 minutes, with normal browsing and a few network switches:
   ```
   sudo -v
   Scripts/mac-validate.sh soak 60
   ```
5. Before you disconnect, export a support bundle (**Diagnostics → Export Support Bundle…**). Then click **Disconnect** and run `Scripts/mac-validate.sh cleanup`.

Expected:

- `dns` passes every check.
- **The soak shows no new kind of DNS failure.**
  - No `udp53:fail tcp53:ok` sample.
  - Websites load normally, including sites with large DNS answers.
- **The support bundle has a `build` value and a `dnsTruncatedReplies` counter.**
  - A few truncated replies are normal.
  - A count close to `dnsQueries` would mean macOS's own resolver advertises a small size and falls back to TCP for most lookups. Report it.
- Switches still recover within about 10 s, as in round 7b.

Put these in `test_results/round8/`:

- From the Desktop: the `dns` report, the soak `.txt`, `.csv` and `-outages.txt` files, the cleanup report, and the support bundle.
- From `logs/` in the repository folder: `disconnects.log` and `disconnects.log.1`.

## Round 8 findings

A 60-minute soak on `92f18b0`, 08:16 to 09:16, then normal use until 09:34. 59 samples, 2 without traffic. The tunnel never went down, and the cleanup passed 8 of 8.

**DNS changes worked.**
- **`dns` check:** the six checks of the new behaviour passed.
  - Truncation without EDNS, then the full answer over TCP.
  - The whole answer with EDNS 1232.
  - DNSSEC and plain queries kept apart in the cache, in both orders.
- **NXDOMAIN check:** the two failures were the script's mistake, not the app's. Servers for example.com now answer NOERROR with no records for names that do not exist; 1.1.1.1 and 8.8.8.8 give the same answer directly. The check now uses `.invalid`, which never exists.
- **Truncation in real use:** only 2 of 2,270 forwarded queries got a truncated reply. macOS's resolver accepts large replies, so the size limit costs normal browsing nothing.
- **Cache:** 305 queries were answered from it.
- **Build commit:** `Starting Full VPN … (build 92f18b0)` was logged at connect. All 13 disconnect snapshots and the support bundle carry the same commit.

**Switches.**
- To the hotspot: 5.8 s (09:10). A reconnect that started on home Wi-Fi finished 4 s after the switch to the hotspot (09:33).
- To home Wi-Fi: 11.8 s and 13.9 s (09:07, 09:19). As in round 7b, home Wi-Fi itself is slow to reach the VPS.
- After the soak, on home Wi-Fi, the liveness probes escalated 4 times in 12 minutes (09:20, 09:27, 09:28, 09:32), each costing 10 to 14 s. The same pattern appeared in rounds 7 and 7b.

**hev near full once.** At 09:07:46, 2 s after the kill switch engaged for the switch to home Wi-Fi, hev held 1,894 UDP sockets (full is 2,046) and 947 TCP sockets. A minute later it held 6.
- Engaging the kill switch closes every open association, and hev ends a session when its control connection closes. So those roughly 950 associations were all opened within those 2 s.
- The support bundle shows `dnsPolicyBlocks` at 6,818 against 2,270 forwarded queries, with about 75 s of kill switch in all. That counter mixes kill-switch SERVFAILs with synthetic empty AAAA answers, so it cannot say which clients opened the associations.
- One likely cause: every query is answered SERVFAIL at once under the kill switch, so clients ask again at once from a new port, and each new port is a new association. Browsers retrying QUIC are another.

**Changes on `sprint7/dns-cache-correctness`:**
- **Shorter lifetime:** an association opened while the kill switch blocks now closes after 0.5 s instead of 2 s. A SERVFAIL is sent within milliseconds, so it still arrives.
- **New support-bundle counters,** to identify the source next round:
  - `udpAssociations`, plus `udpAssociationsWhileBlocked`
  - `udpAssociationsOpen` and `udpAssociationsPeak`
  - `dnsKillSwitchAnswers` (kill-switch SERVFAILs only)
  - `udpNonDnsDropped` (datagrams to ports other than 53, such as QUIC, that were dropped)
- **`dns` check:** the NXDOMAIN check now uses `.invalid`.

## Round 8b: what to run

1. Quit SwiftSshVPN, then:
   ```
   git pull
   ./build-app.sh
   open build/SwiftSshVPN.app
   ```
   The build should end with the new commit. No password prompt is expected.
2. Choose **Recommended**, click **Connect**, then:
   ```
   Scripts/mac-validate.sh dns
   sudo -v
   Scripts/mac-validate.sh soak 60
   ```
3. During the soak, switch between home Wi-Fi and the hotspot at least 4 times, while a browser has several tabs open.
4. Export a support bundle before you disconnect, then click **Disconnect** and run `Scripts/mac-validate.sh cleanup`.

Expected:
- **`dns`:** every check passes, including NXDOMAIN.
- **hev's sockets:** no sample above about 1,000 UDP sockets.
- **The new counters:** `udpAssociationsWhileBlocked` against `dnsKillSwitchAnswers` and `udpNonDnsDropped` shows what opens associations under the kill switch.

Put the files in `test_results/round8b/`, as for round 8.

## Results

| Date | Build | Check | Result | Notes |
|---|---|---|---|---|
| 2026-12-05 | `92f18b0` | DNS checks, soak, build commit (round 8) | Passed, one finding | The six checks of the new DNS behaviour passed; the NXDOMAIN check failed because example.com no longer returns NXDOMAIN (script fixed). 2 of 2,270 replies truncated. Build commit shown everywhere. hev reached 1,894 UDP 2 s into a kill-switch window. |
| | (this branch) | Round 8b: kill-switch association lifetime 0.5 s, association counters | Not yet run | |
