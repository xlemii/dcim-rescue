# DCIM Rescue

Copies photos, videos and screenshots from an iPhone to a Windows PC over USB, verifying each
file and retrying the ones that fail.

![DCIM Rescue window](docs/screenshot.png)

## Why

Importing a large iPhone library on Windows is unreliable. File Explorer and the Photos app
often stop partway through when the phone locks or the connection drops, and it is hard to tell
which files were copied. DCIM Rescue copies files one at a time and checks each one before it
moves on.

## Features

- A file counts as copied only when its size on disk matches the size on the phone.
- Failed or stalled transfers are retried (5 attempts by default) and the connection to the
  phone is re-established between attempts.
- Running it again skips files that are already complete, so an interrupted transfer can be
  resumed.
- Verify mode compares the phone with the destination folder without copying anything.
- The phone's folder structure is preserved (`202506_a`, or `100APPLE` on older iOS versions).
- Original files are copied unchanged: HEIC, JPG, PNG, MOV, MP4, AAE.
- The PC is kept awake while copying.
- A log (`iphone-copy-log.txt`) and a list of failed files (`iphone-copy-failed.txt`) are
  written to the destination folder.
- The tool only reads from the phone. It never deletes or modifies anything on it.

## Requirements

- Windows 10 or 11. The tool runs on the built-in Windows PowerShell 5.1, so there is nothing
  else to install.
- Apple's USB driver, included with [Apple Devices](https://apps.microsoft.com/detail/9np83lwlpz9k)
  (Microsoft Store) or iTunes.
- A USB cable.

## Usage

1. Download the repository (**Code > Download ZIP**) and extract it.
2. Connect the iPhone, unlock it and tap **Trust** when prompted.
3. Run `DCIM Rescue.bat`.
4. Choose a destination folder and click **Start copying**.
5. When it finishes, click **Check the copy** to compare the folder with the phone.

If any files fail, click **Start copying** again. Only missing or incomplete files will be copied.

### Persistent indexes and resumable scans

- **Generate Index** scans the connected iPhone, saves a complete JSON index in
  `%APPDATA%\DCIMRescue\indexes` and loads it as the active index. It does not copy photos or require a destination.
- **Load Index** opens a file picker in that folder. Select a completed DCIM Rescue index;
  corrupt or incompatible files are rejected without replacing the current index.
- **Clear Index** clears only the active index. It never deletes the saved JSON file.
- **Start copying** and **Check the copy** use the active index only if you generated or loaded
  one. Otherwise they scan the phone fresh every time (the scan is still saved and resumable),
  so photos taken in the meantime are never silently missed. **Stop** keeps a loaded index.
- The window shows the filename, generation time, file count and total size. Saved indexes
  are snapshots: photos added or changed later may be absent or out of date. Generate a new
  index when needed. Select the correct index yourself; there is no automatic phone matching
  or library-change detection. After restarting the app, use **Load Index** to select it again.

Files are named from the device name Windows exposes and the generation time, for example
`iPhone16Pro_20261201_173000.json`. If Windows reports only `Apple iPhone`, that name is used;
the app does not guess the model. A suffix prevents overwriting an index with the same name.
The JSON contains a versioned format identifier, device name, generation time with time zone,
file count, exact total bytes, and every file's `Folder`, `Name` and 64-bit `Size`.
Cancelled or failed scans do not publish an index or replace an existing one. Saving requires
write access to that folder; a save failure stops the task before copying/checking.

#### Resume index generation

The scan saves progress after every fully scanned phone folder to
`DCIMRescue.scan-progress.json` in the same folder. **Stop**, closing/restarting the app,
or a scan error keeps the last saved checkpoint. The current unfinished folder is scanned
again on resume; completed folders and their file metadata are reused without rescanning.
The progress file has a different format from a full index and **Load Index** rejects it.
Incomplete progress is never used for copying or checking a backup.

Click **Generate Index** after an interruption. When saved progress exists, choose **Yes**
to resume, **No** to scan from scratch and replace that progress, or **Cancel** to do nothing.
The same choice appears for **Start copying** or **Check the copy** when no full index is
loaded. An already-loaded full index continues to be used directly. **Clear Index** keeps
both saved full indexes and scan progress.

Resume with the same phone/library. There is no automatic phone matching or change detection:
the saved folder list and completed folders are not refreshed. To include photos added or
changed in those folders since the scan began, choose a fresh scan. The full JSON includes
`ScanStartedAt` as well as its completion/generation time; hover over the index details to see
the scan start time. Full indexes using the version 1 format can also be loaded without
the optional scan start time field.

Progress updates replace the checkpoint atomically. If writing progress fails, the previous
checkpoint is kept and the task stops. A full index is published only after all planned folders
finish; only then is the progress file removed. Two windows cannot generate an index
at the same time. Temporary files left by a forced process exit are ignored.
All checkpoint and index writes are on the PC; the phone is only read.

