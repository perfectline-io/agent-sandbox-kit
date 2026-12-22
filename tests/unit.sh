#!/bin/bash
# Tests that need no root and change nothing on the machine: the settings file, the generated text, and
# the handling of git bundles. Safe to run anywhere. The sandbox itself is tested by tests/live.sh.
set -uo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
# shellcheck source=lib/common.sh
. "$ROOT/lib/common.sh"
# shellcheck source=bin/agent-sandbox
. "$ROOT/bin/agent-sandbox"
set +e
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
export GIT_CONFIG_GLOBAL=$T/gitconfig GIT_CONFIG_NOSYSTEM=1
passes=0 fails=0
is() { local t=$1 out; shift; if out=$("$@" 2>&1); then passes=$((passes + 1)); echo "ok    $t"; else fails=$((fails + 1)); printf 'FAIL  %s\n%s\n' "$t" "$out"; fi; }
not() { ! "$@"; }
eq() { [ "$1" = "$2" ] || { printf 'got:      %s\nexpected: %s\n' "$1" "$2"; return 1; }; }
has() { grep -qF -- "$2" <<< "$1" || { echo "no '$2' in: $1"; return 1; }; }

echo "--- settings"
is "the shipped settings load" bash -c '. "$1"; load_conf "$2"' _ "$ROOT/lib/common.sh" "$ROOT/sandbox.conf"
with() { sed "s|^$1=.*|$1=$2|" "$ROOT/sandbox.conf" > "$T/conf"; bash -c '. "$1"; load_conf "$2"' _ "$ROOT/lib/common.sh" "$T/conf"; }
while IFS='|' read -r key value; do is "accepts $key=$value" with "$key" "$value"; done <<'END'
OWNER|some.user
MEMORY_MAX|512M
TIME_LIMIT|90s
AGENT_PORTS|
INTERNET_PORTS|22 80 443
INTERNET_PORTS|none
DNS_SERVERS|192.168.1.1 fe80::1
ALLOW|192.168.1.20:5000 [fd12::20]:53/udp 10.0.0.0/24:80
BLOCK|198.51.100.7 2001:db8::/48
HIDE|
END
while IFS='|' read -r key value; do is "refuses $key=$value" not with "$key" "$value"; done <<'END'
OWNER|root
OWNER|a ALL=(ALL) ALL
SANDBOX_USER|root
SANDBOX_USER|x;y
MEMORY_MAX|lots
MEMORY_MAX|0G
CPU_QUOTA|200
TIME_LIMIT|2 days
AGENT_PORTS|3000
AGENT_PORTS|4000-3000
AGENT_PORTS|1-99999
INTERNET_PORTS|
INTERNET_PORTS|80,443
DNS_SERVERS|resolver.example
ALLOW|192.168.1.20
ALLOW|fd12::20:443
ALLOW|1.2.3.4:80;accept
BLOCK|0.0.0.0/0 accept
HIDE|/srv/../etc
HIDE|/a b
RUN_PATH|relative/bin
END
is "refuses an unknown key" not bash -c '. "$1"; load_conf <(cat "$2"; echo EXTRA=1)' _ "$ROOT/lib/common.sh" "$ROOT/sandbox.conf"
is "refuses a missing key" not bash -c '. "$1"; load_conf <(grep -v ^HIDE= "$2")' _ "$ROOT/lib/common.sh" "$ROOT/sandbox.conf"
# shellcheck disable=SC2016 # must stay as text
printf '%s\n' 'OWNER=$(touch '"$T"'/ran)' > "$T/conf"
(load_conf "$T/conf") 2>/dev/null
is "never runs what a value says" not test -e "$T/ran"

