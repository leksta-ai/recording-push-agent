#!/usr/bin/env bash
# leksta-recording-push: pushes finished call recordings from a PBX folder to Leksta over HTTPS.
# Subcommands: run | install | test | status | version | help
# Needs: bash, curl, find, sha256sum or shasum, flock (optional). Works on Debian/Ubuntu/RHEL/Astra.
set -u
set -o pipefail

AGENT_VERSION="2026.11.27"
ENV_FILE="${LEKSTA_ENV_FILE:-/etc/leksta/recording-push.env}"
BIN_PATH="${LEKSTA_BIN_PATH:-/usr/local/bin/leksta-recording-push}"
UNIT_DIR="${LEKSTA_UNIT_DIR:-/etc/systemd/system}"
SVC_USER="leksta-push"
STATE_DIR_DEFAULT="/var/lib/leksta-push"
OLD_STATE_DIR="/var/lib/leksta-recording-push"
CRON_DIR="${LEKSTA_CRON_DIR:-/etc/cron.d}"
CRON_FILE_NAME="leksta-recording-push"
# written by install (root) next to the env file, NOT in the service-owned state dir: the settings the unit was generated for
INSTALL_STAMP="${LEKSTA_INSTALL_STAMP:-$(dirname "$ENV_FILE")/recording-push.installed}"

log() { printf '%s leksta-recording-push: %s\n' "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$*"; }
err() { log "ERROR: $*" >&2; }

load_config() {
  if [ ! -r "$ENV_FILE" ]; then
    err "config $ENV_FILE not readable (run: leksta-recording-push install)"
    return 1
  fi
  set -a
  # shellcheck disable=SC1090
  . "$ENV_FILE"
  set +a
  export -n LEKSTA_TOKEN 2>/dev/null || true
  LEKSTA_URL="${LEKSTA_URL:-}"
  LEKSTA_TOKEN="${LEKSTA_TOKEN:-}"
  RECORDINGS_DIR="${RECORDINGS_DIR:-/var/spool/asterisk/monitor}"
  MIN_AGE_SEC="${MIN_AGE_SEC:-60}"
  STATE_DIR="${STATE_DIR:-$STATE_DIR_DEFAULT}"
  DELETE_AFTER_UPLOAD="${DELETE_AFTER_UPLOAD:-false}"
  PATTERN="${PATTERN:-*.wav *.mp3 *.ogg *.opus *.m4a *.gsm}"
  CA_FILE="${CA_FILE:-}"
  CLIENT_CERT="${CLIENT_CERT:-}"
  CLIENT_KEY="${CLIENT_KEY:-}"
  MAX_RETRIES="${MAX_RETRIES:-4}"
  case "$LEKSTA_URL" in
    https://*|http://*) ;;
    *) err "LEKSTA_URL must start with https:// (or http:// for an on-prem LAN)"; return 1 ;;
  esac
  case "$LEKSTA_TOKEN" in
    ""|CHANGE_ME*) err "LEKSTA_TOKEN is not set in $ENV_FILE"; return 1 ;;
  esac
  case "$MIN_AGE_SEC" in ''|*[!0-9]*) err "MIN_AGE_SEC must be a number"; return 1 ;; esac
  return 0
}

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum -- "$1" | cut -d' ' -f1
  else
    shasum -a 256 -- "$1" | cut -d' ' -f1
  fi
}

mtime_of() { stat -c %Y -- "$1" 2>/dev/null || stat -f %m -- "$1"; }
size_of() { stat -c %s -- "$1" 2>/dev/null || stat -f %z -- "$1"; }

# curl options shared by every request. The token goes through a config on stdin, never argv.
curl_common() {
  CURL_ARGS=(--silent --show-error --tlsv1.2 --connect-timeout 15 --max-time 600)
  case "$LEKSTA_URL" in https://*) CURL_ARGS+=(--proto '=https') ;; *) CURL_ARGS+=(--proto '=http,https') ;; esac
  [ -n "$CA_FILE" ] && CURL_ARGS+=(--cacert "$CA_FILE")
  if [ -n "$CLIENT_CERT" ]; then
    CURL_ARGS+=(--cert "$CLIENT_CERT")
    [ -n "$CLIENT_KEY" ] && CURL_ARGS+=(--key "$CLIENT_KEY")
  fi
  return 0
}

