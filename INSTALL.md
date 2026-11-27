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
`/etc/leksta/recording-push.env`, and starts the systemd timer. After install, the
service runs as `leksta-push`, not as root.

Edit `/etc/leksta/recording-push.env`: set the agent URL, the push token and
`RECORDINGS_DIR`.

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
sudo systemctl disable --now leksta-recording-push.timer
sudo rm -f /etc/systemd/system/leksta-recording-push.* /usr/local/bin/leksta-recording-push
sudo systemctl daemon-reload
sudo rm -rf /etc/leksta/recording-push.env /var/lib/leksta-push /var/lib/leksta-recording-push
sudo userdel leksta-push
```

Check the paths with `leksta-recording-push status` before you delete them.
