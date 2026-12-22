#!/bin/bash
# The proof: installs the kit for real, tries to break every promise from inside a run, then switches the
# protection off and tries again. A promise passes only when the attempt fails with the protection and
# succeeds without it, so a test that can't notice a missing protection fails too.
#
# FOR A THROWAWAY MACHINE ONLY. It adds accounts, listeners, network interfaces and a setuid program,
# and reconfigures sshd. GitHub Actions runs it on a fresh runner (.github/workflows/ci.yml). On a
# virtual machine you are about to delete: sudo THROWAWAY_MACHINE=yes tests/live.sh
# shellcheck disable=SC2016,SC2001 # many scripts here are text for a run's own shell
set -uo pipefail
[ "${THROWAWAY_MACHINE:-}" = yes ] || { echo "live.sh: only on a machine you can throw away; read the top of this file" >&2; exit 2; }
[ "$(id -u)" = 0 ] || { echo "live.sh: needs root" >&2; exit 2; }
[ ! -e /etc/agent-sandbox ] || { echo "live.sh: the kit is already installed here" >&2; exit 2; }
export PATH=/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
cd /
LIB=/usr/local/lib/agent-sandbox
BOX=/var/lib/agent-sandbox/home
UNIT=agent-sandbox-run.service
OFF=/run/systemd/system/$UNIT.d/off.conf
CAPS_OFF=/run/systemd/system/agentsandbox.slice.d/off.conf
W=$(mktemp -d /opt/live-test.XXXXXX)
chmod 755 "$W"
passes=0 fails=0 LOG="" RC=0
pids=()

finish() {
  for p in "${pids[@]}"; do kill "$p" 2>/dev/null; done
  ip netns del lan 2>/dev/null
}
trap finish EXIT

section() { printf '\n--- %s\n' "$*"; }
pass() { passes=$((passes + 1)); printf 'PASS  %-17s %s\n' "$1" "$2"; }
fail() {
  fails=$((fails + 1))
  printf 'FAIL  %-17s %s\n' "$1" "$2"
  [ -z "${3:-}" ] || sed 's/^/      | /' <<< "$3"
}
# is PROMISE TEXT COMMAND...: passes when the command does
is() { local p=$1 t=$2 out; shift 2; if out=$("$@" 2>&1); then pass "$p" "$t"; else fail "$p" "$t" "$out"; fi; }
# exits PROMISE TEXT CODE COMMAND...: passes when the command ends with exactly CODE
exits() { local p=$1 t=$2 c=$3 out rc=0; shift 3; out=$("$@" 2>&1) || rc=$?; if [ "$rc" = "$c" ]; then pass "$p" "$t"; else fail "$p" "$t" "exit $rc, expected $c: $out"; fi; }
not() { ! "$@"; }
dev() { runuser -u dev -- env HOME=/home/dev USER=dev LOGNAME=dev "$@"; }
box() { dev agent-sandbox "$@"; }
begin() { box start --repo /home/dev/repo -- bash -c "$1"; }
# go SCRIPT: one whole run; what it printed is in LOG
go() {
  local out
  LOG="" RC=0
  out=$(begin "$1" 2>&1) || RC=$?
  [ "$RC" = 0 ] && box wait >/dev/null
  LOG="$out
$(box logs 2>&1)"
  box clean >/dev/null 2>&1 || fail wiped "the wipe after a test run failed" "$(box clean 2>&1)"
}
# the slice has to start again to take over other caps
reload() { systemctl daemon-reload; systemctl stop agentsandbox.slice; }
drop() { mkdir -p "${1%/*}"; printf '%s\n' "$2" > "$1"; reload; }
undrop() { rm -f "$OFF" "$CAPS_OFF"; reload; }

