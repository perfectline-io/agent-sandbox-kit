# shellcheck shell=bash
# Shared by install.sh, run, net-rules and check: fixed paths, the settings file, and the text of
# every generated file. The functions here only read and print, so tests/unit.sh can run them anywhere.
# shellcheck disable=SC2034 # used by the scripts that source this file

LIB=/usr/local/lib/agent-sandbox
ETC=/etc/agent-sandbox
CONF=$ETC/sandbox.conf
MANIFEST=$ETC/manifest
STATE=/var/lib/agent-sandbox          # in/ (root writes, the run reads), state/ (root only), home/
SANDBOX_HOME=$STATE/home              # the only lasting folder a run can write to
RUN_UNIT=agent-sandbox-run.service
NET_UNIT=agent-sandbox-net.service
CHECK_UNIT=agent-sandbox-check.service
RESOLV=$ETC/resolv.conf                # only with DNS_SERVERS other than auto
SLICE=agentsandbox.slice              # no dash: systemd would read "agent-sandbox" as a child of "agent"
SUDOERS=/etc/sudoers.d/agent-sandbox
SSHD_CONF=/etc/ssh/sshd_config.d/50-agent-sandbox.conf
UNIT_DIR=/etc/systemd/system
# Places outside its home where the account could own something. The wipe empties and checks them.
DUMPS=/var/lib/systemd/coredump
# /run/lock can be a mount of its own, open to all, and the search doesn't cross into other mounts.
SCAN_DIRS=(/tmp /var/tmp /dev/shm /dev/mqueue /run /run/lock /var/spool /var/mail /var/crash)

# what the install puts outside its own folders
OTHER_FILES=("$SUDOERS" "$SSHD_CONF" "$UNIT_DIR/$SLICE" "$UNIT_DIR/$NET_UNIT" "$UNIT_DIR/$RUN_UNIT" "$UNIT_DIR/$CHECK_UNIT" /usr/local/bin/agent-sandbox /usr/local/bin/run-limited)

die() { echo "${0##*/}: $1" >&2; exit "${2:-1}"; }

only_roots() { [ "$(stat -c %U "$1")" = root ] && [ -z "$(find "$1" -maxdepth 0 -perm /022)" ]; }
# loose_folders PATH...: the folders above each path in which someone besides root could put another
# file or folder in its place. sudo runs a script by its path, so each of them counts.
loose_folders() {
  local d
  for d; do
    d=$(readlink -m "$d")
    while [ "$d" != / ]; do
      d=$(dirname "$d")
      [ ! -e "$d" ] || only_roots "$d" || echo "$d"
    done
  done | sort -u
}

CONF_KEYS="OWNER SANDBOX_USER MEMORY_MAX CPU_QUOTA TASKS_MAX TIME_LIMIT AGENT_PORTS INTERNET_PORTS DNS_SERVERS ALLOW BLOCK HIDE RUN_PATH MAX_BUNDLE_MB"