# post_file <path> <sha> -> sets HTTP_CODE; body in BODY_FILE, curl errors in ERR_FILE
post_file() {
  local f="$1" sha="$2" base
  base="$(basename -- "$f")"
  base="${base//\"/_}"
  curl_common
  HTTP_CODE="$(printf 'header = "Authorization: Bearer %s"\n' "$LEKSTA_TOKEN" |
    curl -K - "${CURL_ARGS[@]}" -o "$BODY_FILE" -w '%{http_code}' \
      -H "X-Content-SHA256: $sha" \
      --form-string "original_path=$base" \
      -F "file=@\"$f\";filename=\"$base\"" \
      "$LEKSTA_URL" 2>"$ERR_FILE")" || HTTP_CODE="000"
}

# Server-side upload limit (PushIngestService.MAX_BYTES); a larger file can never be accepted.
MAX_UPLOAD_BYTES=209715200

state_add() { printf '%s\n' "$1" >>"$STATE_DIR/uploaded.state"; }

# Uploads one file with retry/backoff. Returns 0 ok, 1 permanent skip, 2 auth stop, 3 transient failure.
upload_one() {
  local f="$1" key="$2" sha attempt=1 delay=2
  sha="$(sha256_of "$f")" || { err "cannot hash $f"; return 3; }
  while :; do
    post_file "$f" "$sha"
    case "$HTTP_CODE" in
      201|200)
        state_add "$key"
        log "uploaded ($HTTP_CODE) $f sha256=${sha:0:12}"
        if [ "$DELETE_AFTER_UPLOAD" = "true" ] && [ -f "$f" ]; then
          rm -f -- "${f:?}" ||
            err "cannot delete $f after upload; $RECORDINGS_DIR must be writable for $SVC_USER (then: sudo $BIN_PATH install)"
        fi
        return 0 ;;
      401|402|403)
        err "server refused the token, source or licence ($HTTP_CODE: $(head -c 200 "$BODY_FILE" | tr -d '\n')); recordings are kept, nothing deleted"
        return 2 ;;
      413)
        # Above the server limit: permanent. Below it: a proxy limit (nginx client_max_body_size) is too low; keep the
        # file and retry on a later pass, never mark it skipped.
        if [ "$(size_of "$f")" -gt "$MAX_UPLOAD_BYTES" ]; then
          err "file too large for the server limit ($HTTP_CODE) $f; marked as skipped"
          state_add "$key"
          return 1
        fi
        err "http 413 for $f although it is within $MAX_UPLOAD_BYTES bytes: the proxy body limit is too low; file kept, will retry next pass"
        return 3 ;;
      415)
        err "permanent rejection $HTTP_CODE for $f ($(head -c 200 "$BODY_FILE" | tr -d '\n')); marked as skipped"
        state_add "$key"
        return 1 ;;
      422)
        err "sha256 mismatch for $f, will retry next pass"
        return 3 ;;
    esac
    if [ "$attempt" -ge "$MAX_RETRIES" ]; then
      err "giving up for now on $f (http=$HTTP_CODE $(head -c 200 "$ERR_FILE" | tr -d '\n')); will retry next pass"
      return 3
    fi
    log "attempt $attempt failed (http=$HTTP_CODE) for $f, retry in ${delay}s"
    sleep "$delay"
    attempt=$((attempt + 1)); delay=$((delay * 2))
  done
}

# scan_files <find name args...>: one record per recording, "size|mtime|path" NUL-terminated, sorted by path.
# GNU find reports size and mtime itself (no process per file); other finds fall back to stat per file.
scan_files() {
  local f
  if find /dev/null -printf '' >/dev/null 2>&1; then
    find "$RECORDINGS_DIR" -type f \( -name '.leksta-never-match' "$@" \) -printf '%s|%T@|%p\0' | sort -z -t '|' -k3
  else
    find "$RECORDINGS_DIR" -type f \( -name '.leksta-never-match' "$@" \) -print0 | sort -z |
      while IFS= read -r -d '' f; do
        printf '%s|%s|%s\0' "$(size_of "$f")" "$(mtime_of "$f")" "$f"
      done
  fi
}

cleanup_tmp() {
  [ -n "${BODY_FILE:-}" ] && rm -f -- "${BODY_FILE:?}"
  [ -n "${ERR_FILE:-}" ] && rm -f -- "${ERR_FILE:?}"
  [ -n "${KEYS_FILE:-}" ] && rm -f -- "${KEYS_FILE:?}"
  [ -n "${PENDING_FILE:-}" ] && rm -f -- "${PENDING_FILE:?}"
  [ -n "${LOCK_DIR:-}" ] && rmdir "${LOCK_DIR:?}" 2>/dev/null
  return 0
}