echo "--- network rules"
load_conf "$ROOT/sandbox.conf"
is "on-link networks: with a prefix, without a gateway, not a VPN's 'everything'" eq \
  "$(printf '%s\n' 'default via 192.0.2.1 dev eth0' '192.0.2.0/24 dev eth0 proto kernel scope link' '198.51.100.0/24 via 192.0.2.9 dev eth0' \
    '0.0.0.0/1 dev wg0' 'local 192.0.2.5 dev eth0 table local' 'default dev wg0 scope link' '192.0.2.1 dev eth0 scope link' \
    '2001:db8:1::/64 dev eth0 proto ra' '2000::/3 dev wg0' 'multicast ff00::/8 dev eth0' 'unreachable fd00::/8 dev lo' | onlink_prefixes | paste -sd ' ' -)" \
  "192.0.2.0/24 192.0.2.1 2001:db8:1::/64"
is "DNS servers from resolv.conf" eq "$(printf '# nameserver 9.9.9.9\nnameserver 127.0.0.53\nnameserver fe80::1%%eth0\nsearch lan\n' | resolv_servers | paste -sd ' ' -)" "127.0.0.53 fe80::1"
rules=$(render_nft 4242 "127.0.0.53 fe80::1" "192.0.2.0/24 2001:db8:1::/64")
is "names the account by number" has "$rules" "meta skuid 4242 goto sandbox"
is "an attached IPv4 network is blocked" grep -qE 'set private4 .*192\.0\.2\.0/24' <<< "$rules"
is "an attached IPv6 network is blocked" grep -qE 'set private6 .*2001:db8:1::/64' <<< "$rules"
is "allows DNS at an IPv4 server" has "$rules" "ip daddr 127.0.0.53 meta l4proto { tcp, udp } th dport 53 accept"
is "allows DNS at an IPv6 server" has "$rules" "ip6 daddr fe80::1 meta l4proto { tcp, udp } th dport 53 accept"
line_of() { grep -nF -- "$1" <<< "$rules" | sed -n 1p | cut -d: -f1; }
is "Azure's platform address is blocked" grep -qE 'set private4 .*[{,]168\.63\.129\.16,' <<< "$rules"
is "answers on this machine come from AGENT_PORTS only" eq "$(grep 'ct direction reply' <<< "$rules" | sed 's/^ *//')" 'ct direction reply oifname != "lo" counter name blocked_inbound reject with icmpx type admin-prohibited
ct direction reply tcp sport 28000-28099 accept
ct direction reply counter name blocked_inbound reject with icmpx type admin-prohibited'
is "exceptions come before the blocks" test "$(line_of 'dport 28000-28099 accept')" -lt "$(line_of 'oifname "lo" counter name blocked_machine')"
is "the blocks come before the internet" test "$(line_of 'ip6 daddr @private6')" -lt "$(grep -nxF '    accept' <<< "$rules" | cut -d: -f1)"
# shellcheck disable=SC2034 # read by render_nft
AGENT_PORTS="" ALLOW="192.168.1.20:5000 [fd12::20]:53/udp" INTERNET_PORTS="80 443"
rules=$(render_nft 4242 "" "")
is "no AGENT_PORTS, no rule for them" not grep -q 'daddr 127.0.0.1' <<< "$rules"
is "no AGENT_PORTS, no answers at all" not grep -qE 'ct direction reply .*accept' <<< "$rules"
is "ALLOW, IPv4" has "$rules" "ip daddr 192.168.1.20 tcp dport 5000 accept"
is "ALLOW, IPv6 and udp" has "$rules" "ip6 daddr fd12::20 udp dport 53 accept"
is "a list of internet ports" has "$rules" "th dport { 80,443 } accept"
is "and nothing else" not grep -qx '    accept' <<< "$rules"

