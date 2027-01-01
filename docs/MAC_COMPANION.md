# Mac backup helper

`fbbackup-agent` makes encrypted, versioned backups of folders on your Mac with [restic](https://restic.net). It runs on
its own schedule, without the app. You build and install it once from this source (`scripts/install-mac-agent.sh`).

**With the helper installed, use the app:** Backups › **New Backup**, **Back Up Now**, **Change Time…** and **Restore Files**. The first time, the app
asks you to allow it to control backups. macOS then asks **Files & Backups Helper** for each protected folder; choose Allow.
The commands below do the same without the app.

**You need** Xcode's command-line tools and restic (`brew install restic`).

```sh
scripts/install-mac-agent.sh          # builds and installs the tool; no backup starts
A=~/Library/Application\ Support/FilesBackups/bin/fbbackup-agent

# Back up a folder to an external disk. Save the password it prints; you need it to restore.
mkdir /Volumes/BackupDisk/restic
PASSWORD="$(openssl rand -base64 24)"; echo "$PASSWORD"
printf %s "$PASSWORD" | "$A" add-local-job --id documents --name "My Documents" --source ~/Documents \
  --repository /Volumes/BackupDisk/restic --create-repository --password-stdin
"$A" run --job documents              # the first backup, now

# Or to another computer over SFTP (--mount is the disk's mount point there):
"$A" add-sftp-job --id documents --name "My Documents" --source ~/Documents \
  --sftp me@server.example:/mnt/backup/restic --mount /mnt/backup \
  --create-repository --generate-password

"$A" install-launchagent              # daily at 02:00, and later if the Mac was asleep
"$A" status
```

**Save the password.** The tool keeps it in a private file on this Mac (with `--generate-password` also in your login
Keychain). Without it nobody can restore the backup, so keep a copy in a password manager.

## Test a restore

```sh
"$A" snapshots --job documents         # shows the snapshot IDs
"$A" restore --job documents --snapshot <id> --target ~/Restores/test --verify "Some Folder"
"$A" check --job documents --read-data-subset 5%
```

A restore goes only into a new or empty folder. `--verify` compares each restored file with the one on your Mac.

## Behavior

- It checks the identity of the destination disk before and during a run. With another disk, or none, it writes nothing.
- A run that was stopped is recorded as interrupted. Backups older than 26 hours are shown as overdue.
- Every backup that is due stays queued until it has run, also when another backup, the network or the drive keeps it waiting for
  hours, and after a restart. Only one run at a time writes to a repository.
- It waits while the Mac is on a hotspot or in Low Data Mode, and runs when there is a normal network.
- It never deletes old backups by itself. `retention-preview` only shows what would go.
- macOS protects Desktop, Documents and Downloads. If those are skipped, allow the tool under System Settings › Privacy &
  Security › Full Disk Access.

To stop it: `launchctl bootout gui/$(id -u)/com.zacharysturman.filesbackups.agent`. Your backups stay where they are.
