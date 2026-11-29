#!/usr/bin/env bash
# IRNoti mail server backup and restore.
#
#   sudo ./backup.sh run     --dest backup@host:/backups/mail   # one snapshot now
#   sudo ./backup.sh install --dest backup@host:/backups/mail [--at 03:30] [--keep 14] [--ssh-key /root/.ssh/mail_backup]
#   sudo ./backup.sh list    --dest backup@host:/backups/mail
#   sudo ./backup.sh restore --dest backup@host:/backups/mail --snapshot 2026-11-29_0330 --yes
#
# Each run makes a dated snapshot folder under --dest; unchanged files are hard links to the previous snapshot, so a daily snapshot only
# costs the new mail. --dest is "user@host:/path" (rsync over SSH, key login) or a local directory (e.g. a mounted disk).
# What is saved: mail (/var/vmail), accounts and aliases, Postfix/Dovecot/Rspamd configuration, DKIM keys (losing them means changing
# the DNS record of every domain), the agent's token file and the Let's Encrypt certificates.
set -Eeuo pipefail

# BACKUP_ROOT is for tests only: it makes every saved path relative to another directory instead of /.
ROOT="${IRNOTI_BACKUP_ROOT:-}"
PATHS=(/var/vmail /etc/dovecot /etc/postfix /etc/rspamd/local.d /etc/rspamd/override.d /var/lib/rspamd/dkim /etc/irnoti-mail /etc/letsencrypt)
SERVICES=(postfix dovecot rspamd irnoti-mail-agent)

say()  { printf '==> %s\n' "$*"; }
die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
usage() { sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'; }

CMD="${1:-}"; [[ -n "$CMD" ]] && shift || true
DEST=""; KEEP=14; AT="03:30"; SSH_KEY=""; SNAPSHOT=""; YES=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dest) DEST="${2:-}"; shift 2 ;;
    --keep) KEEP="${2:-}"; shift 2 ;;
    --at) AT="${2:-}"; shift 2 ;;
    --ssh-key) SSH_KEY="${2:-}"; shift 2 ;;
    --snapshot) SNAPSHOT="${2:-}"; shift 2 ;;
    --yes) YES=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown option: $1 (use --help)" ;;
  esac
done
case "$CMD" in run|install|list|restore) ;; -h|--help|"") usage; exit 0 ;; *) die "unknown command: $CMD (run | install | list | restore)" ;; esac
[[ $EUID -eq 0 || -n "$ROOT" ]] || die "run as root (sudo)"
[[ -n "$DEST" ]] || die "--dest is required"
[[ "$KEEP" =~ ^[0-9]{1,3}$ && "$KEEP" -ge 1 ]] || die "--keep must be a number of snapshots (1-999)"
[[ "$AT" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]] || die "--at must look like 03:30"
[[ -z "$SNAPSHOT" || "$SNAPSHOT" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{4}$ ]] || die "--snapshot looks like 2026-11-29_0330 (see: list)"
command -v rsync >/dev/null || die "rsync is not installed (apt-get install rsync)"

