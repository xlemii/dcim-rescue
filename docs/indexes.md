# Persistent indexes and resumable scans

[Back to README](../README.md)

## Index buttons

- **Generate Index** scans the connected iPhone, saves a complete JSON index in
  `%APPDATA%\DCIMRescue\indexes` and loads it as the active index. It does not copy photos or require a destination.
- **Load Index** opens a file picker in that folder. Select a completed DCIM Rescue index;
  corrupt or incompatible files are rejected without replacing the current index.
- **Clear Index** clears only the active index. It never deletes the saved JSON file.
- **Rescan unreadable** appears only when the loaded index is partial (see
  [Unreadable file names](#unreadable-file-names)). It reads again only the phone folders with
  unreadable names and saves the result as a new index, which becomes active.
- **Start copying** and **Check the copy** use the active index only if you generated or loaded
  one. Otherwise they scan the phone fresh every time (the scan is still saved and resumable),
  so photos taken in the meantime are never silently missed. **Stop** keeps a loaded index.
- With an index loaded, **Folders...** lets you choose which folders **Start copying** processes;
  all folders are selected by default. **Check the copy** still checks the entire index.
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

## Resume index generation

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

## Unreadable file names

Windows sometimes reports a file on the phone with an empty name, or with a name that cannot be
used safely on Windows (reserved names such as `CON`, invalid characters, a trailing period or
space, a duplicate in the same folder). Such a name is never used as a path below the destination.

- While scanning, the name is read from `System.FileName`, the item name and the last part of
  `System.ItemPathDisplay`, and read again after short pauses if none is usable.
- At the end of the scan, only the folders with such files are read once more, because a name
  is often missing just for a moment (e.g. photos iOS is still saving).
- Files whose names are still unusable are left out of the plan instead of failing the whole
  scan. Each one is logged with its folder, size and reason. The index is saved as **partial**:
  the JSON gets an optional `Unreadable` list (`Folder`, `Name`, `Size`, `Reason`) that is
  shown in the window and is never used for copying. Complete indexes do not contain this field.
- Copying and checking a partial index process all other files, then report a **PARTIAL
  BACKUP** instead of "All files copied successfully". The left-out files are listed in
  `iphone-copy-unreadable.txt` in the backup folder; the file is removed after a later
  complete copy. Copy those files with File Explorer, or generate a new index later.
- **Rescan unreadable** fixes a partial index without a full scan: only the affected folders
  are read again (other folders keep their saved contents, so use the same iPhone). The result is
  saved as a new JSON file next to the old one, which is kept, and is loaded as the active index.
  It keeps the original `ScanStartedAt`, because the other folders are as old as the first scan.
  If some names are still unreadable, the new index stays partial. A failed or stopped rescan
  leaves the loaded index and all files unchanged.
- Scan progress saved by an older version with such names no longer blocks the scan. On resume,
  only the affected folders are read again; all other completed folders are reused.
- **Load Index** still rejects a full index with an unsafe name in `Files`. The error names the
  folder, file, size and reason.

## Copy performance and remaining time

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
