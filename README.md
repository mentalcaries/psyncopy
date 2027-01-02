# PSync 0.3.6 — development preview

PSync checks all selected folders before copying. The percentage tracks logical
bytes across missing files and destinations, counting a resumed prefix once.
Speed and time remaining estimate the copy workload; final checks may take
longer. The bar holds at 99% during final verification. Motion respects
Reduce Motion at launch and stops on pause or after 10 seconds without updates.

Choose **Details** to see the transfer queue, search filenames (⌘F), cycle
filters, or reveal completed copies in Finder. The final report groups results
by source and destination. Expand existing files or the log for more detail.
Use the toolbar arrows or ⌘[ and ⌘] to move between views during a run.

Native Apple Silicon Mac app. Blood 0.0.26 implements the interface, job
configuration and comparison policy. `mac.m` handles process management,
volume identity, streaming CommonCrypto SHA-256 and exclusive file creation.

## Try it with disposable folders

1. Open `dist/PSync.app`. Choose a source folder and one or more existing,
   separate destination folders. Use ordinary folders below the volume roots.
2. **Save & preview** stores the mapping and compares file contents without
   modifying the selected folders. See **Activity** for differences and
   **Duplicates** for identical source files. Expected copies at destinations
   are excluded from duplicate detection.
3. **Approve & run** approves only the selected folder. PSync rescans and
   fills missing paths now and, optionally, on subsequent launches. Different bytes at an
   existing path trigger a warning. User files are never automatically replaced or deleted.
4. **Verify all files** compares without copying. **Sync now** on Overview
   copies missing files for all active approved folders, including manual ones.
   **Retry sync** keeps the original run’s scope. The individual sync button on **Synced Folders**
   restricts copying to that folder. Closing the app stops the worker.
5. Under **Synced Folders**, expand a row to open locations in Finder or
   use **Compare** to inspect individual files. Use **•••** to manage a folder.
   **Rename** changes the display name only. Removing a mapping leaves the
   files on disk.

## Changing a destination

In **Synced Folders**, choose **••• → Edit folders…**, then **Change folder…**
beside the destination. Select **Review changes** to check the paths.
You can replace a folder with a child or parent if the new path stays separate
from the source, other configured roots and PSync data. **Change & scan** saves
the replacement and runs a read-only scan. Review the new path and select
**Approve & run** to enable copying for the folder again. Existing files stay
in place. A paused folder stays paused until resumed.

Select a device under **Storage** to see capacity at the last scan, configured
folders and actions. **Sync folder** applies to all destinations of that folder.
**History** and **Previous locations** show recorded changes. Finder opens an
old folder only if its identity still matches.

## Reading results

During checks, Overview names the active folder and shows its position among
unpaused folders. **Show details** reveals the current location, available
filename, file count for that location and elapsed time. Transfer progress
appears when copying starts.

The Overview summary shows the latest result and its age. Choose **Details**
or **Review** for the full timestamp, duration, counts and activity.

**All files in sync** means a fresh check matched every expected copy without
copying anything. **Backup complete** requires at least one file copied.
**No changes detected** uses previous results. Activity and History omit zero
counts. **Verified** requires
SHA-256 matches for all expected files in a nonempty source. Extra files on
the destination are preserved. Check **Activity** for the latest details and
**History** for earlier per-destination results. The time shown for a run
includes scanning and verification across all folders. An offline destination
can show a previous verification time; it cannot pass a new check while offline.

Enable completion notifications under **Settings**. The Dock badge indicates
warnings. macOS notification settings can suppress alerts.

## Interrupted copies and startup checks

Retry a stopped sync with **Sync now**. For files of at least 1 MiB, PSync
keeps a local transfer receipt when the destination supplies stable file
identity. It compares the staged prefix byte for byte, appends only the
remaining data, and checks SHA-256 before and after publication. **Pause** keeps
the worker available. Quitting, a crash or a disconnect preserves eligible
partial copies. **Cancel** requests removal of the current temporary copy.
If the drive is unavailable, the next approved sync rechecks ownership first.

