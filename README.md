# Files & Backups

A free iPhone, iPad and Mac app for the files on your own drives: browse them, move files to and from them, back up
your folders and get files back. It connects straight to storage you already have. There is no account, no
subscription and no cloud service in between.

![Backups on a Mac](docs/screenshots/1.1/mac-backups.png)

<p>
  <img src="docs/screenshots/1.1/iphone-files.png" width="190" alt="A folder on iPhone">
  <img src="docs/screenshots/1.1/iphone-backups.png" width="190" alt="Backups on iPhone">
  <img src="docs/screenshots/1.1/iphone-restore.png" width="190" alt="Choosing files to restore from an earlier day">
  <img src="docs/screenshots/1.1/iphone-transfers.png" width="190" alt="Finished downloads">
</p>

The screenshots show made-up files and backups.

## Download

- **Mac:** download `FilesBackups-<version>-mac.zip` from
  [Releases](https://github.com/ZSturman/Files-and-Backups-Public/releases/latest), unzip it, and move **FilesBackups** to
  Applications. It is signed and notarized by Apple. Or use Homebrew:
  `brew trust --tap zsturman/tap && brew install --cask zsturman/tap/files-and-backups`
- **iPhone and iPad:** see the [project page](https://zacharysturman.com/projects/files-backups) for App Store
  availability. You can also build it yourself (below).

**Requires** macOS 14, iOS 17 or iPadOS 17, or later. Background transfers need iOS or iPadOS 26.

## Start in a minute

1. Open the app. In **Files** choose **Add a Location**.
2. Pick **Folder or USB Drive on This Device** (on a Mac, **Folder or Disk on This Mac**). No server is needed.
3. Choose **Test Connection**, then **Save**. Open the location to browse it, or choose **+** to upload.

## What it connects to

| Location | Browse, download, upload, rename | Resume an interrupted upload | Deleting |
| --- | --- | --- | --- |
| Folder, external disk or USB drive | Yes | Yes | Permanent |
| SMB share (Windows, Mac, NAS, Raspberry Pi) | Yes | Yes | Permanent |
| SFTP, with a remembered host key | Yes | Yes | Permanent |
| WebDAV over HTTPS | Yes | Starts that file again | Permanent |
| [Home Services](https://github.com/ZSturman/Home-Services-Public) (optional server) | Yes | Yes | 7-day Trash |

- **Nothing is overwritten.** A file with the same name is kept as `Name (2)`. Uploads use a temporary name until they
  have been checked.
- **Uploads are checked.** The size always; by default the file is also read back and its SHA-256 compared.
- **Transfers survive interruptions.** The queue is saved, so it continues after a lost connection or a restart.
- **Passwords stay in the Keychain** and go only to their own server.

## Backups

**Backups** shows every backup in one place: when it last worked, when it runs next, and what to do if it did not.
**Restore Files** brings back a file as it was on an earlier day, as a copy. **Storage & Protection** shows what has no second copy.

- **iPhone and iPad:** **Back Up This iPhone** copies new photos, videos and folders you choose to a location when you
  open the app. It is a copy, not a full device backup: messages, app data and settings need iCloud Backup or a
  Finder backup.
- **Mac:** choose **New Backup**, the folders, a place and a time. The separate [backup helper](docs/MAC_COMPANION.md), installed
  once, makes encrypted, versioned backups with [restic](https://restic.net), also while the app is closed.

Copying files to one disk is not a backup by itself. Keep a second copy on another disk or in another place.

## Help

- [Setup and troubleshooting](docs/HELP.md)
- [Known limits](docs/HELP.md#known-limits)
- [Privacy policy](https://zacharysturman.com/files-backups/privacy)
- [Release notes](CHANGELOG.md)
- Found a problem? [Open an issue](https://github.com/ZSturman/Files-and-Backups-Public/issues). Leave out addresses,
  passwords and file names.

## Build from source

Needs Xcode 27 and [XcodeGen](https://github.com/yonaskolb/XcodeGen).

```sh
xcodegen generate
open FilesBackups.xcodeproj      # choose your own team under Signing & Capabilities
cd Packages/FileCore && swift test
```

Tests against real servers are skipped unless their Docker fixtures run (`scripts/smb-fixture.sh start`, likewise
`sftp` and `webdav`; `env` prints the settings). `project.yml` is the project's source. A build with your own team needs
your own bundle and App Group identifiers there.

## License

[MIT](LICENSE). Bundled libraries keep their own licenses, listed in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) and
in the app. AMSMB2 and libsmb2 are LGPL-2.1; their modified source is in [Packages/Vendor](Packages/Vendor/README.md).