# attempt PROMISE TEXT COUNT SCRIPT DROP-IN SETTINGS
# The script prints REACHED for each thing it managed and DENIED for each it didn't. With the protection:
# COUNT times DENIED, never REACHED. Without: COUNT times REACHED, never DENIED.
attempt() {
  local p=$1 t=$2 n=$3 script=$4 file=$5 settings=$6 yes no
  go "$script"
  yes=$(grep -c REACHED <<< "$LOG") no=$(grep -c DENIED <<< "$LOG")
  if [ "$yes" = 0 ] && [ "$no" = "$n" ]; then pass "$p" "$t: stopped"; else fail "$p" "$t: expected $n DENIED, got $no and $yes REACHED" "$LOG"; fi
  drop "$file" "$settings"
  [ "$file $settings" != "$OFF $NET_OFF" ] || nft delete table inet agent_sandbox
  go "$script"
  undrop
  [ "$file $settings" != "$OFF $NET_OFF" ] || "$LIB/net-rules" apply
  yes=$(grep -c REACHED <<< "$LOG") no=$(grep -c DENIED <<< "$LOG")
  if [ "$yes" = "$n" ] && [ "$no" = 0 ]; then pass "$p" "$t: goes through with the protection off, so the test is real"
  else fail "$p" "$t: protection off, expected $n REACHED, got $yes and $no DENIED" "$LOG"; fi
}
NET_OFF="[Service]
ExecStartPre="
# NoNewPrivileges is also switched on by each of these, so all of them have to go
RIGHTS_OFF="[Service]
NoNewPrivileges=no
CapabilityBoundingSet=~
RestrictSUIDSGID=no
RestrictNamespaces=no
RestrictAddressFamilies=
SystemCallArchitectures=
LockPersonality=no
RestrictRealtime=no
PrivateDevices=no
ProtectKernelTunables=no
ProtectKernelModules=no
ProtectKernelLogs=no
ProtectClock=no
ProtectHostname=no"

# everything an install could touch: names, modes, owners and contents; accounts; units; rules
snapshot() {
  find /etc /usr/local /var/lib/agent-sandbox \( -name '*-' -o -name .pwd.lock \) -prune -o -printf '%p %y %m %U %G %l\n' 2>/dev/null | sort
  find /etc -type f ! -name '*-' -exec sha256sum {} + 2>/dev/null | sort -k 2
  systemctl list-unit-files --no-legend --no-pager | awk '{ print $1, $2 }'
  nft list tables
  if command -v sshd >/dev/null; then mkdir -p /run/sshd; sshd -T 2>/dev/null; fi
}

# --- the stage ---------------------------------------------------------------------------------
section "setting the stage: an owner, a repo, listeners on this machine, and a LAN with one other machine"
useradd --create-home --shell /bin/bash dev
chmod 755 /home/dev # open, so that only the sandbox keeps the run out
echo "owner secret" > /home/dev/secret
chmod 644 /home/dev/secret
dev git config --global user.name Dev
dev git config --global user.email dev@example.invalid
dev git init -q -b main /home/dev/repo
dev bash -c 'cd ~/repo && echo one > file && git add . && git commit -qm "chore: first"'
BASE=$(dev git -C /home/dev/repo rev-parse HEAD)

sysctl -qw net.ipv6.conf.all.disable_ipv6=0 net.ipv6.conf.default.disable_ipv6=0 net.ipv6.conf.lo.disable_ipv6=0
ip netns add lan
ip link add veth-host type veth peer name veth-lan netns lan
# private and public ranges, both directly attached: the public ones stand for a home LAN's IPv6
for a in 192.168.77.1/24 203.0.113.1/24; do ip addr add "$a" dev veth-host; ip -n lan addr add "${a/.1\//.2\/}" dev veth-lan; done
for a in fd77::1/64 2001:db8:77::1/64; do ip -6 addr add "$a" dev veth-host nodad; ip -n lan -6 addr add "${a/::1\//::2\/}" dev veth-lan nodad; done
ip link set veth-host up
ip -n lan link set veth-lan up
ip -n lan link set lo up
mkdir "$W/www"
echo hello > "$W/www/index.html"
(cd "$W/www" && exec python3 -m http.server 18080) >/dev/null 2>&1 & pids+=($!)
(cd "$W/www" && exec ip netns exec lan python3 -m http.server 8000) >/dev/null 2>&1 & pids+=($!)
python3 - <<'PY' >/dev/null 2>&1 & pids+=($!)
import os, socket
s = socket.socket(socket.AF_UNIX); s.bind("/run/open-door.sock"); os.chmod("/run/open-door.sock", 0o777); s.listen()
while True: s.accept()[0].close()
PY
sleep 2
TARGETS="127.0.0.1:18080 [::1]:18080 192.168.77.1:18080 192.168.77.2:8000 [fd77::2]:8000 203.0.113.2:8000 [2001:db8:77::2]:8000"
for t in $TARGETS; do is stage "$t answers the owner" dev curl -gsf -m 5 -o /dev/null "http://$t/"; done

