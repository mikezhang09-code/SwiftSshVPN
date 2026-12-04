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

## Results

| Date | Build | Check | Result | Notes |
|---|---|---|---|---|
| | (this branch) | Round 8: DNS checks, soak, build commit | Not yet run | |