# load_conf FILE: sets the variables above. An unknown, missing or repeated key is an error.
load_conf() {
  local line key val seen=" "
  [ -r "$1" ] || die "can't read the settings file $1"
  while IFS= read -r line || [ -n "$line" ]; do
    [[ $line =~ ^[[:space:]]*(#.*)?$ ]] && continue
    [[ $line =~ ^([A-Z_]+)=(.*)$ ]] || die "$1: not KEY=value: $line"
    key=${BASH_REMATCH[1]} val=${BASH_REMATCH[2]}
    val=${val%"${val##*[![:space:]]}"}
    [[ $val =~ ^\"(.*)\"$ ]] && val=${BASH_REMATCH[1]}
    [[ " $CONF_KEYS " == *" $key "* ]] || die "$1: unknown setting $key"
    [[ $seen != *" $key "* ]] || die "$1: $key is set twice"
    seen+="$key "
    printf -v "$key" %s "$val"
  done < "$1"
  for key in $CONF_KEYS; do [[ $seen == *" $key "* ]] || die "$1: $key is missing"; done
  valid_conf
}

is_port() { [[ $1 =~ ^[1-9][0-9]{0,4}$ ]] && [ "$1" -le 65535 ]; }
is_ip4() { [[ $1 =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}(/[0-9]{1,2})?$ ]]; }
is_ip6() { [[ $1 =~ ^[0-9a-fA-F:.]*:[0-9a-fA-F:.]*(/[0-9]{1,3})?$ ]]; }

# parse_allow ENTRY: prints "4|6 ADDRESS PORT tcp|udp", or fails.
parse_allow() {
  local addr port proto fam
  if [[ $1 =~ ^\[([^]]+)\]:([0-9]+)(/(tcp|udp))?$ ]]; then fam=6
  elif [[ $1 =~ ^([0-9./]+):([0-9]+)(/(tcp|udp))?$ ]]; then fam=4
  else return 1; fi
  addr=${BASH_REMATCH[1]} port=${BASH_REMATCH[2]} proto=${BASH_REMATCH[4]:-tcp}
  if [ "$fam" = 4 ]; then is_ip4 "$addr" || return 1; else is_ip6 "$addr" || return 1; fi
  is_port "$port" || return 1
  echo "$fam $addr $port $proto"
}

# Values end up in unit files, nft rules and a sudo rule, so each one has a strict shape.
valid_conf() {
  local x
  [[ $OWNER =~ ^([a-z_][a-z0-9_.-]*)?$ ]] || die "OWNER is not an account name"
  [ "$OWNER" != root ] || die "OWNER can't be root"
  [[ $SANDBOX_USER =~ ^[a-z][a-z0-9-]{0,30}$ ]] || die "SANDBOX_USER is not a usable account name"
  [ "$SANDBOX_USER" != "$OWNER" ] && [ "$SANDBOX_USER" != root ] || die "SANDBOX_USER must be an account of its own"
  [[ $MEMORY_MAX =~ ^[1-9][0-9]*[MG]$ ]] || die "MEMORY_MAX looks like 512M or 4G"
  [[ $CPU_QUOTA =~ ^[1-9][0-9]*%$ ]] || die "CPU_QUOTA looks like 200%"
  [[ $TASKS_MAX =~ ^[1-9][0-9]*$ ]] || die "TASKS_MAX is a whole number"
  [[ $TIME_LIMIT =~ ^[1-9][0-9]*(s|min|h)$ ]] || die "TIME_LIMIT looks like 90s, 30min or 2h"
  if [ -n "$AGENT_PORTS" ]; then
    [[ $AGENT_PORTS =~ ^([0-9]+)-([0-9]+)$ ]] && is_port "${BASH_REMATCH[1]}" && is_port "${AGENT_PORTS#*-}" \
      && [ "${AGENT_PORTS%-*}" -le "${AGENT_PORTS#*-}" ] || die "AGENT_PORTS looks like 28000-28099"
  fi
  case "$INTERNET_PORTS" in
    "") die "INTERNET_PORTS is all, none, or a list of ports" ;;
    all | none) ;;
    *) for x in $INTERNET_PORTS; do is_port "$x" || die "INTERNET_PORTS: not a port: $x"; done ;;
  esac
  [ -n "$DNS_SERVERS" ] || die "DNS_SERVERS is auto or a list of addresses"
  [ "$DNS_SERVERS" = auto ] || for x in $DNS_SERVERS; do is_ip4 "$x" || is_ip6 "$x" || die "DNS_SERVERS: not an address: $x"; done
  for x in $ALLOW; do parse_allow "$x" >/dev/null || die "ALLOW: not ADDRESS:PORT: $x"; done
  for x in $BLOCK; do is_ip4 "$x" || is_ip6 "$x" || die "BLOCK: not an address or range: $x"; done
  for x in $HIDE; do [[ $x =~ ^(/[A-Za-z0-9_-][A-Za-z0-9_.-]*)+$ ]] || die "HIDE: not a plain full path: $x"; done
  [[ $RUN_PATH =~ ^/[A-Za-z0-9_./-]*(:/[A-Za-z0-9_./-]*)*$ ]] || die "RUN_PATH is a list of full paths"
  [[ $MAX_BUNDLE_MB =~ ^[1-9][0-9]{0,4}$ ]] || die "MAX_BUNDLE_MB is a whole number"
}

