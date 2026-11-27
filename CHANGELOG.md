# Changelog

## 2026.11.27

- The service runs as the unprivileged system user `leksta-push` with read-only access
  to the recordings folder through a group.
- systemd hardening (no new privileges, strict file system protection, empty
  capability set, read-only recordings path).
- New `version` subcommand.
- `run` refuses to start as root.
- `install` migrates the state and keeps the token of an older root install.
