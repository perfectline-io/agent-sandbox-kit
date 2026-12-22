#!/bin/bash -p
# Sets up an account in which coding agents run with limits, or takes it away again. README.md has the tour.
#
#   sudo ./install.sh --dry-run          print every change and make none
#   sudo ./install.sh                    install, or bring an install up to date with its settings
#   sudo ./install.sh --config FILE      use FILE as the settings (default: /etc/agent-sandbox/sandbox.conf
#                                        when it is there, else the sandbox.conf beside this script)
#   sudo ./install.sh --remove           undo it, and only what it made (/etc/agent-sandbox/manifest)
#
# It makes: one account; files in /usr/local/lib/agent-sandbox, /etc/agent-sandbox and
# /var/lib/agent-sandbox; two commands in /usr/local/bin; four systemd units; one nftables table;
# one sudo rule; one sshd rule. It installs no packages and edits no file it didn't make.
set -euo pipefail
umask 022
export PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C
SRC=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
# shellcheck source=lib/common.sh
. "$SRC/lib/common.sh"

dry="" mode=install config=""
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) dry=1; shift ;;
    --remove) mode=remove; shift ;;
    --config) config=${2:-}; shift 2 || die "--config needs a file" 2 ;;
    -h | --help) sed -n '2,/^set /{/^#/s/^# \{0,1\}//p}' "$0"; exit 0 ;;
    *) die "unknown option $1 (-h)" 2 ;;
  esac
done
[ "$(id -u)" = 0 ] || die "run it with sudo (--dry-run too: it compares with files only root can read)"