Checking a loaded index only reads the backup on disk. Copying still requires the phone for
missing/incomplete files and reads the relevant phone folders on demand. The existing size
checks, skip-completed-files behavior, retries and reconnection logic remain in use.
The BAT launcher and command-line entry point are unchanged; manual index controls are in the GUI.

#### Copy performance and remaining time

With a loaded index, copying reuses phone folder references within the current run and tries
to locate each source file by its saved name. If the driver does not support direct lookup,
the app falls back to reading the current folder once. Failed attempts discard those references
before reconnecting and retrying. A file that is in the index but no longer on the phone
(for example deleted after the scan) is skipped right away instead of being retried, and is
reported as "no longer on the phone". Existing version 1 JSON indexes work without conversion
or a new scan.

Small files no longer incur a mandatory 250 ms wait before their first completion check.
Checks run immediately, then at short intervals for quick transfers and longer intervals for
longer transfers. Exact-size and unlocked-file checks remain in place; unknown-size files
still need three seconds without growth.

**Real-device testing showed a substantial speedup when copying a large photo library.**
These optimizations are especially useful for libraries with tens of thousands of files in
total and hundreds or even thousands of files per folder. The improvement varies by phone
and driver; drivers that require folder enumeration can still pause when opening a new folder.

The remaining-time display uses a simple smoothed estimate in approximate minutes. Skipping
existing files no longer resets the estimate, and brief speed changes cause smaller updates.

The offline regression tests use simulated phone objects and temporary local files; they do
not enumerate a real phone or call its transfer API:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -STA -File tests\PersistentIndex.Tests.ps1
powershell -NoProfile -ExecutionPolicy Bypass -STA -File tests\CopyPerformance.Tests.ps1
```

Recommended iPhone settings for large transfers:

- **Settings > Display & Brightness > Auto-Lock > Never**. Copying stops when the phone locks.
- **Settings > Photos > Transfer to Mac or PC > Keep Originals**. The phone then sends original
  files and does not convert them during the transfer.

### Command line

```powershell
# Copy everything (default destination: Pictures\iPhone)
powershell -NoProfile -ExecutionPolicy Bypass -STA -File src\iPhoneCopy.ps1 -Destination "D:\Photos\iPhone"

# Compare the phone with the folder without copying
powershell -NoProfile -ExecutionPolicy Bypass -STA -File src\iPhoneCopy.ps1 -Destination "D:\Photos\iPhone" -Verify

# Count files and total size only
powershell -NoProfile -ExecutionPolicy Bypass -STA -File src\iPhoneCopy.ps1 -ListOnly
```

| Parameter | Default | Description |
|---|---|---|
| `-Destination` | `Pictures\iPhone` | Destination folder |
| `-MaxRetries` | `5` | Attempts per file |
| `-StallSeconds` | `90` | A transfer with no progress for this many seconds counts as failed |
| `-Verify` | | Compare only, do not copy |
| `-ListOnly` | | List files and total size only |

The exit code is `0` on success and `1` if any file failed or is missing.

## Troubleshooting

**The iPhone Photos app shows fewer items than the number of copied files.**
This is expected. A Live Photo is a single item in the app but two files on disk (an image and
a `.MOV`). `.AAE` files hold edit data and do not appear in the app.

**Many photos are missing.**
If iCloud Photos is enabled with **Optimize iPhone Storage**, the full-resolution originals of
many photos are only in iCloud and the phone does not provide them over USB. Switch to
**Download and Keep Originals**, wait for the download to complete, then run the copy again.

**"Can't see the iPhone's photos."**
Unlock the phone and confirm **Trust**. If the phone does not appear in File Explorer, install
Apple Devices and reconnect the cable.

**HEIC or MOV files don't open.**
Install **HEIF Image Extensions** and **HEVC Video Extensions** from the Microsoft Store.

**Transfer speed.**
Transfer speed depends on the phone's USB connection. iPhones with Lightning connectors are
limited to USB 2.0, roughly 20–35 MB/s. As a reference, 55 GB (about 6,700 files) from an
iPhone 11 took around 50 minutes.

## How it works

Windows exposes the iPhone as an MTP device. DCIM Rescue accesses it through the
`Shell.Application` COM interface, the same API that File Explorer uses. It lists every file
with its size and copies files one at a time with `CopyHere`. `CopyHere` is asynchronous and
does not report errors, so the tool waits until the destination file has reached the expected
size and is no longer locked. If a file stops growing for `StallSeconds`, the attempt counts as
failed. The tool then reconnects to the phone and retries the file.

```
DCIM Rescue.bat            Launches the GUI
src/iPhoneCopyGUI.ps1      Windows Forms interface; copying runs in a background runspace
src/iPhoneCopy.ps1         Command-line interface
src/iPhoneCopy.Core.ps1    Device discovery, copy with retry, verification
src/iPhoneCopy.Index.ps1   Persistent indexes and resumable scan checkpoints
tests/PersistentIndex.Tests.ps1  Offline regression tests (no iPhone required)
```

## License

[MIT](LICENSE)
