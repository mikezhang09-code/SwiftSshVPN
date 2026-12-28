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

3. **Mac:** `UPLOAD_TO=a1-ubuntu caffeinate -dis Scripts/autotest.sh speed`. The SFTP line should now name the number
   of connections and show a speed near the "four at once" figure (round 26: 4.8 MB/s on one
   connection against 11.6 MB/s for four).
4. **App:** in the Files window, download a large file (100 MB or more) from VPS 1 and upload it
   back. Both should finish, and the log should show `[Files] copying over 4 connections`.
5. The script uploads its run folder itself, through the app's file transfer, to
   `test_results/run-<date>-<time>` on a1-ubuntu. Say whether step 4 worked.

## What the runner covers instead (2026-12-28)

`swiftsshvpnctl upload` and `download` start the same `startTransfer` as the Files window, so the
runner's full set tests the Files code without the window: the `bigfile` test copies 512 MB to
a1 and back, kills one of the copy's SFTP connections at 30% each way, and checks that several
connections were used, that the copy resumed rather than started over, and that the file came
back identical. The tool's status now reports `bytesMoved` (bytes sent, counting any sent again)
so the test can tell resuming from starting over.

What stays for the Mac: the speed on the user's own network (step 3), and a look at the Files
window itself (step 4).

## Round 27 results (2026-12-28, build `1ee6fc4`, local Wi-Fi)

`UPLOAD_TO=a1-ubuntu Scripts/autotest.sh speed` passed, and uploaded its run folder by itself
(now `test_results/round27/`), the first real use of the automatic upload.

| | Round 26 (before) | Round 27 |
|---|---|---|
| SFTP download of 100 MB | 4.8 MB/s, 1 connection | 7.1 MB/s, 4 connections |
| One download through the tunnel | 6.5–7.2 MB/s | 6.2–6.3 MB/s |
| Four at once | 11.6 MB/s | 9.0 MB/s |

The download took 14 s: all four connections were in after 4 s, then 10 s of copying at about
10 MB/s, the network's own speed that evening. The user reported that a large download and
upload in the Files window both finished.

## A race fixed after round 27 (2026-12-28, `dd50d42`)

CI failed once on `f6da081` with `CancellationError` from a large-file test. Cause: when an
extra connection wrote a file's last piece while the job's own connection was waiting for its
turn, the waiting connection was cancelled and its error stopped the job, though the file was
complete. The job's own connection now ends quietly once the file is complete, as the extra
connections already did. `testASplitCopyFinishedByTheOtherConnectionsSucceeds` reproduced it
(failed on `bd237e4`, before the fix) and passes with it. Round 27 ran on `1ee6fc4`, which
still had the race; it is rare and did not show there.
