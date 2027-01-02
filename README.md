# PSync 0.3.4 — development preview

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
   existing path trigger a warning. Nothing is automatically replaced or deleted.
4. **Scan for changes** compares without copying. **Sync now** on Overview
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

The Overview summary shows the latest result and its age. Choose **Details**
or **Review** for the full timestamp, duration, counts and activity.

**Scan complete** means a read-only comparison ran. **Backup complete** means
a sync ran and the active folders passed verification. **Verified** requires
SHA-256 matches for all expected files in a nonempty source. Extra files on
the destination are preserved. Check **Activity** for the latest details and
**History** for earlier per-destination results. The time shown for a run
includes scanning and verification across all folders. An offline destination
can show a previous verification time; it cannot pass a new check while offline.

Enable completion notifications under **Settings**. The Dock badge indicates
warnings. macOS notification settings can suppress alerts.

## Interrupted copies and incremental scans

Retry a stopped sync with **Sync Now**. For files of at least 1 MiB, PSync
keeps a local transfer receipt when the destination supplies stable file
identity. It compares the staged prefix byte for byte, appends only the
remaining data, and checks SHA-256 before and after publication. A changed
source starts a separate transfer. A replaced or damaged stage requires
review. Previously completed files are checked again and skipped if equal.
Some SMB servers require a second full write from staging to the final name.
If that write was interrupted, check the visible file manually. PSync will
never append to or remove it. If appropriate, move it aside and retry to
reuse the complete stage. Review leftover `.psync-*.partial` files under
Activity if the original source changed. A filename alone cannot establish
ownership, so PSync leaves these files in place.

**Settings → Use incremental scans on launch** is off by default. It allows
PSync to reuse saved checksums when paths, identities and metadata match.
The app still enumerates folders. **Unchanged** uses historical evidence and
does not advance the last verification time. An edit or storage fault that
leaves metadata unchanged can escape this check. Use **Scan for changes**
for a full read-only check at any time. The first launch after 24 hours,
a changed configuration or an invalid inventory also reads all contents.

Settings and per-process reports (including filenames) are stored under
`~/Library/Application Support/PSync`. Removing a folder does not erase old
reports. History retains the newest 2,000 destination records and a separate
last verification time for each registered source and destination identity.

## Limits

- This preview does **not** assess whether photos can be removed. Keep existing
  backups. Two folders can share a physical device. An interrupted transfer may
  leave a hidden `.psync-*.partial` file. No automatic cleanup runs.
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
`python3 tests/startup.py` opens short-lived app windows on a logged-in Mac
with a temporary home and simulated local destinations. `python3 tests/volume.py PATH`
creates a disposable directory under PATH to test copying and conflict safety.
`python3 tests/resume.py` exercises interrupted transfers; add `--smb PATH`
to run in a disposable child of a share. `python3 tests/incremental.py`
checks the packaged app across launches with an isolated configuration.
The app itself requires
neither Python nor the Blood compiler. The bundle is not notarized.
