# Leksta recording push agent

A small bash script that runs on your PBX (Asterisk or FreeSWITCH). It watches the
recordings folder and uploads new call recordings to Leksta over HTTPS, using a push
token. You get the agent URL and the token in the Leksta console.

Install steps: [INSTALL.md](INSTALL.md).

## Security model

- Outbound HTTPS only. The agent opens no inbound ports.
- The push token stays on the PBX in `/etc/leksta/recording-push.env`
  (owner `root`, group `leksta-push`, mode `0640`).
- The service runs as the unprivileged system user `leksta-push`. It reads the
  recordings folder through a group, read-only. Root is needed only once, for install.
- The script is plain bash. Read it before you install it.

### systemd hardening

The service unit sets:

- `User=leksta-push`, `Group=leksta-push`
- `SupplementaryGroups=<recordings group>`
- `NoNewPrivileges=yes`
- `ProtectSystem=strict`, `ProtectHome=yes`
- `PrivateTmp=yes`, `PrivateDevices=yes`
- `ProtectKernelTunables=yes`, `ProtectKernelModules=yes`, `ProtectControlGroups=yes`
- `RestrictSUIDSGID=yes`, `LockPersonality=yes`
- empty `CapabilityBoundingSet=`
- `ReadOnlyPaths=<recordings dir>`
- `ReadWritePaths=/var/lib/leksta-push`, `StateDirectory=leksta-push`

## What data is sent

For each new recording the agent sends one HTTPS `POST` with:

- the audio file bytes;
- the file name (base name only, no directory path) in the form field `original_path` and in the upload file name;
- the SHA-256 of the file (header `X-Content-SHA256`);
- the push token (header `Authorization: Bearer ...`).

Nothing else is sent. The agent does not read call metadata from the PBX.
Connections use TLS 1.2 or newer. An optional private CA (`CA_FILE`) and client
certificate (`CLIENT_CERT`, `CLIENT_KEY`) can be set in the env file.

## Verify a download

Every release has `SHA256SUMS` and a signed build attestation. See
[INSTALL.md](INSTALL.md) for the commands.

## Versioning

The script has a date-based `AGENT_VERSION` (for example `2026.11.27`). Each release is
a git tag `v<version>`. Changes are listed in [CHANGELOG.md](CHANGELOG.md).

The script is copied into this repository by Leksta's release process. Do not send
changes to the script here.

## Security reports

See [SECURITY.md](SECURITY.md).

## License

Apache-2.0. See [LICENSE](LICENSE).
