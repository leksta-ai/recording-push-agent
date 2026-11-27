# Install

Works the same for Asterisk and FreeSWITCH. You need root (sudo) on the PBX once.

Default recordings folders:

- Asterisk: `/var/spool/asterisk/monitor`
- FreeSWITCH: `/var/lib/freeswitch/recordings`

Set the right one in `/etc/leksta/recording-push.env` (`RECORDINGS_DIR=`).

## 1. Download

From the Leksta console (the agent URL is shown there):

```bash
curl -fsSLO <agent URL shown in the Leksta console>
```

Or from the GitHub release: download `leksta-recording-push.sh` and `SHA256SUMS`.

## 2. Verify

Console download, with the SHA-256 shown in the console:

```bash
echo "<sha256 shown in the console>  leksta-recording-push.sh" | sha256sum -c -
gh attestation verify leksta-recording-push.sh -R leksta-ai/recording-push-agent
```

Release download:

```bash
sha256sum -c SHA256SUMS
gh attestation verify leksta-recording-push.sh -R leksta-ai/recording-push-agent
```

## 3. Review

The script is plain bash. Read it before you run it.

## 4. Install

```bash
sudo bash leksta-recording-push.sh install
```

This creates the user `leksta-push`, writes the config template
`/etc/leksta/recording-push.env`, and starts the systemd timer (every 30 seconds). After install, the
service runs as `leksta-push`, not as root.

Edit `/etc/leksta/recording-push.env` (owner `root`, group `leksta-push`, mode `0640`):
set `LEKSTA_URL`, `LEKSTA_TOKEN` and `RECORDINGS_DIR`. Then run the install command again
so the service sandbox picks up the recordings folder. The same applies after you
change `RECORDINGS_DIR` or `DELETE_AFTER_UPLOAD` later.

If the PBX has no systemd, install writes the file `/etc/cron.d/leksta-recording-push`, which runs the agent every
minute as `leksta-push`.

Private CA or mutual TLS (optional): set `CA_FILE`, `CLIENT_CERT` and `CLIENT_KEY` in the
env file. Install makes those files readable by the group `leksta-push` only, and leaves
a file that is already world-readable unchanged.

## 5. Test

```bash
sudo -u leksta-push leksta-recording-push test
sudo -u leksta-push leksta-recording-push status
```

## Upgrade

Download the new version, verify it, and run `sudo bash leksta-recording-push.sh install`
again. An old install that ran as root is migrated to the unprivileged user: state is
moved and the token is kept. Check the installed version with
`leksta-recording-push version`.

## Uninstall

```bash
sudo systemctl disable --now leksta-recording-push.timer   # skip on a host without systemd
sudo rm -f /etc/systemd/system/leksta-recording-push.* /etc/cron.d/leksta-recording-push /usr/local/bin/leksta-recording-push
sudo systemctl daemon-reload
sudo rm -rf /etc/leksta/recording-push.env /var/lib/leksta-push /var/lib/leksta-recording-push
sudo userdel leksta-push
```

Check the paths with `leksta-recording-push status` before you delete them.