# check_install_drift: the systemd unit is generated by install; warn when RECORDINGS_DIR or DELETE_AFTER_UPLOAD changed since.
check_install_drift() {
  local stamp="$INSTALL_STAMP" srec sdel
  [ -f "$stamp" ] && [ -r "$stamp" ] || return 0
  srec="$(sed -n 's/^RECORDINGS_DIR=//p' "$stamp" | head -n 1)"
  sdel="$(sed -n 's/^DELETE_AFTER_UPLOAD=//p' "$stamp" | head -n 1)"
  if [ "$srec" != "$RECORDINGS_DIR" ] || [ "$sdel" != "$DELETE_AFTER_UPLOAD" ]; then
    log "WARNING: RECORDINGS_DIR/DELETE_AFTER_UPLOAD in $ENV_FILE differ from the values install used" \
      "(installed: dir=$srec delete=$sdel; now: dir=$RECORDINGS_DIR delete=$DELETE_AFTER_UPLOAD)." \
      "The service sandbox still has the old paths. Fix: sudo $BIN_PATH install"
  fi
}

cmd_run() {
  if [ "$(id -u)" -eq 0 ]; then
    if [ "${LEKSTA_ALLOW_ROOT:-}" = "1" ]; then
      log "WARNING: running as root (LEKSTA_ALLOW_ROOT=1); the agent is meant to run as $SVC_USER"
    else
      err "refusing to run as root; run as $SVC_USER (systemd unit does) or set LEKSTA_ALLOW_ROOT=1"
      return 1
    fi
  fi
  load_config || return 1
  mkdir -p "$STATE_DIR" || { err "cannot create $STATE_DIR"; return 1; }
  check_install_drift
  [ -d "$RECORDINGS_DIR" ] || { err "RECORDINGS_DIR $RECORDINGS_DIR does not exist"; return 1; }
  trap cleanup_tmp EXIT
  if command -v flock >/dev/null 2>&1; then
    exec 9>"$STATE_DIR/run.lock"
    flock -n 9 || { log "previous pass still running, skipping"; return 0; }
  else
    if mkdir "$STATE_DIR/run.lock.d" 2>/dev/null; then
      LOCK_DIR="$STATE_DIR/run.lock.d"
    else
      log "previous pass still running, skipping"; return 0
    fi
  fi
  BODY_FILE="$(mktemp)"; ERR_FILE="$(mktemp)"

  local now f key mt size up=0 skipped=0 young=0 fail=0 rc total=0 pending
  local names=() pat
  now="$(date +%s)"
  # split PATTERN with globbing off: an unquoted $PATTERN would expand "*.wav" against the current directory
  set -f
  # shellcheck disable=SC2086
  for pat in $PATTERN; do names+=(-o -name "$pat"); done
  set +f
  # The uploaded-state is read once per pass: candidate keys go to one file, one grep -v against the state file
  # leaves the pending ones (O(n), not one grep per recording).
  : >>"$STATE_DIR/uploaded.state"
  KEYS_FILE="$(mktemp)"; PENDING_FILE="$(mktemp)"
  while IFS='|' read -r -d '' size mt f; do
    case "$f" in *$'\n'*) log "skipping a file name with a line break: ignored"; continue ;; esac
    mt="${mt%%.*}"
    if [ $((now - mt)) -lt "$MIN_AGE_SEC" ]; then young=$((young + 1)); continue; fi
    total=$((total + 1))
    printf '%s|%s|%s\n' "$f" "$size" "$mt" >>"$KEYS_FILE"
  done < <(scan_files "${names[@]}")
  grep -Fvx -f "$STATE_DIR/uploaded.state" "$KEYS_FILE" >"$PENDING_FILE"
  pending="$(wc -l <"$PENDING_FILE" | tr -d ' ')"
  skipped=$((total - pending))
  while IFS= read -r key; do
    f="${key%|*}"; f="${f%|*}"
    [ -f "$f" ] || continue
    upload_one "$f" "$key"; rc=$?
    case "$rc" in
      0) up=$((up + 1)) ;;
      2) log "pass aborted: uploaded=$up already_done=$skipped too_young=$young"; return 1 ;;
      *) fail=$((fail + 1)) ;;
    esac
  done <"$PENDING_FILE"
  log "pass done: uploaded=$up already_done=$skipped too_young=$young failed=$fail"
  [ "$fail" -eq 0 ]
}

