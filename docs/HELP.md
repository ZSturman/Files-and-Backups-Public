# Setup and troubleshooting

## Connect to a shared drive (SMB)

1. On the computer or NAS, turn on file sharing. On a Mac: System Settings › General › Sharing › File Sharing.
2. In **Files** choose **Add a Location › On This Network**, or **Shared Drive (SMB)** and enter the address.
3. Enter the account of that computer, choose the share, then **Test Connection** and **Save**.

SFTP needs an SSH account. The app remembers the server's host key the first time and refuses to connect if it changes.
WebDAV must use HTTPS. Away from home you need a private network such as Tailscale, or a VPN; do not open SMB to the
internet.

## Problems

| What you see | What to do |
| --- | --- |
| Can't reach the server | Check it is awake and on the same network. On iPhone and iPad allow Settings › Privacy & Security › Local Network › Files & Backups. |
| Sign-in failed | Edit the location and enter the password again. Transfers that were waiting can then be retried. |
| The host key changed | The server was reinstalled, or it is a different machine. Remove the location and add it again only if you know why it changed. |
| Not enough space | Free space on the destination, then choose Retry. Nothing partly written replaces a file. |
| A transfer paused | Open the app. iOS can stop background work, for example in Low Power Mode. |
| A backup says Overdue or Needs attention | Open it: the first lines say what happened and what to do. **Back Up Now** tries again. |
| A backup is waiting | It starts by itself when the network, the drive or another backup allows it. Backups wait while a Mac uses a hotspot. |
| A Mac backup can't read a folder | System Settings › Privacy & Security › Files and Folders (or Full Disk Access) › Files & Backups Helper. |
| A USB drive is missing | Connect it again and open the location. The app never writes to a different folder instead. |
| The Mac asks about the Keychain | Files & Backups reads the password it saved for your location. Allow it if you started the app. |

## Known limits

- A folder shared from Files on iPhone or iPad works while that app or drive is available.
- WebDAV restarts an interrupted upload from the beginning; other locations continue it.
- SMB, SFTP, WebDAV and folders have no Trash. The app asks before it deletes.
- Phone Backup runs when you open the app, at most once a day. It never removes copies.
- Before iOS 26, transfers pause when you leave the app.
- Tested servers: Samba, OpenSSH and Apache WebDAV. Windows file sharing and NAS models have not been tested one by one.
