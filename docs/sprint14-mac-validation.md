# Sprint 14: copying files between the Mac and the VPS

The SSH window has a **Files** button. It opens a window with this Mac on the left and the VPS on the right. Arrows copy the selected files and folders to the folder that is open on the other side.

## How it works

- **SFTP over its own ssh connection.** The app starts `/usr/bin/ssh … -s user@host sftp` with the profile's key, password, jump host and agent, and speaks SFTP itself (`Sources/FileTransfer`). A transfer does not use the tunnel's connections, so it does not hold up traffic inside them; it still shares the line's bandwidth. It also works while the VPN is off.
- **One connection to browse, one per transfer.** Both reconnect. The browsing connection closes with the window. A running transfer continues after the window is closed and stops when the app quits.
- **Complete or absent.** A file is written as `.swiftsshvpn-<number>.part` in the destination folder and renamed when it is complete. Cancelling removes the partial file.
- **Continuing.** After a lost connection the transfer reconnects for up to 5 minutes and goes on inside the file, repeating the last 2 MB. After that, **Resume** continues it. The partial file belongs to one source file, size and time, so copying the same unchanged file again after a restart also continues. A login that is refused is not repeated, so the VPS does not ban the address.
- **Names already in use.** All of them are found before anything is written and shown in one question: Replace, Skip (the default) or Keep Both. Folders are merged. A replaced file keeps its permissions.
- **Not copied, but listed at the end:** links to folders, broken links, devices and pipes, and anything that cannot be read or written.
- The log gets counts and errors, never file names.

Not in this version: deleting, renaming, editing, synchronizing, drag and drop, and more than one transfer at a time.

## What is tested without a Mac at hand

- `FileTransferTests` run against the real `sftp-server`: both directions, conflicts, links, unreadable files, and connections that are cut or stall in the middle of a file.
- `FileTransferModelTests` run the window's model end to end, and draw the window into pictures that CI keeps (artifact `file-window`).
- By hand on Linux with the app's ssh options and a 600 MB file: ssh was killed midway in each direction; the copy continued and was identical.

## Round 19: steps on the Mac

About 30 minutes, on the hotspot unless a step says otherwise. Uploads there ran at about 0.4 MB/s in round 18, so the large file is 100 MB. Quit the app, then rebuild and open it:

```bash
git fetch && git switch sprint14/file-transfer && git pull
./build-app.sh && open build/SwiftSshVPN.app
```

macOS may ask for access to Desktop, Documents or Downloads when you first open them. Allow it.

Make a test file and folder on the Mac, and `mkdir -p ~/ft-test` on the VPS:

```bash
mkdir -p ~/ft-back ~/ft-test/文件夹/sub && cd ~/ft-test
dd if=/dev/urandom of=big.bin bs=1m count=100
for i in $(seq 200); do echo $i > 文件夹/sub/$i.txt; done
```

1. **Both directions.** Connect the VPN, open the SSH window, press **Files**. Open `ft-test` on both sides. Copy `文件夹` to the VPS, then back to another folder on the Mac (`~/ft-back`). Expected: 200 files each way, names intact.
2. **Browsing during a transfer.** Copy `big.bin` to the VPS. Meanwhile open folders on both sides and a web page. Note the speed shown and whether the page loads.
3. **Network switch.** Start `big.bin` again (choose Replace) and switch from the hotspot to home Wi-Fi midway. Expected: "Connection lost. Reconnecting…", then it goes on from about the same percentage. Once it does, switch back to the hotspot, where the rest is faster; it should go on again.
4. **Check the copy.** `shasum -a 256 ~/ft-test/big.bin` on the Mac and `sha256sum ~/ft-test/big.bin` on the VPS give the same value. Then copy it back to `~/ft-back` and check that copy too.
5. **Cancel.** Start `big.bin` with Keep Both and cancel midway. `ls -A` in that folder on the VPS shows no `.swiftsshvpn-` file.
6. **Same names.** Copy `文件夹` again. Expected: one question that lists all 200 files. Try Skip for all.
7. **VPN off.** Disconnect the VPN, open **Files** and copy one small file.
8. Export a support bundle and upload it to `test_results/round19/` with a screenshot of the window and notes on anything that looks or feels wrong.

## Results

Round 19, 2026-12-08, 14:46 to 16:24, build `57d25b7`, hotspot, Seoul VPS. From the log, the support bundle and the user's screenshots.

| Step | Result |
|---|---|
| 1. Both directions | Passed. 200 files to the VPS in 27 s, and back together with `big.bin` (201 items in 30 s). Names intact. |
| 2. Browsing during a transfer | Passed, as reported by the user. `big.bin` took 3 min 35 s to upload (0.5 MB/s). |
| 3. Lost connection | Passed at 15:41 to 15:47, with the VPN off and Wi-Fi turned off for about a minute instead of a switch to home Wi-Fi. At 32.6 of 104.9 MB the window showed "Connection lost. Reconnecting…". Back on the hotspot it went on without **Resume**, and the checksum on the VPS is right. In the first run (15:14) the connection was never lost. |
| 3b. Two switches, VPN connected | Passed at 16:20 to 16:22, between two iPhone hotspots. Switches at 16:20:54 and 16:21:43; new VPN workers were in use 5 s and 4 s later. The transfer noticed after 29 s each time, went on by itself, and finished 7 s after the second time. The checksums are the same. |
| 4. Check the copy | Passed. All three checksums are the same. The download was made before the Replace upload, and the VPS copy was checked after it. |
| 5. Cancel | Passed. `ls -A` shows only `big.bin` and `文件夹`. |
| 6. Same names | Passed. One question with 200 files; `0 files copied, 200 skipped`. |
| 7. VPN off | Passed. One file, 2 s. |

The transfer waits for ssh to notice a dead connection (25 to 30 s), although the app knows at once that the network changed. Telling it would save most of that. Not changed in this sprint.

Small files go one after another, about 0.13 s each on this line, so a folder with thousands of them takes long. Not changed in this sprint.