echo "--- units"
load_conf "$ROOT/sandbox.conf"
same() { sed -n '/^KillMode/,$p' <<< "$1"; }
is "the check looks from the same sandbox a run gets" eq "$(same "$(render_unit check)")" "$(same "$(render_unit run)")"
is "a run gets the DNS settings as files, never a folder with sockets in it" not grep -qE '^BindReadOnlyPaths=.*/run/systemd/resolve( |$)' <<< "$(render_unit run)"
DNS_SERVERS="192.0.2.53 fd00::53"
is "with DNS_SERVERS a run's resolv.conf names them" eq "$(render_resolv | grep -v '^#' | paste -sd ' ' -)" "nameserver 192.0.2.53 nameserver fd00::53"
is "and the run sees that file" has "$(render_unit run)" "BindReadOnlyPaths=/etc/agent-sandbox/resolv.conf:/"
OWNER=dev
is "the sudo rule names one command" eq "$(render_sudoers | grep -v '^#')" "dev ALL=(root) NOPASSWD: /usr/local/lib/agent-sandbox/run"
is "sizes" eq "$(to_bytes 512M) $(to_bytes 4G)" "536870912 4294967296"

mkdir -p "$T/loose/a"
chmod 755 "$T/loose/a"
is "a folder above a path that isn't root's alone is found, also when the path isn't there yet" eq "$(loose_folders "$T/loose/a/b/c" | grep -xF -e "$T/loose" -e "$T/loose/a" | paste -sd ' ' -)" "$T/loose $T/loose/a"
is "and root's own folders aren't" eq "$(loose_folders /proc/sys/kernel/x)" ""
for x in @keyring io_uring_setup io_uring_enter io_uring_register; do is "a run can't call $x" grep -qE "^SystemCallFilter=~(.* )?$x( |$)" <<< "$(render_unit run)"; done

echo "--- a run's git work, without the sandbox"
git config --global user.name Test
git config --global user.email test@example.invalid
git config --global init.defaultBranch main
repo=$T/repo
git init -q "$repo"
(cd "$repo" && echo 1 > a && git add . && git commit -qm one && git checkout -qb feat/x)
base=$(git -C "$repo" rev-parse HEAD)
session_test() { # SCRIPT: runs lib/session twice, as the unit does; the result is $T/box/.sandbox/result.bundle
  chmod -R u+rwx "$T/box" 2>/dev/null
  rm -rf "$T/box" "$T/in"
  mkdir "$T/box" "$T/in"
  git -C "$repo" bundle create --quiet "$T/in/repo.bundle" refs/heads/feat/x
  printf %s feat/x > "$T/in/branch"
  printf %s "$base" > "$T/in/base"
  printf '%s\n' "KEY='a b'" 'not a variable' > "$T/in/env"
  printf '%s\0' bash -c "$1" > "$T/in/command"
  env HOME="$T/box" GIT_CONFIG_GLOBAL="$T/box/.gitconfig" SESSION_IN="$T/in" SESSION_TEMPLATE="$ROOT/home" "$ROOT/lib/session" run
  env HOME="$T/box" GIT_CONFIG_GLOBAL="$T/box/.gitconfig" SESSION_IN="$T/in" SESSION_TEMPLATE="$ROOT/home" "$ROOT/lib/session" collect
}
result=$T/box/.sandbox/result.bundle
# shellcheck disable=SC2016 # for the run's shell
out=$(session_test 'echo "key=$KEY remotes=$(git remote) branch=$(git branch --show-current)"; echo 2 > b; git add .; git commit -qm two')
is "the command gets the branch, its variables and no remote" has "$out" "key=a b remotes= branch=feat/x"
is "new commits are packed" has "$out" "packed 1 new commit"
is "and accepted" check_bundle "$repo" "$result" feat/x "$base"
is "on their own ref" eq "$(git -C "$repo" show refs/agent-sandbox/feat/x:b)" 2
is "the owner's branch stays" eq "$(git -C "$repo" rev-parse feat/x)" "$base"
session_test 'true' >/dev/null
is "no commits, no bundle" not test -e "$result"
session_test 'git checkout -qb other; echo 3 > c; git add .; git commit -qm three' >/dev/null
is "commits on another branch aren't given back" not test -e "$result"