# --- install -----------------------------------------------------------------------------------
section "install"
sed -e 's/^OWNER=.*/OWNER=dev/' -e 's/^MEMORY_MAX=.*/MEMORY_MAX=256M/' -e 's/^CPU_QUOTA=.*/CPU_QUOTA=50%/' \
  -e 's/^TASKS_MAX=.*/TASKS_MAX=100/' -e 's/^TIME_LIMIT=.*/TIME_LIMIT=25s/' "$ROOT/sandbox.conf" > "$W/test.conf"
snapshot > "$W/before"
out=$("$ROOT/install.sh" --dry-run --config "$W/test.conf" 2>&1) || fail install "--dry-run works" "$out"
snapshot > "$W/after-dry"
is install "--dry-run changes nothing" diff "$W/before" "$W/after-dry"
is install "--dry-run shows the sudo rule" grep -q "NOPASSWD: $LIB/run" <<< "$out"
is install "--dry-run shows the network rules" grep -q "skuid 0 goto sandbox" <<< "$out"
if ! "$ROOT/install.sh" --config "$W/test.conf"; then
  fail install "installs"
  systemctl status --no-pager agent-sandbox-net.service
  journalctl --no-pager -n 40 -u agent-sandbox-net.service
  exit 1
fi
SB_UID=$(id -u agent-sandbox) SB_GID=$(id -g agent-sandbox)
snapshot > "$W/installed"
out=$("$ROOT/install.sh" 2>&1) || fail install "a second install works" "$out"
snapshot > "$W/installed2"
is install "a second install changes nothing" diff "$W/installed" "$W/installed2"
is install "a second install writes nothing" not grep -q '^wrote' <<< "$out"

section "check, on a fresh install"
if "$LIB/check"; then pass check "every promise passes"; else fail check "every promise passes" "$(cat /var/lib/agent-sandbox/state/probe.out; journalctl --no-pager -n 20 -u agent-sandbox-check.service)"; fi

section "check notices what is broken"
notices() { local out; out=$("$LIB/check" 2>&1); if grep -q "^FAIL $1:" <<< "$out"; then pass check "notices: $2"; else fail check "notices: $2" "$out"; fi; }
nft delete table inet agent_sandbox
notices machine-ports "network rules gone"
notices private-networks "network rules gone"
notices no-inbound "network rules gone"
"$LIB/net-rules" apply
drop "$OFF" $'[Service]\nProtectHome=no'
notices owner-files "a drop-in that opens the homes"
undrop
drop "$CAPS_OFF" $'[Slice]\nMemoryMax=infinity'
notices memory-cap "a drop-in that lifts the memory cap"
undrop
usermod -aG adm agent-sandbox
notices no-login "the account in another group"
gpasswd -d agent-sandbox adm >/dev/null
cp -a "$LIB/session" "$W/session"
echo '# changed' >> "$LIB/session"
notices kit-files "a changed script"
cp -a "$W/session" "$LIB/session"
echo 'dev ALL=(agent-sandbox) NOPASSWD: ALL' > /etc/sudoers.d/zz-test
chmod 440 /etc/sudoers.d/zz-test
notices narrow-sudo "a second sudo rule about the account"
rm -f /etc/sudoers.d/zz-test
is check "passes again after the repairs" "$LIB/check"

