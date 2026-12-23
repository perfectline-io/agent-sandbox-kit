# PerfectLine Sandbox

An agent sandbox for your own server. It turns an Ubuntu machine into a place where coding agents run in an account of their own, with a ceiling on CPU, memory, processes and time, limits on what they reach over the network, and a wipe after every run. It is plain Linux: one account, four systemd units, one nftables table and some bash. You can read all of it in an afternoon, and you should before you trust it.

**Status: version 1.** The promises below are tested on fresh Ubuntu 24.04 and 26.04 machines by [the CI workflow](.github/workflows/ci.yml). Look at its latest run before you rely on any of them. Nobody outside the project has reviewed the kit's security yet.

## What a run looks like

```
cd my-repo
agent-sandbox start --env ~/.agent.env -- claude -p "fix the failing test and commit"
agent-sandbox wait
agent-sandbox logs
agent-sandbox result     # checks the commits, stores them as refs/agent-sandbox/<branch>
git log -p main..refs/agent-sandbox/main
git merge refs/agent-sandbox/main
agent-sandbox clean      # needed before the next run
```

A run is any command. It gets a copy of your current branch as a git bundle, works in `~/work` of its own account, and has no remote and no credentials but the variables you hand it. Its commits come back as a bundle. `result` checks that bundle in a scratch repo and never touches your branch, your files or a remote: you read the commits and merge them.

## What it promises

Each promise has a name. `check` prints PASS or FAIL for each one on your machine, and `tests/live.sh` tests each one in CI. Where the table says "attacked", the test tries to break the promise from inside a run, then switches the protection off and expects the same attempt to get through, so a test that can't notice a missing protection fails too.

| Promise | What it means | How CI tests it |
|---|---|---|
| `owner-files` | A run sees nothing in `/home` or `/root`, even files that are open to everyone. | Attacked: reads a world-readable file in the owner's home. |
| `read-only-system` | A run can write only in its own home and in temp folders that are private to it. | Attacked: writes in a folder outside its home that is open to all. |
| `no-privileges` | A run can't become root or another user: no sudo, no setuid programs, no user namespaces. | Attacked: runs a setuid-root program. Also tries sudo, `systemd-run` and `unshare`, without an off test. |
| `other-processes` | A run doesn't see other accounts' processes. | Attacked: looks for process 1. |
| `host-sockets` | A run finds no socket in `/run`: not Docker's, not D-Bus's, not the DNS service's. | Attacked: connects to a planted socket and to the DNS service's, both open to all. |
| `no-login` | Nobody logs in as the account: no password, no shell, no other groups, and SSH refuses it. | Attacked over SSH with a key planted in the account's home. |
| `machine-ports` | On this machine a run reaches DNS and its own `AGENT_PORTS`, and no other port, whichever of the machine's addresses it uses. | Attacked: `127.0.0.1`, `::1` and the LAN address, and a VM socket, which no network rule would see, made through io_uring. |
| `private-networks` | A run reaches no private range (LAN, VPN, Tailscale), no cloud metadata address, and no network the machine is directly attached to, over IPv4 and IPv6. | Attacked: a second machine on a test LAN, at a private and a public address, each in IPv4 and IPv6, and once each over UDP and MPTCP. The other ranges are only probed by `check`. |
| `no-inbound` | Other machines can't connect to a TCP server inside a run. Programs on this machine can only on `AGENT_PORTS`, so a run can't pose as your database while that is down. | Attacked: the second machine and the owner call servers in a run, on a port inside `AGENT_PORTS` and one outside. |
| `internet-works` | DNS and the public internet work, and a run reaches its own servers on `AGENT_PORTS`. | A run fetches a public page, and a page from itself. |
| `memory-cap` | A run and all it starts share `MEMORY_MAX`, without swap. The process that goes over is killed, and the rest goes on. | Attacked: takes 600 MB with a cap of 256 MB. |
| `cpu-cap` | They share `CPU_QUOTA`. | Attacked: two busy loops with a cap of half a thread. |
| `process-cap` | They share `TASKS_MAX` processes and threads. | Attacked: starts 300 with a cap of 100. |
| `time-limit` | A run is told to stop at `TIME_LIMIT` and killed 30 seconds later, detached processes included. The kit then packs its commits, for 30 seconds at most, without starting any program of the run. | Attacked: ignores the signal, detaches a process, and plants a program in its git settings. |
| `one-run` | One run at a time. | Starts a second one. `check` can't try this; its PASS only means that the scripts are unchanged. |
| `wiped` | After `clean`, the account has no process, file, cron job, `at` job, shared memory, kernel keyring or core dump left on the machine. `clean` looks again after wiping, and if anything is left, no run starts. | Leaves all of these behind, with the sandbox on and with it off, and searches the whole disk without the kit's code. Attacked: hands data to the next run through a kernel keyring, and crashes to leave a core dump. Also leaves a file that can't be removed, and a stray process. |
| `narrow-sudo` | The kit lets the owner run one root-owned script as root, and nothing else. | As an owner with no other rights, tries to run another command and to become the account. |
| `kit-files` | Only root can change the kit's files or the folders they are in, all the way up. The install refuses otherwise, and `check` notices when that or a file was changed. | Gives a folder above the scripts to someone else and expects a refusal. Changes a script, opens a folder above it, and expects FAIL. |