cmd_test() {
  load_config || return 1
  BODY_FILE="$(mktemp)"; ERR_FILE="$(mktemp)"
  trap cleanup_tmp EXIT
  curl_common
  local code
  code="$(printf 'header = "Authorization: Bearer %s"\n' "$LEKSTA_TOKEN" |
    curl -K - "${CURL_ARGS[@]}" -o "$BODY_FILE" -w '%{http_code}' \
      -H "X-Content-SHA256: 0000000000000000000000000000000000000000000000000000000000000000" \
      --form-string "original_path=leksta-connectivity-test" "$LEKSTA_URL" 2>"$ERR_FILE")" || code="000"
  case "$code" in
    000) echo "FAIL: cannot reach $LEKSTA_URL ($(head -c 300 "$ERR_FILE" | tr -d '\n'))"
         echo "Check: DNS, outbound 443, CA_FILE for a private CA, proxy settings."; return 1 ;;
    401) echo "FAIL: server reachable, but the token is invalid or revoked (401)."; return 1 ;;
    403) echo "FAIL: server reachable, request refused (403): $(head -c 200 "$BODY_FILE" | tr -d '\n')"; return 1 ;;
    402) echo "FAIL: licence does not allow recording import (402)."; return 1 ;;
    2??|400|415|422) echo "OK: server reachable and token accepted (http $code, no recording was stored)."; return 0 ;;
    *) echo "FAIL: unexpected http $code: $(head -c 200 "$BODY_FILE" | tr -d '\n')"; return 1 ;;
  esac
}

cmd_status() {
  if [ ! -r "$ENV_FILE" ]; then echo "not installed (no $ENV_FILE)"; return 1; fi
  load_config >/dev/null 2>&1
  echo "version:        $AGENT_VERSION"
  echo "config:         $ENV_FILE"
  echo "url:            ${LEKSTA_URL:-unset}"
  echo "token:          $([ -n "${LEKSTA_TOKEN:-}" ] && [ "${LEKSTA_TOKEN#CHANGE_ME}" = "${LEKSTA_TOKEN}" ] && echo set || echo unset)"
  echo "recordings dir: ${RECORDINGS_DIR:-unset}"
  local sd="${STATE_DIR:-$STATE_DIR_DEFAULT}" n=0
  [ -f "$sd/uploaded.state" ] && n="$(wc -l <"$sd/uploaded.state" | tr -d ' ')"
  echo "uploaded files: $n"
  if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
    echo "timer:          $(systemctl is-active leksta-recording-push.timer 2>/dev/null)"
    echo "last result:    $(systemctl show leksta-recording-push.service -p Result --value 2>/dev/null)"
  else
    echo "timer:          systemd not available (use cron: * * * * * $BIN_PATH run)"
  fi
}

# find_recordings_group <dir>: prints the group that owns the recordings dir (empty when unknown or root).
find_recordings_group() {
  local g=""
  if [ -d "$1" ]; then
    g="$(stat -c %G -- "$1" 2>/dev/null || stat -f %Sg -- "$1" 2>/dev/null || true)"
  fi
  case "$g" in
    ""|root|UNKNOWN|wheel) g="" ;;
  esac
  if [ -z "$g" ]; then
    local cand
    for cand in asterisk freeswitch; do
      if getent group "$cand" >/dev/null 2>&1; then g="$cand"; break; fi
    done
  fi
  printf '%s' "$g"
}

# unit_path <path>: a systemd path-list item with the "-" prefix (a missing path never fails the namespace);
# quoted when it holds whitespace.
unit_path() {
  case "$1" in
    *[[:space:]]*) printf '%s' "-\"$1\"" ;;
    *) printf '%s' "-$1" ;;
  esac
}