to_bytes() { case "$1" in *G) echo $((${1%G} * 1073741824)) ;; *M) echo $((${1%M} * 1048576)) ;; esac; }

# --- network rules -----------------------------------------------------------------------------

# Every range that isn't the public internet. 100.64.0.0/10 is also what Tailscale uses, and
# fc00::/7 holds its IPv6 range. 168.63.129.16 is public, but on Azure it is the platform's own
# service for the machine. The 64:ff9b:: lines are the private IPv4 ranges as a NAT64 gateway
# would see them; 2001::/32 and 2002::/16 are old tunnels that can carry private IPv4 addresses.
PRIVATE4="0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 127.0.0.0/8 168.63.129.16 169.254.0.0/16 172.16.0.0/12 192.0.0.0/24 192.168.0.0/16 198.18.0.0/15 224.0.0.0/4 240.0.0.0/4"
PRIVATE6="::/96 ::ffff:0:0/96 64:ff9b::a00:0/104 64:ff9b::ac10:0/108 64:ff9b::c0a8:0/112 64:ff9b::6440:0/106 64:ff9b::a9fe:0/112 64:ff9b::7f00:0/104 64:ff9b:1::/48 2001::/32 2002::/16 fc00::/7 fe80::/10 fec0::/10 ff00::/8"

# resolv_servers < /etc/resolv.conf: the DNS servers it names.
resolv_servers() { awk '$1 == "nameserver" { sub(/%.*/, "", $2); print $2 }'; }

# onlink_prefixes < `ip route` output: the networks this machine is directly attached to. Home
# networks give every device a public IPv6 address, so no list of private ranges covers the LAN.
# A very short prefix without a gateway is a VPN's way of saying "everything", not a LAN.
onlink_prefixes() {
  awk '$1 ~ /^[0-9a-fA-F:.]+(\/[0-9]+)?$/ && $1 ~ /[:.]/ && !/ via / {
    n = split($1, p, "/"); len = n == 2 ? p[2] + 0 : 128
    if (len >= ($1 ~ /:/ ? 32 : 8)) print $1 }' | sort -u
}

_join() { local IFS=,; echo "$*"; }

# render_nft UID "DNS SERVERS" "ON-LINK PREFIXES": the whole nftables table.
render_nft() {
  local uid=$1 dns=$2 onlink=$3 x fam addr port proto
  local -a p4 p6
  read -ra p4 <<< "$PRIVATE4"
  read -ra p6 <<< "$PRIVATE6"
  for x in $onlink $BLOCK; do if is_ip4 "$x"; then p4+=("$x"); elif is_ip6 "$x"; then p6+=("$x"); fi; done
  cat <<END
# Made by $LIB/net-rules from $CONF. It has its own table: other firewall rules are untouched.
table inet agent_sandbox
delete table inet agent_sandbox
table inet agent_sandbox {
  counter blocked_inbound { }
  counter blocked_machine { }
  counter blocked_private { }
  counter blocked_port { }
  set private4 { type ipv4_addr; flags interval; auto-merge; elements = { $(_join "${p4[@]}") }; }
  set private6 { type ipv6_addr; flags interval; auto-merge; elements = { $(_join "${p6[@]}") }; }
  chain sandbox {
    # an answer to a connection someone else opened: never to another machine
    ct direction reply oifname != "lo" counter name blocked_inbound reject with icmpx type admin-prohibited
END
  # answers on this machine only from AGENT_PORTS, so a run can't stand in for a service of the owner's
  [ -z "$AGENT_PORTS" ] || echo "    ct direction reply tcp sport $AGENT_PORTS accept"
  echo '    ct direction reply counter name blocked_inbound reject with icmpx type admin-prohibited'
  for x in $dns; do
    if is_ip4 "$x"; then echo "    ip daddr $x meta l4proto { tcp, udp } th dport 53 accept"
    elif is_ip6 "$x"; then echo "    ip6 daddr $x meta l4proto { tcp, udp } th dport 53 accept"; fi
  done
  if [ -n "$AGENT_PORTS" ]; then
    echo "    ip daddr 127.0.0.1 tcp dport $AGENT_PORTS accept"
    echo "    ip6 daddr ::1 tcp dport $AGENT_PORTS accept"
  fi
  for x in $ALLOW; do
    read -r fam addr port proto < <(parse_allow "$x")
    if [ "$fam" = 4 ]; then echo "    ip daddr $addr $proto dport $port accept"; else echo "    ip6 daddr $addr $proto dport $port accept"; fi
  done
  cat <<END
    # everything else on this machine: its LAN and VPN addresses are reached over lo too
    oifname "lo" counter name blocked_machine reject with icmpx type admin-prohibited
    ip daddr @private4 counter name blocked_private reject with icmpx type admin-prohibited
    ip6 daddr @private6 counter name blocked_private reject with icmpx type admin-prohibited
END
  case "$INTERNET_PORTS" in
    all) echo "    accept" ;;
    none) echo "    counter name blocked_port reject with icmpx type admin-prohibited" ;;
    *) # shellcheck disable=SC2086 # a list of ports
      echo "    meta l4proto { tcp, udp } th dport { $(_join $INTERNET_PORTS) } accept"
      echo "    counter name blocked_port reject with icmpx type admin-prohibited" ;;
  esac
  cat <<END
  }
  chain output {
    type filter hook output priority filter; policy accept;
    meta skuid $uid goto sandbox
  }
}
END
}