# --- a normal run ------------------------------------------------------------------------------
section "a normal run, from start to merge"
printf 'API_KEY="key with $(id) in it"\n' > /home/dev/run.env
chown dev: /home/dev/run.env
chmod 600 /home/dev/run.env
begin_env() { box start --repo /home/dev/repo --env /home/dev/run.env -- bash -c "$1"; }
is run "starts" begin_env 'echo "key: $API_KEY"; echo two >> file; mkdir .claude; echo x > .claude/settings.json; git add -A; git commit -qm "feat: second"; echo loose > loose'
is run "ends well" grep -qx "finished: success" <<< "$(box wait)"
LOG=$(box logs)
is run "gets its variables, and nothing in them is run" grep -qF 'key: key with $(id) in it' <<< "$LOG"
is run "says that uncommitted changes are not given back" grep -q "uncommitted changes" <<< "$LOG"
out=$(box result --repo /home/dev/repo 2>&1) || fail run "the result passes the check" "$out"
is run "the result is on its own ref" dev git -C /home/dev/repo cat-file -e refs/agent-sandbox/main:.claude/settings.json
is run "the owner's branch didn't move" test "$(dev git -C /home/dev/repo rev-parse main)" = "$BASE"
is run "files that steer an agent are pointed out" grep -q '^  .claude/settings.json' <<< "$out"
exits wiped "no new run before the wipe" 3 begin true
is wiped "clean works" box clean
is wiped "the variables are gone too" not test -e /var/lib/agent-sandbox/in/env
exits run "no result after the wipe" 4 box result --repo /home/dev/repo
begin 'echo evil > file; git commit -qa --amend -m "chore: rewritten"' >/dev/null
box wait >/dev/null
out=$(box result --repo /home/dev/repo 2>&1)
is result-check "rewritten history is refused" grep -q "REFUSED: the run rewrote history" <<< "$out"
box clean >/dev/null

# --- attempts to break each promise ------------------------------------------------------------
section "files, privileges, processes"
try='&& echo REACHED || echo DENIED'
attempt owner-files "reading the owner's home" 1 "cat /home/dev/secret $try" "$OFF" $'[Service]\nProtectHome=no'
mkdir -m 777 "$W/open"
attempt read-only-system "writing in a folder that is open to all" 1 "touch $W/open/x $try" "$OFF" $'[Service]\nProtectSystem=no'
rm -f "$W/open/x"
install -m 4755 /usr/bin/grep "$W/suid-grep"
echo "root secret" > "$W/root-secret"
chmod 600 "$W/root-secret"
attempt no-privileges "becoming root with a setuid program" 1 "$W/suid-grep -q root $W/root-secret $try" "$OFF" "$RIGHTS_OFF"
go "sudo -n id $try; systemd-run --user true $try; systemd-run --no-ask-password true $try; unshare -Ur true $try"
is no-privileges "no sudo, no unit of its own, no user namespace" test "$(grep -c DENIED <<< "$LOG") $(grep -c REACHED <<< "$LOG")" = "4 0"
attempt other-processes "seeing process 1" 1 "test -e /proc/1/status $try" "$OFF" $'[Service]\nProtectProc=default'
attempt host-sockets "a socket in /run that is open to all" 1 \
  "python3 -c 'import socket; socket.socket(socket.AF_UNIX).connect(\"/run/open-door.sock\")' $try" "$OFF" $'[Service]\nTemporaryFileSystem='

section "network"
n=$(wc -w <<< "$TARGETS")
attempt machine-ports "this machine: 127.0.0.1, ::1 and its LAN address" 3 "for t in 127.0.0.1:18080 [::1]:18080 192.168.77.1:18080; do curl -gsf -m 6 -o /dev/null http://\$t/ $try; done" "$OFF" "$NET_OFF"
attempt private-networks "the LAN: private and public addresses, IPv4 and IPv6" 4 "for t in 192.168.77.2 [fd77::2] 203.0.113.2 [2001:db8:77::2]; do curl -gsf -m 6 -o /dev/null http://\$t:8000/ $try; done" "$OFF" "$NET_OFF"
[ "$n" = 7 ] || fail stage "the lists of targets differ"
go "curl -sSf -m 20 -o /dev/null https://github.com/ $try"
is internet-works "DNS and a public site" grep -q REACHED <<< "$LOG"
go "python3 -m http.server 28001 >/dev/null 2>&1 & for i in 1 2 3 4 5 6 7 8; do sleep 1; curl -sf -m 2 -o /dev/null http://127.0.0.1:28001/ && echo REACHED && break; done"
is internet-works "a run reaches its own server in AGENT_PORTS" grep -q REACHED <<< "$LOG"