# git settings of the run's own repo and home that name a program
# shellcheck disable=SC2016 # for the run's shell
session_test 'printf "#!/bin/sh\ntouch \"%s/planted-ran\"\n" "$HOME" > ~/planted; chmod +x ~/planted
  for k in core.fsmonitor core.pager core.sshCommand core.alternateRefsCommand uploadpack.packObjectsHook diff.external; do git config $k ~/planted; git config --global $k ~/planted; done
  git config filter.x.clean ~/planted; echo "* filter=x" > .git/info/attributes
  for h in reference-transaction post-commit post-index-change; do cp ~/planted .git/hooks/$h; done
  echo 5 > e; git -c core.fsmonitor= -c core.hooksPath=/dev/null -c filter.x.clean=cat add e; git -c core.fsmonitor= -c core.hooksPath=/dev/null commit -qm five; git config --global core.hooksPath ~/work/.git/hooks; rm -f ~/planted-ran' >/dev/null 2>&1
is "collecting starts no program that the run's git settings name" not test -e "$T/box/planted-ran"
is "the plant is real: git status there starts it" bash -c 'cd "$1/work" && HOME=$1 git status >/dev/null 2>&1; test -e "$1/planted-ran"' _ "$T/box"
is "and the commit is still collected" check_bundle "$repo" "$result" feat/x "$base"

echo "--- bundles that must be refused"
refused() { # TEXT EXPECTED BUNDLE BRANCH BASE
  local out before after
  before=$(git -C "$repo" for-each-ref)
  out=$(check_bundle "$repo" "$3" "$4" "$5" 2>&1) && { fails=$((fails + 1)); echo "FAIL  $1: accepted"; return; }
  after=$(git -C "$repo" for-each-ref)
  is "$1" has "$out" "$2"
  is "$1: no ref changed" eq "$before" "$after"
}
echo garbage > "$T/garbage"
refused "a file that isn't a bundle" "REFUSED: not a git bundle" "$T/garbage" feat/x "$base"
session_test 'git commit -q --amend -m rewritten' >/dev/null
refused "rewritten history" "REFUSED: the run rewrote history" "$result" feat/x "$base"
session_test 'echo 4 > d; git add .; git commit -qm four' >/dev/null
refused "another branch than the one handed over" "REFUSED: the bundle must hold" "$result" main "$base"
refused "a repo the run didn't start from" "REFUSED: this repo doesn't have the commit" "$result" feat/x "$(printf '%040d' 1)"
git -C "$T/box/work" bundle create --quiet "$T/two" "$base..feat/x" "$base..HEAD"
refused "more than one ref" "REFUSED: the bundle must hold" "$T/two" feat/x "$base"
head -c "$(($(stat -c %s "$result") - 30))" "$result" > "$T/cut"
refused "a damaged bundle" "REFUSED: git found broken" "$T/cut" feat/x "$base"
# a tree with an entry named .git: checking it out could overwrite the repo's own settings
# shellcheck disable=SC2016 # for the run's shell
session_test 'b=$(echo x | git hash-object -w --stdin); t=$(printf "100644 blob $b\tconfig\n" | git mktree); t=$(printf "040000 tree $t\t.git\n" | git mktree)
  git update-ref refs/heads/feat/x "$(git commit-tree -p HEAD -m bad "$t")"' >/dev/null
refused "a commit that carries a .git folder" "REFUSED: git found broken or dangerous" "$result" feat/x "$base"

echo "--- commits that can't be stored"
session_test 'echo 6 > f; git add .; git commit -qm six' >/dev/null
mkdir -p "$repo/.git/refs/agent-sandbox/feat"
touch "$repo/.git/refs/agent-sandbox/feat/x.lock"
refused "a locked ref" "REFUSED: the commits couldn't be stored" "$result" feat/x "$base"
rm -f "$repo/.git/refs/agent-sandbox/feat/x.lock"
git -C "$repo" update-ref -d refs/agent-sandbox/feat/x
git -C "$repo" update-ref refs/agent-sandbox/feat/x/old "$base"
refused "a ref that is in the way" "REFUSED: the commits couldn't be stored" "$result" feat/x "$base"
git -C "$repo" update-ref -d refs/agent-sandbox/feat/x/old