# --- systemd units -----------------------------------------------------------------------------

render_slice() {
  cat <<END
# Made by PerfectLine Sandbox's install.sh from $CONF.
[Unit]
Description=Caps for everything an agent run starts
[Slice]
MemoryMax=$MEMORY_MAX
MemorySwapMax=0
CPUQuota=$CPU_QUOTA
TasksMax=$TASKS_MAX
END
}

render_net_unit() {
  cat <<END
# Made by PerfectLine Sandbox's install.sh.
[Unit]
Description=What the agent sandbox account reaches over the network
# nftables.service starts by deleting every rule, so load after it
After=network-pre.target nftables.service
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$LIB/net-rules apply
ExecStop=$LIB/net-rules remove
[Install]
WantedBy=multi-user.target
END
}

# render_unit run|check: the sandbox itself. The check unit has the same settings and only looks around.
render_unit() {
  local x
  if [ "$1" = run ]; then
    cat <<END
# Made by PerfectLine Sandbox's install.sh from $CONF.
[Unit]
Description=One agent run
# if the network rules are stopped, the run is stopped too
Requires=$NET_UNIT
After=$NET_UNIT
[Service]
Type=exec
# "+": as root. Loads the rules again for the networks attached right now. No rules, no run.
ExecStartPre=+$LIB/net-rules apply
ExecStart=$LIB/session run
# after every process of the run is gone: packs its commits, still inside the sandbox
ExecStopPost=$LIB/session collect
RuntimeMaxSec=$TIME_LIMIT
TimeoutStartSec=60
TimeoutStopSec=30
END
  else
    cat <<END
# Made by PerfectLine Sandbox's install.sh from $CONF.
[Unit]
Description=Look at the agent sandbox from inside
[Service]
Type=oneshot
ExecStart=$LIB/probe
StandardOutput=truncate:$STATE/state/probe.out
TimeoutStartSec=90
END
  fi
  cat <<END
KillMode=control-group
Restart=no
# one process over the memory cap is killed; the rest of the run goes on
OOMPolicy=continue
LogRateLimitIntervalSec=30s
LogRateLimitBurst=5000

User=$SANDBOX_USER
Group=$SANDBOX_USER
Slice=$SLICE
WorkingDirectory=$SANDBOX_HOME
UMask=0077
Environment=PATH=$RUN_PATH SHELL=/bin/bash LANG=C.UTF-8 AGENT_PORTS=$AGENT_PORTS

# files: the system is read-only, homes and host sockets are not there, temp folders are private
ProtectSystem=strict
ReadWritePaths=$SANDBOX_HOME
ProtectHome=tmpfs
PrivateTmp=yes
TemporaryFileSystem=/dev/shm:rw,nosuid,nodev,mode=1777,size=1G
TemporaryFileSystem=/run:ro
InaccessiblePaths=-/var/spool/cron -/var/mail
END
  # single files, never their folders: those hold sockets of the services that write them
  if [ "$DNS_SERVERS" = auto ]; then
    echo "BindReadOnlyPaths=-/run/systemd/resolve/stub-resolv.conf -/run/systemd/resolve/resolv.conf -/run/resolvconf/resolv.conf -/run/NetworkManager/resolv.conf"
  else
    echo "BindReadOnlyPaths=$RESOLV:$(readlink -m /etc/resolv.conf)"
  fi
  for x in $HIDE; do echo "InaccessiblePaths=-$x"; done
  cat <<END

# privileges: none, and no way to get any
NoNewPrivileges=yes
CapabilityBoundingSet=
RestrictSUIDSGID=yes
RestrictNamespaces=yes
RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6 AF_NETLINK
SystemCallArchitectures=native
LockPersonality=yes
RestrictRealtime=yes
# kernel keyrings belong to the account's number, not to a process or a file, so they would outlive a wipe
# io_uring makes sockets without the socket() call, which is all that RestrictAddressFamilies looks at. The
# network rules know nothing of a VM's sockets to its host, for one, so that way around has to be closed
SystemCallFilter=~@keyring io_uring_setup io_uring_enter io_uring_register
SystemCallErrorNumber=EPERM
# no core dumps. 1 byte and not 0: at 0 the kernel still hands a crash to systemd-coredump, which logs the
# program's variables, API keys included, and may store the dump. At 1 it hands over nothing. A run can still
# lower its own limit to 0, so the wipe looks for dumps too
LimitCORE=1

# the rest of the machine
ProtectProc=invisible
PrivateDevices=yes
PrivateIPC=yes
RemoveIPC=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectKernelLogs=yes
ProtectControlGroups=yes
ProtectClock=yes
ProtectHostname=yes
END
}