When the source changes or a prefix fails validation, PSync starts a new
attempt. After a fresh, successful check of the published file, it can remove
superseded stages whose recorded identity and checkpoint contents still match.
Cleanup moves a candidate to a new `.psync-check-*` folder, then checks the
open file and its contents again before removal. This adds destination reads,
especially on SMB. If cleanup is interrupted or the file changes during the
move, look for a preserved partial in that folder on the next scan.
Read-only scans never clean up stages. Edited files, replacements, links and
unrecognized stages stay in place. Look for **Review partial** in **Activity →
Needs review** and use the folder button to reveal the file. Older receipts
can still resume matching data but lack the evidence needed for automatic
cleanup after a source edit.

Some SMB servers require a second full write from staging to the final name.
If that write was interrupted, check the visible file manually. PSync will
never append to or remove it. If appropriate, move it aside and retry to
reuse the complete stage.

Under **Settings → When PSync opens**, choose:

- **Check for changes** (new installations): read new and changed files and
  reuse previous results for up to 24 hours when paths, identities and metadata match.
- **Verify all files**: read the contents of every file in active folders.
- **Do nothing**: skip checking and copying at startup. Folder choices are saved.

Both automatic options can copy missing files for approved folders with
startup copying enabled. Existing settings are preserved. Existing folders
without a saved preference still use **Verify all files**.

### How quick checks work
The app still enumerates folders. **Unchanged** uses historical evidence and
does not advance the last verification time. An edit or storage fault that
leaves metadata unchanged can escape this check. Use **Verify all files** on Overview
for a full read-only check at any time. In **Compare**, choose **Unchanged**
to see saved matches for the selected destination, or **Check** for a fresh
comparison. The first launch after 24 hours,
a changed configuration or an invalid inventory also reads all contents.

Settings and per-process reports (including filenames) are stored under
`~/Library/Application Support/PSync`. Removing a folder does not erase old
reports. History retains the newest 2,000 destination records and a separate
last verification time for each registered source and destination identity.

## Limits

- This preview does **not** assess whether photos can be removed. Keep existing
  backups. Two folders can share a physical device. An interrupted transfer may
  leave a hidden `.psync-*.partial` file when ownership cannot be established.
- Full scans read whole files on all connected destinations. Test small folders
  first. Verification covers file contents, not timestamps, extended attributes,
  access control lists or catalog consistency. Select completed catalog backups.
  `.DS_Store` and `._` names are excluded; links and unsupported files can make
  an entire folder ineligible for copying.
- The tested SMB share rejects exclusive renames. In that case PSync creates
  the final file exclusively and verifies it again. This can require twice the
  file size in free space. Interrupted copies may leave a partial file under
  the final name. Review differences manually; PSync won't replace that file.
  exFAT and identity stability across remounts need more testing.
- Archiving, space reports, monitoring,
  menu bar controls and restore workflows are future work.

## Development

Install [Blood](https://github.com/anomalyco/blood) and Xcode Command Line Tools.
`make verify app` runs checks, tests and lint, then builds and ad-hoc signs the
app. Override `BLOOD` if the compiler is outside `~/.blood/bin`.
`python3 tests/startup_choices.py` checks startup preferences and approval.
`python3 tests/startup_profile.py [PATH]` measures first, repeat and full worker
checks with a disposable destination. Timings include process and socket overhead.
`python3 tests/startup.py` opens short-lived app windows on a logged-in Mac
with a temporary home and simulated local destinations. `python3 tests/volume.py PATH`
creates a disposable directory under PATH to test copying and conflict safety.
`python3 tests/recovery_session.py [PATH]` checks that the packaged app leaves
stages untouched in preview and cleans up after a successful sync.
`python3 tests/resume.py` and `python3 tests/recovery.py` exercise interrupted transfers; add `--smb PATH`
to run in a disposable child of a share. `python3 tests/incremental.py`
checks the packaged app across launches with an isolated configuration.
The app itself requires
neither Python nor the Blood compiler. The bundle is not notarized.