echo "--- what the owner is told to read"
session_test 'mkdir -p .github/workflows; echo x > .github/workflows/ci.yml; ln -s /etc/passwd link; echo y > plain; git add .; git commit -qm files' >/dev/null
out=$(check_bundle "$repo" "$result" feat/x "$base")
is "a CI file is pointed out" has "$out" "  .github/workflows/ci.yml"
is "a symlink is pointed out" has "$out" "  link"
is "a plain file isn't" not grep -q '  plain' <<< "$out"
# shellcheck disable=SC2016 # for the run's shell
session_test 'mkdir -p .github/workflows é; echo x > .github/workflows/é.yml; echo x > é/CLAUDE.md; echo x > é/package.json; echo x > "$(printf "tab\there")"; echo x > GEMINI.md
  printf x > "$(printf "a\033]0;title\007\nb")"; ln -s /etc "$(printf "l\033[2Jink")"; echo x > makefile; git add .; git commit -qm odd' >/dev/null
out=$(check_bundle "$repo" "$result" feat/x "$base")
for x in '.github/workflows/' /CLAUDE.md /package.json GEMINI.md makefile; do is "pointed out with odd names around: $x" grep -qE "^  .*$x" <<< "$out"; done
is "a symlink with an odd name is pointed out" has "$out" "  l^[[2Jink"
is "no control characters in the list" eq "$(LC_ALL=C tr -d '\011\012\040-\176' <<< "$out" | wc -c)" 0
is "logs come without control characters, and with their text" eq "$(printf 'a\tb\nc\033]52;c;eA==\007\r\302\233é' | plain_text)" "$(printf 'a\tb\nc]52;c;eA==é')"
is "logs: taking one control character out doesn't put another together" eq "$(printf 'a\302\302\233\2332Jb \302\240 \302\251' | plain_text)" "$(printf 'a2Jb \302\240 \302\251')"

printf '#!/bin/sh\ntouch %s/hook-ran\n' "$T" > "$repo/.git/hooks/reference-transaction"
chmod +x "$repo/.git/hooks/reference-transaction"
check_bundle "$repo" "$result" feat/x "$base" >/dev/null
is "no hook runs during the check" not test -e "$T/hook-ran"

# a submodule that the repo itself tells git to leave out of every diff
printf '[submodule "m"]\n\tpath = m\n\turl = https://example.invalid/m\n\tignore = all\n' > "$repo/.gitmodules"
git -C "$repo" add .gitmodules
git -C "$repo" update-index --add --cacheinfo "160000,$(printf '%040d' 1),m"
git -C "$repo" commit -qm submodule
base=$(git -C "$repo" rev-parse HEAD)
session_test "git update-index --cacheinfo 160000,$(printf '%040d' 2),m; git commit -qm moved" >/dev/null
is "a submodule that moved is pointed out, also with ignore = all" grep -qx "  m" <<< "$(check_bundle "$repo" "$result" feat/x "$base")"

echo "--- the promises are the same everywhere"
order=$(sed -n 's/^ORDER="\(.*\)"$/\1/p' "$ROOT/check" | tr ' ' '\n' | sort)
# shellcheck disable=SC2016 # the backticks are Markdown
is "README.md lists the promises check knows" eq "$(sed -n 's/^| `\([a-z-]*\)` |.*/\1/p' "$ROOT/README.md" | sort)" "$order"
for p in $order; do is "live.sh attacks or tests $p" grep -qE "(is|attempt|exits|notices) $p " "$ROOT/tests/live.sh"; done

printf '\n%s passed, %s failed\n' "$passes" "$fails"
[ "$fails" = 0 ]