The check of a run's commits (`result`) is tested in `tests/unit.sh`: it refuses rewritten history, damaged bundles, extra branches and commits that carry a `.git` folder, it says so when it can't store the commits, and it points out CI files, agent instructions, build scripts, symlinks and submodules.

## What it does not protect from

- **Sending data out.** A run has the internet. Whatever it can read, which is your repo with the branch's history and the variables you give it, it can send to any public site. `INTERNET_PORTS` can narrow the ports but not the sites.
- **Bad code in the result.** The check looks at the shape of the commits, not at what they do. Read them before you merge, build or open them.
- **Filling the disk.** There is no disk quota. The wipe gives the space back, but a run can fill the disk while it goes.
- **Reading the system.** Files that every account may read outside `/home`, `/root`, `/run` and `HIDE` are readable, `/etc` and `/opt` for example.
- **Holes in the kernel, systemd or nftables.** A run shares the kernel with your machine. For code you believe is hostile, use a virtual machine.

[THREATS.md](THREATS.md) has the full list, with what is untested.

## Set up

You need Ubuntu 24.04 or newer (systemd 255 or newer), root, and the packages `nftables`, `git` and `sudo`. Install the agent itself for the whole machine, in `/usr/local/bin` or `/opt`: a run can't see programs in your home.

```
sudo ./install.sh --dry-run     # prints every file and command, changes nothing
sudo ./install.sh
sudo /usr/local/lib/agent-sandbox/check
```

The settings are in one file, [sandbox.conf](sandbox.conf), with a line on each. After the install, edit `/etc/agent-sandbox/sandbox.conf` and run `sudo ./install.sh` again. Run `check` after every change and after every system upgrade.

`--env FILE` takes `KEY=value` lines. Use an API key made for this purpose, with a spending limit, because the run can read it. Check your provider's terms before you use a personal subscription for unattended runs.

`agent-sandbox logs` leaves out control characters, because a run could use them to rewrite what your terminal shows. Read the raw text with `journalctl -u agent-sandbox-run.service` only if you trust it.

## The network default, and why

A home server's real risk is what listens on it and around it without a password: databases, dashboards, model servers, the router's admin page, cameras. So by default a run reaches the public internet and DNS, and nothing on the machine or in private networks. Two details matter at home:

- Home networks give every device a public IPv6 address, so a list of private ranges doesn't cover the LAN. At the start of each run the kit also blocks every network the machine is directly attached to.
- Test suites start servers on `127.0.0.1`, which the block would break. A run may use ports 28000 to 28099 there, and finds the range in `$AGENT_PORTS`. Tests that insist on another port fail with "No route to host".

`ALLOW` opens single addresses, `BLOCK` closes more, and `INTERNET_PORTS=none` closes the internet.

## What is not in it

- **Docker inside a run.** It needs privileges the sandbox takes away.
- **io_uring inside a run.** It gets around the limit on socket types, so the calls are refused. Most programs then use the ordinary calls by themselves.
- **A queue, several runs at once, or a scheduler.** One run at a time keeps the wipe simple to check.

## `run-limited`

A second, separate command for your own work: `run-limited -c 4 -m 6G -t 30min npm test` puts a ceiling on one command. It limits resources only, not files or network.

## Uninstall

```
sudo ./install.sh --remove
```

It ends a run that is going, wipes the account and removes only what the install made, from the list in `/etc/agent-sandbox/manifest`. Fetch a result you want first. Log lines of past runs stay in the system journal. CI compares the machine's accounts, configuration, units and firewall tables before and after.

## How it is built

| File | What it does |
|---|---|
| `install.sh` | Makes and removes everything. `--dry-run` shows it first. |
| `sandbox.conf` | The settings. |
| `lib/common.sh` | Reads the settings, and holds the text of every generated file: units, network rules, sudo and SSH rules. **Start reading here.** |
| `lib/run` | Runs as root through the sudo rule: start, status, stop, result, clean. |
| `lib/session` | Runs as the sandbox account: unpacks the repo, becomes your command, packs the commits. |
| `lib/net-rules` | Loads the network rules. |
| `lib/probe`, `check` | The look from inside, and the verdict per promise. |
| `bin/agent-sandbox` | The command you use, with the check of a run's commits. Runs as you. |
| `bin/run-limited` | A ceiling for one command. |
| `tests/unit.sh` | Safe anywhere. |
| `tests/live.sh` | The attacks. **For a throwaway machine only.** |

MIT licence, see [LICENSE](LICENSE). Report a security problem as [SECURITY.md](SECURITY.md) says.