step() { printf '== %s\n' "$*"; }
# act COMMAND...: the only way this script changes anything besides put and copy
act() {
  if [ -n "$dry" ]; then printf 'would run: %s\n' "$*"; else "$@"; fi
}
in_manifest() { [ -f "$MANIFEST" ] && awk -v k="$1" -v p="$2" '$1 == k && $2 == p { f = 1 } END { exit !f }' "$MANIFEST"; }
# note KIND PATH [EXTRA]: remember it before making it, so a half-finished install can be removed too
note() {
  [ -z "$dry" ] || return 0
  if [ -f "$MANIFEST" ] && grep -qxF "$1 $2${3:+ $3}" "$MANIFEST"; then return 0; fi
  if [ -f "$MANIFEST" ]; then awk -v k="$1" -v p="$2" '!($1 == k && $2 == p)' "$MANIFEST" > "$MANIFEST.new"; else : > "$MANIFEST.new"; fi
  echo "$1 $2${3:+ $3}" >> "$MANIFEST.new"
  chmod 600 "$MANIFEST.new"
  mv -f "$MANIFEST.new" "$MANIFEST"
}
forget() { # forget KIND PATH
  awk -v k="$1" -v p="$2" '!($1 == k && $2 == p)' "$MANIFEST" > "$MANIFEST.new"
  chmod 600 "$MANIFEST.new"
  mv -f "$MANIFEST.new" "$MANIFEST"
}
folder() { # folder PATH MODE
  if [ -d "$1" ] && [ ! -L "$1" ]; then
    # root runs a script from one of these, so nobody else may be able to swap it
    [ "$1" = "$SANDBOX_HOME" ] || only_roots "$1" || die "$1 already exists and isn't root's alone"
    return 0
  fi
  [ ! -e "$1" ] && [ ! -L "$1" ] || die "$1 is in the way"
  if [ "$1" = "$ETC" ]; then act install -d -o root -g root -m "$2" "$1"; note dir "$1"; else note dir "$1"; act install -d -o root -g root -m "$2" "$1"; fi
}
# put PATH MODE: stdin becomes the file, root-owned. Refuses to replace a file this kit didn't make.
put() {
  local path=$1 perm=$2 tmp
  if [ -e "$path" ] || [ -L "$path" ]; then in_manifest file "$path" || die "$path exists and isn't from this kit; move it away first"; fi
  tmp=$(mktemp "$work/put.XXXXXX")
  cat > "$tmp"
  if [ -f "$path" ] && cmp -s "$tmp" "$path" && [ "$(stat -c '%a %U:%G' "$path")" = "$perm root:root" ]; then
    note file "$path" "$(sha256sum < "$tmp" | cut -d' ' -f1)"
    return 0
  fi
  changed=1
  if [ -n "$dry" ]; then
    echo "would write $path (mode $perm):"
    if [ -f "$path" ]; then diff -u "$path" "$tmp" | sed -n '3,$p' || true; else sed 's/^/  | /' "$tmp"; fi
    return 0
  fi
  note file "$path" "$(sha256sum < "$tmp" | cut -d' ' -f1)"
  install -o root -g root -m "$perm" "$tmp" "$path.agent-sandbox-new"
  mv -f "$path.agent-sandbox-new" "$path"
  echo "wrote $path"
}
# copy FILE PATH MODE: a file of this repo as it is
copy() {
  [ -f "$SRC/$1" ] && [ ! -L "$SRC/$1" ] || die "$SRC/$1 is missing or a link"
  if [ -n "$dry" ] && ! cmp -s "$SRC/$1" "$2"; then
    [ ! -e "$2" ] || in_manifest file "$2" || die "$2 exists and isn't from this kit; move it away first"
    echo "would copy $1 to $2 (mode $3)"
  else put "$2" "$3" < "$SRC/$1"; fi
}
sshd_reload() {
  local made=""
  # with socket activation sshd's runtime folder is there only while someone is logged in
  if [ ! -d /run/sshd ]; then mkdir -m 755 /run/sshd; made=1; fi
  if ! sshd -t; then [ -z "$made" ] || rmdir /run/sshd; return 1; fi
  [ -z "$made" ] || rmdir /run/sshd 2>/dev/null || true
  systemctl try-reload-or-restart ssh.service || true
}

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# --- remove ------------------------------------------------------------------------------------
if [ "$mode" = remove ]; then
  if [ ! -f "$MANIFEST" ]; then echo "nothing to remove: $MANIFEST isn't there"; exit 0; fi
  made_unit() { in_manifest file "$UNIT_DIR/$1"; }
  user=$(awk '$1 == "user" { print $2 }' "$MANIFEST") uid=$(awk '$1 == "user" { print $3 }' "$MANIFEST")
  step "the sudo rule first, so nothing new starts"
  # from here on, touch a thing only when the manifest says that this kit made it
  if in_manifest file "$SUDOERS"; then act rm -f "$SUDOERS"; fi
  step "stopping the run and wiping the account"
  if [ -n "$user" ] && [ "$(id -u "$user" 2>/dev/null)" = "$uid" ]; then
    if [ -x "$LIB/run" ] && [ -f "$CONF" ]; then act "$LIB/run" clean || echo "install.sh: the wipe failed, see above; going on" >&2; fi
  fi
  for u in "$RUN_UNIT" "$CHECK_UNIT" "$SLICE"; do if made_unit "$u"; then act systemctl stop "$u" 2>/dev/null || true; fi; done
  if made_unit "$NET_UNIT"; then act systemctl disable --now "$NET_UNIT" 2>/dev/null || true; fi
  if in_manifest table agent_sandbox; then act nft delete table inet agent_sandbox 2>/dev/null || true; fi
  step "the account"
  if [ -n "$user" ] && id "$user" >/dev/null 2>&1; then
    # the same name with another number isn't the account this kit made
    [ "$(id -u "$user")" = "$uid" ] || die "$user now has uid $(id -u "$user"), not $uid as installed; remove it yourself"
    if [ -z "$dry" ]; then for p in $(pids_of "$uid"); do kill -KILL "$p" 2>/dev/null || true; done; fi
    act userdel "$user"
  fi
  step "files"
  had_sshd=""
  ! in_manifest file "$SSHD_CONF" || had_sshd=1
  while read -r kind path _; do [ "$kind" != file ] || act rm -f -- "$path"; done < "$MANIFEST"
  if in_manifest dir "$STATE"; then act rm -rf --one-file-system -- "$STATE"; fi
  cp "$MANIFEST" "$work/manifest"
  act rm -f "$MANIFEST"
  tac "$work/manifest" | while read -r kind path _; do
    if [ "$kind" = dir ] && [ -d "$path" ]; then act rmdir -- "$path" || echo "install.sh: $path holds files this kit didn't make; left there" >&2; fi
  done
  act systemctl daemon-reload
  for u in "$RUN_UNIT" "$CHECK_UNIT" "$NET_UNIT"; do
    if grep -q "^file $UNIT_DIR/$u " "$work/manifest"; then act systemctl reset-failed "$u" 2>/dev/null || true; fi
  done
  if [ -n "$had_sshd" ] && command -v sshd >/dev/null; then act sshd_reload || echo "install.sh: sshd -t reports a problem; check /etc/ssh now" >&2; fi
  if [ -n "$dry" ]; then echo "dry run: nothing was changed"; exit 0; fi
  left=$(while read -r kind path _; do case "$kind" in file | dir) [ ! -e "$path" ] || echo "$path" ;; esac; done < "$work/manifest")
  [ -z "$left" ] || { echo "install.sh: still there: $left" >&2; exit 1; }
  echo "removed. Log lines of past runs stay in the system journal."
  exit 0
