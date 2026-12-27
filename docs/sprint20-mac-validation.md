# Sprint 20: large files over several SFTP connections — Mac steps

## What changed

A file of 16 MB or more is copied over up to four SFTP connections at once instead of one. Each
connection is its own ssh login with its own 2 MB window, so on a long round trip a large file
goes faster. Uploads and downloads both use it, in the Files window and through `swiftsshvpnctl`.

- The app's log shows `[Files] copying over 4 connections` when the extra connections join.
- Pieces go out in order and no connection gets more than 16 MB ahead of the first unwritten
  byte. After a lost connection or a network change, the copy continues from at most 16 MB before
  where it stopped.
- If an extra connection cannot be opened, the transfer carries on with fewer and tries again
  after 30 s.
- Profiles that log in with a security key (FIDO) keep one connection, because every login needs
  a touch.

## Round 27 (about 10 minutes)

1. **Mac:** use one network, with the app open and **Allow command-line control** on.
2. **Mac:** in the project folder:

       git fetch && git switch sprint20/parallel-sftp && git pull
       ./build-app.sh && open build/SwiftSshVPN.app

3. **Mac:** `caffeinate -dis Scripts/autotest.sh speed`. The SFTP line should now name the number
   of connections and show a speed near the "four at once" figure (round 26: 4.8 MB/s on one
   connection against 11.6 MB/s for four).
4. **App:** in the Files window, download a large file (100 MB or more) from VPS 1 and upload it
   back. Both should finish, and the log should show `[Files] copying over 4 connections`.
5. **Upload** the run folder to `test_results/round27/` and say whether step 4 worked.