REMOTE=""; DEST_HOST=""; DEST_DIR="$DEST"
if [[ "$DEST" == *:* && "$DEST" != /* ]]; then
  REMOTE=1; DEST_HOST="${DEST%%:*}"; DEST_DIR="${DEST#*:}"
  [[ "$DEST_DIR" == /* ]] || die "the remote path must be absolute: user@host:/backups/mail"
  [[ "$DEST_HOST" =~ ^[A-Za-z0-9._@-]+$ ]] || die "bad remote host in --dest"
fi
[[ "$DEST_DIR" =~ ^[A-Za-z0-9._/@+-]+$ ]] || die "--dest may contain only letters, digits and . _ / @ + -"

SSH_CMD="ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=15"
[[ -n "$SSH_KEY" ]] && SSH_CMD="$SSH_CMD -i $SSH_KEY"
# run a command on the destination side (an ssh call for a remote dest, a plain call for a local one)
on_dest() { if [[ -n "$REMOTE" ]]; then $SSH_CMD "$DEST_HOST" "$@"; else bash -c "$*"; fi; }
rsync_to() { if [[ -n "$REMOTE" ]]; then rsync -aHAX --numeric-ids -e "$SSH_CMD" "$@"; else rsync -aHAX --numeric-ids "$@"; fi; }
target() { if [[ -n "$REMOTE" ]]; then echo "$DEST_HOST:$1"; else echo "$1"; fi; }

snapshots() { on_dest "ls -1 '$DEST_DIR' 2>/dev/null | grep -E '^[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{4}\$' | sort"; }

do_run() {
  local name tmp prev
  name="${IRNOTI_BACKUP_NAME:-$(date +%Y-%m-%d_%H%M)}"; tmp=".incomplete-$name"
  say "Snapshot $name -> $DEST"
  on_dest "mkdir -p '$DEST_DIR'"
  prev="$(snapshots | tail -1 || true)"
  # Saved under their full path inside the snapshot, so a restore is a plain copy back.
  for p in "${PATHS[@]}"; do
    [[ -e "$ROOT$p" ]] || { say "skip $p (not present)"; continue; }
    on_dest "mkdir -p '$DEST_DIR/$tmp$(dirname "$p")'"
    # --link-dest is read relative to the folder being written into, so it points at the same folder inside the previous snapshot
    local linkopt=(); [[ -n "$prev" ]] && linkopt=(--link-dest="$DEST_DIR/$prev$(dirname "$p")/")
    rsync_to --delete "${linkopt[@]}" "$ROOT$p" "$(target "$DEST_DIR/$tmp$(dirname "$p")/")"
  done
  # The folder gets its real name only when everything was copied, so a cut-off run is never mistaken for a snapshot.
  on_dest "mv '$DEST_DIR/$tmp' '$DEST_DIR/$name'"
  local all n
  mapfile -t all < <(snapshots)
  n=$(( ${#all[@]} - KEEP ))
  for ((i = 0; i < n; i++)); do say "Removing old snapshot ${all[i]}"; on_dest "rm -rf '$DEST_DIR/${all[i]}'"; done
  on_dest "rm -rf '$DEST_DIR'/.incomplete-* 2>/dev/null; true"
  say "Done: $name ($(( ${#all[@]} - (n > 0 ? n : 0) )) snapshots kept)"
}

do_install() {
  local self; self="$(readlink -f "$0")"
  local key=""; [[ -n "$SSH_KEY" ]] && key=" --ssh-key $SSH_KEY"
  cat >/etc/systemd/system/irnoti-mail-backup.service <<EOF
[Unit]
Description=IRNoti mail server backup
After=network-online.target

[Service]
Type=oneshot
ExecStart=$self run --dest $DEST --keep $KEEP$key
Nice=10
IOSchedulingClass=idle
EOF
  cat >/etc/systemd/system/irnoti-mail-backup.timer <<EOF
[Unit]
Description=Daily IRNoti mail server backup

[Timer]
OnCalendar=*-*-* $AT:00
Persistent=true
RandomizedDelaySec=300

[Install]
WantedBy=timers.target
EOF
  systemctl daemon-reload
  systemctl enable --now irnoti-mail-backup.timer
  say "Installed: a snapshot every day at $AT (keeps $KEEP). Run one now: sudo systemctl start irnoti-mail-backup.service ; log: journalctl -u irnoti-mail-backup"
}

do_restore() {
  [[ -n "$SNAPSHOT" ]] || die "--snapshot is required (see: list)"
  snapshots | grep -qx "$SNAPSHOT" || die "snapshot $SNAPSHOT not found in $DEST"
  [[ $YES -eq 1 ]] || die "restore overwrites the mail server's data with snapshot $SNAPSHOT; add --yes to continue"
  say "Stopping services"
  [[ -n "$ROOT" ]] || systemctl stop "${SERVICES[@]}" 2>/dev/null || true
  for p in "${PATHS[@]}"; do
    on_dest "test -e '$DEST_DIR/$SNAPSHOT$p'" || { say "skip $p (not in the snapshot)"; continue; }
    mkdir -p "$ROOT$(dirname "$p")"
    say "Restoring $p"
    if [[ -n "$REMOTE" ]]; then rsync -aHAX --numeric-ids --delete -e "$SSH_CMD" "$DEST_HOST:$DEST_DIR/$SNAPSHOT$p" "$ROOT$(dirname "$p")/"
    else rsync -aHAX --numeric-ids --delete "$DEST_DIR/$SNAPSHOT$p" "$ROOT$(dirname "$p")/"; fi
  done
  if [[ -z "$ROOT" ]]; then
    for f in domains mailboxes aliases senders; do [[ -f /etc/postfix/vmail/$f ]] && postmap "hash:/etc/postfix/vmail/$f"; done
    systemctl start "${SERVICES[@]}"
  fi
  say "Restored snapshot $SNAPSHOT. Check: sudo ./selftest.py"
}

case "$CMD" in
  run) do_run ;;
  install) do_install ;;
  list) snapshots ;;
  restore) do_restore ;;
esac