fi

# --- install -----------------------------------------------------------------------------------
step "looking at this machine"
for c in systemctl nft visudo sudo setpriv flock git useradd userdel ip journalctl; do
  command -v "$c" >/dev/null || die "$c is missing (apt install nftables sudo git util-linux iproute2 passwd)"
done
version=$(systemctl --version | awk 'NR == 1 { print $2 + 0 }')
[ "$version" -ge 255 ] || die "systemd $version is too old; Ubuntu 24.04 (systemd 255) or newer"
[ -f /sys/fs/cgroup/cgroup.controllers ] || die "this machine doesn't use cgroup v2"

if [ -z "$config" ]; then if [ -f "$CONF" ]; then config=$CONF; else config=$SRC/sandbox.conf; fi; fi
load_conf "$config"
OWNER=${OWNER:-${SUDO_USER:-}}
[ -n "$OWNER" ] && [ "$OWNER" != root ] || die "set OWNER in $config: the account that may start runs"
id "$OWNER" >/dev/null 2>&1 || die "OWNER $OWNER isn't an account here"
valid_conf
changed=""
old_user=""
[ ! -f "$MANIFEST" ] || old_user=$(awk '$1 == "user" { print $2 }' "$MANIFEST")
[ -z "$old_user" ] || [ "$old_user" = "$SANDBOX_USER" ] || die "installed with SANDBOX_USER=$old_user; run --remove before changing it"
if [ -z "$old_user" ] && { getent passwd "$SANDBOX_USER" || getent group "$SANDBOX_USER"; } >/dev/null; then die "$SANDBOX_USER already exists and isn't from this kit; pick another SANDBOX_USER"; fi
case "$(systemctl show -P ActiveState "$RUN_UNIT" 2>/dev/null)" in inactive | failed | "") ;; *) die "a run is going; wait for it or stop it first" 75 ;; esac

# before anything is made, so that a clash leaves no half of an install behind
loose=$(loose_folders "$ETC" "$STATE" "$LIB" "${OTHER_FILES[@]}" | paste -sd ' ' -)
[ -z "$loose" ] || die "someone besides root can change what is in: $loose. Whoever can do that could swap the script that sudo runs; make them root's alone first"
for f in "$CONF" "$RESOLV" "${OTHER_FILES[@]}"; do
  if [ -e "$f" ] || [ -L "$f" ]; then in_manifest file "$f" || die "$f exists and isn't from this kit; move it away first"; fi
done
for f in "$ETC" "$STATE" "$LIB"; do
  if [ ! -e "$f" ] && [ ! -L "$f" ]; then continue; fi
  if [ -L "$f" ] || [ ! -d "$f" ] || ! only_roots "$f"; then die "$f already exists and isn't root's alone"; fi
done
if ! in_manifest table agent_sandbox && nft list table inet agent_sandbox >/dev/null 2>&1; then die "an nftables table inet agent_sandbox exists and isn't from this kit"; fi