# write_units <recordings dir> <state dir> <group or empty> <delete after upload: true|false>
write_units() {
  local rec="$1" state="$2" grp="$3" del="$4" rec_line home=yes
  rec_line="ReadOnlyPaths=$(unit_path "$rec")"
  [ "$del" = "true" ] && rec_line="ReadWritePaths=$(unit_path "$rec")"
  case "$rec$state" in /home/*|/root/*) home=read-only ;; esac
  {
    cat <<UNIT
[Unit]
Description=Leksta recording push (uploads finished call recordings over HTTPS)
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=$BIN_PATH run
User=$SVC_USER
Group=$SVC_USER
UNIT
    [ -n "$grp" ] && printf "SupplementaryGroups=%s\\n" "$grp"
    cat <<UNIT
Nice=10
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=$home
PrivateTmp=yes
PrivateDevices=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
RestrictSUIDSGID=yes
LockPersonality=yes
CapabilityBoundingSet=
$rec_line
ReadWritePaths=$(unit_path "$state")
StateDirectory=leksta-push
UNIT
  } >"$UNIT_DIR/leksta-recording-push.service"
  cat >"$UNIT_DIR/leksta-recording-push.timer" <<UNIT
[Unit]
Description=Run Leksta recording push every 30 seconds

[Timer]
OnBootSec=60
OnUnitActiveSec=30
AccuracySec=5
Unit=leksta-recording-push.service

[Install]
WantedBy=timers.target
UNIT
}

# ensure_service_user <group or empty>: idempotent system user without login shell and home.
ensure_service_user() {
  local grp="$1" nologin
  if ! id "$SVC_USER" >/dev/null 2>&1; then
    nologin="$(command -v nologin 2>/dev/null || true)"
    [ -z "$nologin" ] && for nologin in /usr/sbin/nologin /sbin/nologin /bin/false; do [ -x "$nologin" ] && break; done
    useradd --system --user-group --no-create-home --home-dir /nonexistent --shell "$nologin" "$SVC_USER" ||
      { err "cannot create user $SVC_USER"; return 1; }
    log "created system user $SVC_USER"
  fi
  if [ -n "$grp" ]; then
    usermod -aG "$grp" "$SVC_USER" || { err "cannot add $SVC_USER to group $grp"; return 1; }
    log "$SVC_USER is a member of group $grp (read access to the recordings)"
  else
    log "WARNING: no group found for the recordings dir; make it readable for $SVC_USER (chmod g+rx or setfacl)"
  fi
}

# as_svc <command...>: runs a command as the service user (runuser, else su); returns 2 when neither exists.
as_svc() {
  if command -v runuser >/dev/null 2>&1; then
    runuser -u "$SVC_USER" -- "$@"
  elif command -v su >/dev/null 2>&1; then
    su -s /bin/sh "$SVC_USER" -c 'exec "$@"' sh "$@"
  else
    return 2
  fi
}

# svc_can <test flag> <path>: 0 yes, 1 no, 2 cannot tell
svc_can() {
  as_svc test "$1" "$2" 2>/dev/null
}

mode_of() { stat -c %a -- "$1" 2>/dev/null || stat -f %Lp -- "$1"; }

# share_tls_file <label> <path>: a root-owned mTLS / private CA file must be readable by group $SVC_USER (never by others).
share_tls_file() {
  local label="$1" f="$2" mode f_in_etc
  [ -n "$f" ] || return 0
  if [ ! -e "$f" ]; then log "WARNING: $label=$f does not exist; uploads will fail until it does"; return 0; fi
  if [ -L "$f" ]; then
    log "WARNING: $label=$f is a symlink: left untouched; make its target readable for group $SVC_USER"
    return 0
  fi
  [ -f "$f" ] || { log "WARNING: $label=$f is not a regular file"; return 0; }
  mode="$(mode_of "$f")"
  case "$mode" in *[4-7]) log "$label=$f is world-readable already: unchanged"; return 0 ;; esac
  case "$f" in
    */../*|*/..) f_in_etc=0 ;;
    /etc/leksta/*) f_in_etc=1 ;;
    *) f_in_etc=0 ;;
  esac
  if [ "$f_in_etc" -eq 1 ]; then
    if chgrp "${SVC_USER:?}" "${f:?}" && chmod g+r "${f:?}"; then
      log "$label=$f: group set to $SVC_USER and group read added (mode $mode -> $(mode_of "$f"))"
    else
      log "WARNING: cannot make $label=$f readable for group $SVC_USER"
    fi
  elif command -v setfacl >/dev/null 2>&1; then
    # a file outside /etc/leksta may be shared with another daemon: add an ACL entry, never change its group
    if setfacl -m "u:${SVC_USER:?}:r" "${f:?}"; then
      log "$label=$f: ACL read access added for $SVC_USER (owner and group unchanged)"
    else
      log "WARNING: cannot add an ACL on $label=$f. Fix: setfacl -m u:$SVC_USER:r '$f'"
    fi
  else
    log "WARNING: $label=$f is outside /etc/leksta and setfacl is missing: not changed. Fix: setfacl -m u:$SVC_USER:r '$f' (or copy it to /etc/leksta)"
  fi
}

# probe_recordings <dir> <delete: true|false>: can the service user read (and when deleting, write) the recordings?
probe_recordings() {
  local rec="$1" del="$2" sample hint rc
  hint="setfacl -R -m g:<recordings group>:rX '$rec' && setfacl -R -d -m g:<recordings group>:rX '$rec'  (or: setfacl -R -m u:$SVC_USER:rX ... / chmod g+rX)"
  [ -d "$rec" ] || { log "WARNING: $rec does not exist yet (normal on a new PBX)"; return 0; }
  svc_can -r "$rec"; rc=$?
  case "$rc" in
    1) log "WARNING: $SVC_USER cannot read $rec. Fix: $hint"; return 0 ;;
    2|125|126|127) log "WARNING: runuser/su unusable (rc $rc): readability of $rec not checked"; return 0 ;;
  esac
  svc_can -x "$rec" || log "WARNING: $SVC_USER cannot enter $rec. Fix: $hint"
  sample="$(find "$rec" -maxdepth 4 -type f -print 2>/dev/null | head -n 1)"
  if [ -n "$sample" ]; then
    svc_can -r "$sample" || log "WARNING: $SVC_USER cannot read a sample recording ($sample). Fix: $hint"
  fi
  if [ "$del" = "true" ]; then
    svc_can -w "$rec" || log "WARNING: DELETE_AFTER_UPLOAD=true but $SVC_USER cannot write to $rec. Fix: setfacl -m u:$SVC_USER:rwx '$rec' (or chmod g+w)"
  fi
  return 0
}

# migrate_old_state <new state dir>: the root-era agent kept its state in $OLD_STATE_DIR; move it, never lose the
# uploaded list. Runs as root through a directory the service user owns after a first install, so it never follows a
# symlink: the merge goes to a root-created temp file that is renamed over the target.
migrate_old_state() {
  local new="$1" oldf="$OLD_STATE_DIR/uploaded.state" tmp
  [ -d "$OLD_STATE_DIR" ] && [ "$OLD_STATE_DIR" != "$new" ] || return 0
  if [ -L "$OLD_STATE_DIR" ] || [ -L "$new" ] || [ -L "$oldf" ] || [ -L "$new/uploaded.state" ]; then
    err "refusing to migrate state: a symlink is in the way ($OLD_STATE_DIR, $new or an uploaded.state); remove it and re-run install"
    return 1
  fi
  if [ -d "$new" ] && [ -n "$(find "$new" -maxdepth 1 -type l -print -quit 2>/dev/null)" ]; then
    err "refusing to migrate state: $new contains a symlink; remove it and re-run install"
    return 1
  fi
  [ ! -e "$new" ] || [ -d "$new" ] || { err "refusing to migrate state: $new is not a directory"; return 1; }
  mkdir -p "$new" || return 1
  if [ -f "$oldf" ]; then
    tmp="$(mktemp "$(dirname "$new")/.leksta-migrate.XXXXXX")" || { err "cannot create a temp file next to $new"; return 1; }
    if { cat "$oldf"; [ -f "$new/uploaded.state" ] && as_svc cat "$new/uploaded.state"; true; } | sort -u >"$tmp" &&
      chown "${SVC_USER:?}:${SVC_USER:?}" "${tmp:?}" && chmod 0640 "${tmp:?}" && mv -f "${tmp:?}" "${new:?}/uploaded.state"; then
      :
    else
      rm -f -- "${tmp:?}"
      err "cannot merge $oldf into $new"
      return 1
    fi
  fi
  rm -f "${OLD_STATE_DIR:?}/uploaded.state" "${OLD_STATE_DIR:?}/run.lock" ||
    log "WARNING: cannot remove the old state files in $OLD_STATE_DIR"
  rmdir "${OLD_STATE_DIR:?}/run.lock.d" 2>/dev/null
  rmdir "${OLD_STATE_DIR:?}" 2>/dev/null || log "WARNING: $OLD_STATE_DIR still holds files, left in place"
  log "migrated state from $OLD_STATE_DIR to $new"
}

# remove_old_root_cron: the old agent was scheduled from root's crontab (or a cron.d / crontab entry) as
# "<bin> run" for root; those lines are removed (and printed), install writes the leksta-push entry instead.
remove_old_root_cron() {
  local f tmp pat='^[^#]*leksta-recording-push[[:space:]]+run' line
  local files=("$(dirname "$CRON_DIR")/crontab")
  for f in "$CRON_DIR"/*; do
    [ -f "$f" ] && [ "$(basename "$f")" != "$CRON_FILE_NAME" ] && files+=("$f")
  done
  for f in "${files[@]}"; do
    [ -f "$f" ] && [ ! -L "$f" ] || continue
    grep -Eq "$pat" "$f" 2>/dev/null || continue
    tmp="$(mktemp)" || continue
    while IFS= read -r line || [ -n "$line" ]; do
      # a line already running as $SVC_USER (6th field) is left alone
      if printf '%s\n' "$line" | grep -Eq "$pat" && ! printf '%s\n' "$line" | awk -v u="$SVC_USER" '$6==u{f=1} END{exit !f}'; then
        log "removed old root cron line from $f: $line"
      else
        printf '%s\n' "$line" >>"$tmp"
      fi
    done <"$f"
    cat "$tmp" >"${f:?}" || log "WARNING: cannot rewrite $f; remove its leksta-recording-push line by hand"
    rm -f -- "${tmp:?}"
  done
  if command -v crontab >/dev/null 2>&1 && crontab -l -u root 2>/dev/null | grep -Eq "$pat"; then
    tmp="$(mktemp)" || return 0
    crontab -l -u root 2>/dev/null >"$tmp"
    crontab -l -u root 2>/dev/null | grep -E "$pat" | while IFS= read -r line; do
      log "removed old root cron line from root's crontab: $line"
    done
    grep -Ev "$pat" "$tmp" | crontab -u root - || log "WARNING: cannot rewrite root's crontab; remove its leksta-recording-push line by hand"
    rm -f -- "${tmp:?}"
  fi
}

write_cron() {
  mkdir -p "${CRON_DIR:?}" || return 1
  cat >"${CRON_DIR:?}/$CRON_FILE_NAME" <<CRON
# Managed by "leksta-recording-push install": uploads call recordings every minute as $SVC_USER.
SHELL=/bin/sh
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
* * * * * $SVC_USER $BIN_PATH run
CRON
  chmod 0644 "${CRON_DIR:?}/${CRON_FILE_NAME:?}"
}

# write_stamp <rec> <del>: temp file created in the root-owned stamp dir, then renamed (nothing root writes lives in a service-owned dir)
write_stamp() {
  local tmp
  tmp="$(mktemp "$(dirname "${INSTALL_STAMP:?}")/.install.XXXXXX")" || return 1
  if printf 'RECORDINGS_DIR=%s\nDELETE_AFTER_UPLOAD=%s\n' "$1" "$2" >"$tmp" &&
    chown "root:${SVC_USER:?}" "${tmp:?}" && chmod 0640 "${tmp:?}" && mv -f "${tmp:?}" "${INSTALL_STAMP:?}"; then
    return 0
  fi
  rm -f -- "${tmp:?}"
  return 1
}

# env_values: prints RECORDINGS_DIR, STATE_DIR, DELETE_AFTER_UPLOAD, CA_FILE, CLIENT_CERT, CLIENT_KEY, one per line.
# shellcheck disable=SC2016
env_values() {
  env -i STATE_DIR_DEFAULT="$STATE_DIR_DEFAULT" bash -c '
    set -a; . "$1" 2>/dev/null
    printf "%s\n" "${RECORDINGS_DIR:-/var/spool/asterisk/monitor}" "${STATE_DIR:-$STATE_DIR_DEFAULT}" \
      "${DELETE_AFTER_UPLOAD:-false}" "${CA_FILE:-}" "${CLIENT_CERT:-}" "${CLIENT_KEY:-}"' _ "$ENV_FILE"
}

cmd_install() {
  local is_root=1
  if [ "$(id -u)" -ne 0 ]; then
    [ -z "${LEKSTA_ALLOW_NONROOT:-}" ] && { err "run install as root (sudo)"; return 1; }
    is_root=0
  fi
  local self; self="$(readlink -f "$0" 2>/dev/null || echo "$0")"
  mkdir -p "$(dirname "$BIN_PATH")" "$(dirname "$ENV_FILE")" "$UNIT_DIR" || return 1
  local systemd=0
  if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then systemd=1; fi
  # an old root install is running: stop it before its state moves
  if [ "$systemd" -eq 1 ] && [ -f "$UNIT_DIR/leksta-recording-push.timer" ]; then
    systemctl stop leksta-recording-push.timer leksta-recording-push.service 2>/dev/null || true
  fi
  if [ "$self" != "$BIN_PATH" ]; then install -m 755 "$self" "$BIN_PATH" || return 1; fi
  if [ ! -e "$ENV_FILE" ]; then
    ( umask 027; cat >"$ENV_FILE" <<'ENVT'
# Leksta recording push. Owned by root, readable by the leksta-push group only (it holds the token).
LEKSTA_URL=https://CHANGE_ME/api/callcenter/ingest/recordings
LEKSTA_TOKEN=CHANGE_ME
# Asterisk: /var/spool/asterisk/monitor   FreeSWITCH: /var/lib/freeswitch/recordings
RECORDINGS_DIR=/var/spool/asterisk/monitor
MIN_AGE_SEC=60
STATE_DIR=/var/lib/leksta-push
DELETE_AFTER_UPLOAD=false
PATTERN='*.wav *.mp3 *.ogg *.opus *.m4a *.gsm'
# Private CA / mutual TLS (optional; install makes the files readable by group leksta-push)
#CA_FILE=/etc/leksta/ca.pem
#CLIENT_CERT=/etc/leksta/client.crt
#CLIENT_KEY=/etc/leksta/client.key
ENVT
    )
    log "wrote template $ENV_FILE; edit LEKSTA_URL, LEKSTA_TOKEN and RECORDINGS_DIR, then: sudo $BIN_PATH install && $BIN_PATH test"
  else
    log "kept existing $ENV_FILE"
    # an old install pinned the old state dir in the env file: point it to the new one (token untouched)
    if grep -q "^STATE_DIR=$OLD_STATE_DIR\$" "$ENV_FILE"; then
      sed -i.bak "s#^STATE_DIR=$OLD_STATE_DIR\$#STATE_DIR=$STATE_DIR_DEFAULT#" "$ENV_FILE" && rm -f "${ENV_FILE:?}.bak"
    fi
  fi
  # effective settings from the env file (defaults when a key is absent)
  local rec state del ca cert key
  { read -r rec; read -r state; read -r del; read -r ca; read -r cert; read -r key; } < <(env_values)
  local grp; grp="$(find_recordings_group "$rec")"
  if [ "$is_root" -eq 1 ]; then
    ensure_service_user "$grp" || return 1
    migrate_old_state "$state" || return 1
    install -d -o "$SVC_USER" -g "$SVC_USER" -m 0750 "$state" || return 1
    # -P: never follows a symlink (fchownat NOFOLLOW per directory fd)
    chown -R -P "${SVC_USER:?}:${SVC_USER:?}" "${state:?}" 2>/dev/null
    write_stamp "$rec" "$del" || log "WARNING: cannot write $INSTALL_STAMP (config drift will not be detected)"
    chown "root:${SVC_USER:?}" "${ENV_FILE:?}"
    chmod u=rw,g=r,o= "${ENV_FILE:?}"
    chown root:root "${BIN_PATH:?}" 2>/dev/null
    chmod 0755 "${BIN_PATH:?}"
    share_tls_file CA_FILE "$ca"
    share_tls_file CLIENT_CERT "$cert"
    share_tls_file CLIENT_KEY "$key"
  else
    log "not root (LEKSTA_ALLOW_NONROOT): user, ownership and state migration skipped"
    chmod u=rw,g=r,o= "${ENV_FILE:?}"
  fi
  [ "$del" = "true" ] && log "DELETE_AFTER_UPLOAD=true: $rec must be writable for group ${grp:-$SVC_USER}"
  write_units "$rec" "$state" "$grp" "$del"
  if [ "$systemd" -eq 1 ]; then
    systemctl daemon-reload && systemctl enable leksta-recording-push.timer &&
      systemctl restart leksta-recording-push.timer && log "timer enabled (every 30 s), runs as $SVC_USER"
  elif [ "$is_root" -eq 1 ]; then
    remove_old_root_cron
    write_cron || err "cannot write $CRON_DIR/$CRON_FILE_NAME: schedule it by hand: * * * * * $SVC_USER $BIN_PATH run"
    [ -f "$CRON_DIR/$CRON_FILE_NAME" ] && log "systemd not running: wrote $CRON_DIR/$CRON_FILE_NAME (every minute, as $SVC_USER)"
  else
    log "systemd not running: units written to $UNIT_DIR; use cron instead: * * * * * $SVC_USER $BIN_PATH run"
  fi
  [ "$is_root" -eq 1 ] && probe_recordings "$rec" "$del"
  log "the service sandbox is generated now: after editing RECORDINGS_DIR or DELETE_AFTER_UPLOAD re-run: sudo $BIN_PATH install"
  return 0
}

case "${1:-help}" in
  run) cmd_run ;;
  install) cmd_install ;;
  test) cmd_test ;;
  status) cmd_status ;;
  version|--version) echo "$AGENT_VERSION" ;;
  *) echo "usage: leksta-recording-push {run|install|test|status|version}"; [ "${1:-help}" = help ] ;;
esac