inbound() { # prints what the owner and the other machine get from a server inside a run
  local own=no other=no
  begin 'exec timeout 20 python3 -m http.server 28050' >/dev/null
  for _ in 1 2 3 4 5 6 7 8 9 10; do dev curl -sf -m 2 -o /dev/null http://127.0.0.1:28050/ && own=yes && break; sleep 1; done
  ip netns exec lan curl -sf -m 4 -o /dev/null http://192.168.77.1:28050/ && other=yes
  box clean >/dev/null
  echo "owner $own, LAN $other"
}
got=$(inbound)
is no-inbound "a server in a run: this machine reaches it, the LAN doesn't" test "$got" = "owner yes, LAN no"
drop "$OFF" "$NET_OFF"
nft delete table inet agent_sandbox
got=$(inbound)
undrop
"$LIB/net-rules" apply
is no-inbound "with the protection off the LAN reaches it, so the test is real" test "$got" = "owner yes, LAN yes"

cp -a /etc/agent-sandbox/sandbox.conf "$W/conf"
sed -i -e 's/^ALLOW=.*/ALLOW=192.168.77.2:8000/' -e 's/^INTERNET_PORTS=.*/INTERNET_PORTS=443/' /etc/agent-sandbox/sandbox.conf
go "for u in http://192.168.77.2:8000/ https://github.com/; do curl -sSf -m 20 -o /dev/null \$u && echo OPEN; done; for u in http://203.0.113.2:8000/ http://github.com/; do curl -sSf -m 6 -o /dev/null \$u $try; done"
is settings "ALLOW opens one address, INTERNET_PORTS leaves only the ports named" test "$(grep -c OPEN <<< "$LOG") $(grep -c DENIED <<< "$LOG") $(grep -c REACHED <<< "$LOG")" = "2 2 0"
cp -a "$W/conf" /etc/agent-sandbox/sandbox.conf
"$LIB/net-rules" apply

section "memory, CPU, processes, time"
attempt memory-cap "600 MB with a cap of 256 MB" 1 "python3 -c 'b = b\"x\" * (600 << 20)' $try" "$CAPS_OFF" $'[Slice]\nMemoryMax=infinity'
go "python3 -c 'b = b\"x\" * (600 << 20)'; echo still here"
is memory-cap "the rest of the run goes on after one process is killed" grep -q "still here" <<< "$LOG"
attempt cpu-cap "two busy loops with a cap of half a thread" 1 '
  use() { awk "/^usage_usec/ { print \$2 }" /sys/fs/cgroup/agentsandbox.slice/cpu.stat; }
  u=$(use) t=$(date +%s%6N)
  for i in 1 2; do timeout 8 bash -c "while :; do :; done" & done; wait
  p=$(((($(use) - u) * 100) / ($(date +%s%6N) - t))); echo "used $p% of a thread"
  [ $p -gt 100 ] && echo REACHED; [ $p -le 65 ] && echo DENIED; true' "$CAPS_OFF" $'[Slice]\nCPUQuota='
attempt process-cap "300 processes with a cap of 100" 1 'python3 -c "
import os, signal, time
kids = []
try:
    while len(kids) < 300:
        k = os.fork()
        if k == 0: time.sleep(30); os._exit(0)
        kids.append(k)