step "folders and settings"
folder "$ETC" 755
sed "s/^OWNER=.*/OWNER=$OWNER/" "$config" > "$work/conf"
put "$CONF" 644 < "$work/conf"
if [ "$DNS_SERVERS" != auto ]; then put "$RESOLV" 644 < <(render_resolv)
elif in_manifest file "$RESOLV"; then
  act rm -f "$RESOLV"
  [ -n "$dry" ] || forget file "$RESOLV"
fi

step "account $SANDBOX_USER: no login, no password, no other groups"
if ! getent passwd "$SANDBOX_USER" >/dev/null; then
  act useradd --system --user-group --no-create-home --home-dir "$SANDBOX_HOME" --shell /usr/sbin/nologin --comment "agent sandbox runs" "$SANDBOX_USER"
  [ -n "$dry" ] || note user "$SANDBOX_USER" "$(id -u "$SANDBOX_USER")"
fi

step "its folders"
folder "$STATE" 755
folder "$STATE/state" 700
folder "$STATE/in" 750
folder "$SANDBOX_HOME" 700
if [ -n "$dry" ]; then
  echo "would give $STATE/in to root:$SANDBOX_USER and $SANDBOX_HOME to $SANDBOX_USER"
else
  chown "root:$SANDBOX_USER" "$STATE/in"
  chmod 750 "$STATE/in"
  chown "$SANDBOX_USER:$SANDBOX_USER" "$SANDBOX_HOME"
fi

step "programs"
folder "$LIB" 755
folder "$LIB/home" 755
copy lib/common.sh "$LIB/common.sh" 644
for f in run session net-rules probe; do copy "lib/$f" "$LIB/$f" 755; done
copy check "$LIB/check" 755
copy home/.gitconfig "$LIB/home/.gitconfig" 644
copy bin/agent-sandbox /usr/local/bin/agent-sandbox 755
copy bin/run-limited /usr/local/bin/run-limited 755

step "systemd units: the caps, the sandbox, the network rules"
put "$UNIT_DIR/$SLICE" 644 < <(render_slice)
put "$UNIT_DIR/$NET_UNIT" 644 < <(render_net_unit)
put "$UNIT_DIR/$RUN_UNIT" 644 < <(render_unit run)
put "$UNIT_DIR/$CHECK_UNIT" 644 < <(render_unit check)
if [ -n "$dry" ]; then
  echo "would load these network rules, with the account's number in place of 0:"
  render_nft 0 "$([ "$DNS_SERVERS" = auto ] && resolv_servers < /etc/resolv.conf || echo "$DNS_SERVERS")" \
    "$({ ip -4 route show table all; ip -6 route show table all; } | onlink_prefixes)" | sed 's/^/  | /'
fi
act systemctl daemon-reload
note table agent_sandbox
act systemctl enable --quiet "$NET_UNIT"
act systemctl stop "$SLICE" # an idle slice keeps its old caps until it starts again
act systemctl restart "$NET_UNIT"

if command -v sshd >/dev/null && [ -d "${SSHD_CONF%/*}" ]; then
  step "SSH refuses $SANDBOX_USER"
  changed=""
  put "$SSHD_CONF" 644 < <(render_sshd)
  if [ -z "$dry" ] && [ -n "$changed" ]; then sshd_reload || { rm -f "$SSHD_CONF"; die "sshd -t failed with $SSHD_CONF; removed that file again"; }; fi
else
  step "no SSH server here: no rule needed (run install.sh again if you add one)"
fi

step "sudo: $OWNER may run $LIB/run as root"
# a problem that another file already had is no reason to take ours back below
sudo_was_fine=""
if visudo -c >/dev/null 2>&1; then sudo_was_fine=1; else echo "note: sudo visudo -c already reports a problem in another file"; fi
render_sudoers > "$work/sudoers"
visudo -c -f "$work/sudoers" >/dev/null || die "the sudo rule doesn't parse; nothing written"
put "$SUDOERS" 440 < "$work/sudoers"
if [ -z "$dry" ] && [ -n "$sudo_was_fine" ]; then visudo -c >/dev/null || { rm -f "$SUDOERS"; die "sudo's files no longer parse; removed $SUDOERS again"; }; fi

if [ -n "$dry" ]; then echo "dry run: nothing was changed"; exit 0; fi
echo "installed. Next: sudo $LIB/check"