render_resolv() {
  echo "# Made by PerfectLine Sandbox from DNS_SERVERS in $CONF. A run sees this as its /etc/resolv.conf."
  # shellcheck disable=SC2086 # a list of addresses
  printf 'nameserver %s\n' $DNS_SERVERS
}
render_sudoers() {
  printf '# Made by PerfectLine Sandbox: %s may run this one root-owned script as root; this file allows nothing else.\n%s ALL=(root) NOPASSWD: %s/run\n' "$OWNER" "$OWNER" "$LIB"
}
render_sshd() {
  printf '# Made by PerfectLine Sandbox: no SSH as the sandbox account, whatever keys a run leaves in its home.\nDenyUsers %s\n' "$SANDBOX_USER"
}

# --- what the account has on the machine -------------------------------------------------------

# pids_of UID: every process with it as real, effective, saved or file-system user.
# From /proc/PID/status, so a process that hides its memory is still found.
pids_of() {
  local s
  for s in /proc/[0-9]*/status; do
    awk -v u="$1" '/^Pid:/ { pid = $2 } /^Uid:/ { if ($2 == u || $3 == u || $4 == u || $5 == u) print pid; exit }' "$s" 2>/dev/null || true
  done
}

# files_of UID GID: NUL-separated files it owns in the shared places a wipe looks at.
files_of() {
  local d
  for d in "${SCAN_DIRS[@]}"; do
    [ -d "$d" ] && [ ! -L "$d" ] || continue
    find "$d" -xdev -mindepth 1 \( -uid "$1" -o -gid "$2" \) -print0 2>/dev/null || true
  done
  # core dumps belong to root; the account's number is in the name: core.PROGRAM.UID.BOOT.PID.TIME
  [ ! -d "$DUMPS" ] || find "$DUMPS" -maxdepth 1 -regextype posix-extended -regex ".*/core\.[^.]*\.$1\.[0-9a-f]{32}\..*" -print0 2>/dev/null || true
}

# ipc_of UID: "m ID", "q ID" and "s ID" for its shared memory, message queues and semaphores.
ipc_of() {
  awk -v u="$1" 'FNR > 1 && $8 == u { print "m", $2 }' /proc/sysvipc/shm
  awk -v u="$1" 'FNR > 1 && $8 == u { print "q", $2 }' /proc/sysvipc/msg
  awk -v u="$1" 'FNR > 1 && $5 == u { print "s", $2 }' /proc/sysvipc/sem
}