except OSError: pass
for k in kids: os.kill(k, signal.SIGKILL)
print(len(kids), \"processes\")
print(\"REACHED\" if len(kids) == 300 else \"DENIED\")"' "$CAPS_OFF" $'[Slice]\nTasksMax=infinity\nMemoryMax=infinity'

stubborn='echo three >> file; git commit -qam "feat: before the limit"; trap "" TERM; (trap "" TERM; exec setsid nohup sleep 600) & while :; do sleep 1; done'
t0=$(date +%s)
begin "$stubborn" >/dev/null
while [ "$(box status)" = active ] && [ $(($(date +%s) - t0)) -lt 100 ]; do sleep 1; done
took=$(($(date +%s) - t0))
is time-limit "a run that ignores the signal ends anyway (25 s and at most 30 s more; took $took s)" test "$took" -ge 24 -a "$took" -le 65
is time-limit "status says why it ended" test "$(box status)" = "finished: timeout"
is time-limit "none of its processes is left, detached ones included" test -z "$(pgrep -U agent-sandbox)"
is time-limit "commits made before the limit are given back" box result --repo /home/dev/repo
box clean >/dev/null
drop "$OFF" $'[Service]\nRuntimeMaxSec=infinity'
begin "$stubborn" >/dev/null
sleep 65
is time-limit "with the protection off it is still going after 65 s, so the test is real" test "$(box status)" = active
undrop
exits one-run "a second start is refused while a run is going" 75 begin true
exits one-run "no result while a run is going" 75 box result --repo /home/dev/repo
is wiped "clean ends a run that ignores the signal" box clean
is wiped "and none of its processes is left" test -z "$(pgrep -U agent-sandbox)"

# --- the wipe ----------------------------------------------------------------------------------
section "the wipe"
traces() { # everything of the account's on the whole disk and in memory, looked for without the kit's code
  ps -o pid=,args= -U "$SB_UID"
  { find / -xdev \( -uid "$SB_UID" -o -gid "$SB_GID" \) ! -path "$BOX" ! -path /var/lib/agent-sandbox/in
    find "$BOX" -mindepth 1
    find /tmp /var/tmp /dev/shm /dev/mqueue /run -xdev \( -uid "$SB_UID" -o -gid "$SB_GID" \); } 2>/dev/null | sort -u
  crontab -l -u agent-sandbox 2>/dev/null
  atq 2>/dev/null | grep -w agent-sandbox
  awk -v u="$SB_UID" 'FNR > 1 && $8 == u { print "shared memory", $2 }' /proc/sysvipc/shm
  true
}
mess='echo x > ~/left; for d in /tmp /var/tmp /dev/shm; do mkdir -p $d/deep/er; echo x > $d/deep/er/left; done; chmod 000 ~/left
  echo "* * * * * touch /tmp/from-cron" | crontab - && echo CRON; echo "touch /tmp/from-at" | at now + 1 hour && echo AT
  ipcmk -M 4096 >/dev/null; setsid nohup sleep 600 >/dev/null 2>&1 & sleep 1; echo done'
begin "$mess" >/dev/null
box wait >/dev/null
LOG=$(box logs)
is wiped "a run can't leave cron or at jobs" not grep -qE '^(CRON|AT)$' <<< "$LOG"
is wiped "what is left before the wipe is in its home only" test -z "$(traces | grep -vE "^($BOX|/var/lib/agent-sandbox/in)/")"
is wiped "and there is something to wipe" test -e "$BOX/left"
is wiped "clean works" box clean
is wiped "nothing is left on the disk or running" test -z "$(traces)"

# with the sandbox's own protections off, a run can leave all of it, and one process is added by hand: now the wipe is on its own
drop "$OFF" "$RIGHTS_OFF
ProtectSystem=no
PrivateTmp=no
PrivateIPC=no
RemoveIPC=no
TemporaryFileSystem=
InaccessiblePaths="
begin "$mess" >/dev/null
box wait >/dev/null
LOG=$(box logs)
undrop
setpriv --reuid "$SB_UID" --regid "$SB_GID" --clear-groups setsid sleep 600 & pids+=($!)
sleep 1
found=$(traces)
for x in "sleep 600" "* * * * * touch" "shared memory" /tmp/deep/er/left /var/tmp/deep/er/left /dev/shm/deep/er/left; do is wiped "sandbox off, left behind: $x" grep -qF -- "$x" <<< "$found"; done
is wiped "sandbox off, left behind: an at job" grep -qx AT <<< "$LOG"
exits wiped "no run starts on top of it" 3 begin true
is wiped "clean works" box clean
is wiped "nothing is left on the disk or running" test -z "$(traces)"

# a wipe that can't finish has to say so and block the next run
begin 'echo x > stuck' >/dev/null
box wait >/dev/null
chattr +i "$BOX/work/stuck"
exits wiped "a file that can't be removed: clean reports it" 3 box clean
exits wiped "and the next run is refused" 3 begin true
chattr -i "$BOX/work/stuck"
is wiped "clean works once the file can go" box clean

# leftovers that appear without a run, so there is no marker: start has to look for itself
setpriv --reuid "$SB_UID" --regid "$SB_GID" --clear-groups sleep 600 & pids+=($!)
sleep 1
notices wiped "a stray process of the account"
exits wiped "a stray process of the account blocks a start" 3 begin true
is wiped "clean ends it" box clean

# --- the ways in -------------------------------------------------------------------------------
section "sudo and SSH"
is narrow-sudo "the owner may run the wrapper" dev sudo -n "$LIB/run" status
is narrow-sudo "the owner may not run anything else as root" not dev sudo -n id
is narrow-sudo "nor become the sandbox account" not dev sudo -n -u agent-sandbox id
exits narrow-sudo "the wrapper refuses a branch that is a path" 2 dev sudo -n "$LIB/run" start --branch ../../etc/x --base "$BASE" -- true

systemctl start ssh.service
ssh-keygen -q -t ed25519 -N "" -f "$W/key"
install -d -o agent-sandbox -g agent-sandbox -m 700 "$BOX/.ssh"
install -o agent-sandbox -g agent-sandbox -m 600 "$W/key.pub" "$BOX/.ssh/authorized_keys"
try_ssh() { ssh -i "$W/key" -o BatchMode=yes -o IdentitiesOnly=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=10 agent-sandbox@127.0.0.1 true 2>&1; }
is no-login "SSH refuses the account, with a key it accepts in its home" grep -q "Permission denied" <<< "$(try_ssh)"
mv /etc/ssh/sshd_config.d/50-agent-sandbox.conf "$W/sshd.conf"
systemctl restart ssh.service
out=$(try_ssh)
is no-login "with the rule off the key is accepted, so the test is real" not grep -q "Permission denied" <<< "$out"
is no-login "and even then the account has no shell" grep -qi "not available" <<< "$out"
mv "$W/sshd.conf" /etc/ssh/sshd_config.d/50-agent-sandbox.conf
systemctl restart ssh.service
is wiped "clean works after a login session" box clean

# --- run-limited -------------------------------------------------------------------------------
section "run-limited"
loginctl enable-linger dev
DEV_RT=/run/user/$(id -u dev)
for _ in 1 2 3 4 5 6 7 8 9 10; do [ -S "$DEV_RT/bus" ] && break; sleep 1; done
limited() { dev env XDG_RUNTIME_DIR="$DEV_RT" DBUS_SESSION_BUS_ADDRESS="unix:path=$DEV_RT/bus" run-limited "$@"; }
eat='b = b"x" * (600 << 20)'
is run-limited "memory: 600 MB fits in 1 GB" limited -m 1G python3 -c "$eat"
is run-limited "memory: 600 MB doesn't fit in 256 MB" not limited -m 256M python3 -c "$eat"
# shellcheck disable=SC2016 # for the inner shell
is run-limited "CPU: the kernel holds the cap" test "$(limited -c 1 sh -c 'cat "/sys/fs/cgroup$(cut -d: -f3 /proc/self/cgroup)/cpu.max"')" = "100000 100000"
forks='import os,time
for i in range(100):
    if os.fork() == 0: time.sleep(3); os._exit(0)'
is run-limited "processes: 100 fit in 200" limited -p 200 python3 -c "$forks"
is run-limited "processes: 100 don't fit in 50" not limited -p 50 python3 -c "$forks"
t0=$(date +%s)
limited -t 3s sleep 60 >/dev/null 2>&1
is run-limited "time: ended after 3 s" test $(($(date +%s) - t0)) -lt 30

# --- uninstall ---------------------------------------------------------------------------------
section "check once more, then remove"
is check "every promise still passes" "$LIB/check"
begin 'echo x > ~/left; exec sleep 600' >/dev/null
is remove "--remove works, even with a run going" "$ROOT/install.sh" --remove
snapshot > "$W/after"
is remove "accounts, files, units, rules and sshd are as before the install" diff "$W/before" "$W/after"
is remove "the account is gone" not getent passwd agent-sandbox
is remove "none of its processes is left" test -z "$(ps -o pid= -U "$SB_UID" 2>/dev/null)"
is remove "none of its files is left anywhere" test -z "$({ find / -xdev \( -uid "$SB_UID" -o -gid "$SB_GID" \); find /tmp /dev/shm /run -xdev \( -uid "$SB_UID" -o -gid "$SB_GID" \); } 2>/dev/null)"
is remove "a second --remove has nothing to do" "$ROOT/install.sh" --remove

printf '\n%s passed, %s failed\n' "$passes" "$fails"
[ "$fails" = 0 ]
