# Threats

What this kit assumes, what it stops, what it doesn't, and which of its claims have no test. The promises and their tests are in the table in [README.md](README.md).

## Who is trusted

- **The owner** is trusted. The owner chooses the command, the settings and the variables, and reads the result. The sudo rule gives the owner one root script, so a mistake in `lib/run` would be a way to root for the owner's account.
- **The run** is not trusted. That covers the agent, everything it downloads, and every instruction it picks up from a web page, an issue or a dependency. Assume that it tries things nobody asked for.
- **The kernel, systemd, nftables, sudo and git** are trusted. The kit is a set of settings for them.

## What the design relies on

- **Nothing of the run's own is started after the kill.** Its commits are packed through a new git repo that borrows the objects and reads none of the run's git settings.
- **The run is a system service, not a login.** Its limits are held by the system's systemd as root. The account has no systemd manager of its own, so a run can't start a unit outside its limits.
- **The wipe runs as root, from outside.** It is not a script of the same account that a leftover process could stop or fool.
- **Root never opens a path the caller chose.** Bundles and variables come in on stdin, results go out on stdout, and root reads a result with the rights of the sandbox account.
- **Network rules go by account.** The rules match the account's number, and are loaded again before every run. If they can't be loaded, the run doesn't start.

## Not stopped

- **Data sent to a public site.** The run can send out whatever it can read. DNS alone is enough for that, so `INTERNET_PORTS=none` doesn't close this either.
- **Use of your internet connection.** A run can send spam, scan or attack public addresses from your address. `INTERNET_PORTS` narrows it.
- **The variables you hand over.** The run can read and send them. Use a key with a spending limit that you can revoke.
- **A full disk.** There is no quota on the home or the temp folders.
- **The system journal.** What a run prints goes there, at a limited rate. A run can still push out older log lines of other services, and secrets it prints stay there after the wipe. Where `systemd-coredump` is installed, a run that lowers its own core limit to 0 and then crashes puts the variables of the crashed program there too.
- **Files that every account may read** outside `/home`, `/root`, `/run` and `HIDE`. Look for passwords in world-readable files in `/etc`, `/opt` and `/var`.
- **Your router's public address.** Many routers answer on their public address from inside, with the admin page or forwarded ports. It isn't a private address, so the rules let it through. Add it to `BLOCK`.
- **Other networks behind your router with public IPv6 addresses.** Only networks the machine is directly attached to are found by themselves. Add your whole IPv6 prefix to `BLOCK`.
- **A network that appears during a run.** Attached networks are looked up at the start. A VPN or an IPv6 prefix that arrives later is covered only if it is in a private range.
- **Something else that deletes the network rules during a run.** `nft flush ruleset`, or a restart of `nftables.service`, removes this table with all the others, and the run goes on without it. The next start loads it again.
- **Programs that listen in `AGENT_PORTS`.** A run reaches them. `check` fails when it finds one.
- **Ports on this machine.** A run can listen on any free port above 1023. TCP connections to it get no answer outside `AGENT_PORTS`, but your own service can't start on a port the run holds, and a program of yours that sends UDP to that port sends it to the run.
- **What your DNS server answers.** A run can ask for the names of devices on your LAN, and can reach that server's port 53.
- **Abstract Unix sockets.** These have no path, so hiding `/run` doesn't hide them. Some desktop programs use them, which is one more reason to use a machine without a desktop.
- **Hardware side channels, and load on the disk or the network.** No limits.
- **Code you merge.** Nothing in the check judges what the code does. The list of files to read first is a help, not a filter: any source file can do harm when it is built or run.
- **A bundle made to exhaust git.** Its size is limited, but a small bundle can unpack to a large amount of data on the owner's side.

## Claimed, but without a test of its own

- The ranges in the network rules apart from the ones on the test LAN. CI tries `192.168.0.0/16`, `fc00::/7` and attached public networks for real. `check` tries one address in `10.0.0.0/8`, `172.16.0.0/12`, `100.64.0.0/10` and `169.254.0.0/16`. The IPv6 ranges for NAT64, 6to4 and Teredo have no test.
- Protocols other than TCP, UDP and MPTCP, and UDP or MPTCP towards this machine.
- Extra MPTCP connections that the kernel opens by itself when the other side offers another address. Those may not carry the account's number, which the rules go by. Linux accepts no such offers by default (`ip mptcp limits`, `add_addr_accepted 0`).
- That a run can't answer other machines over UDP.
- Azure's platform address `168.63.129.16`. It is in the rules, but no attack goes there.
- The unit's settings that no attack covers: kernel logs, modules, tunables, clock, host name, devices, control groups, real-time scheduling, and socket types other than VM sockets.
- Behaviour after a reboot.
- Machines with a desktop, a VPN, Docker networks or another firewall tool. The kit's table is separate and only ever blocks more, but no test runs beside them.
- Attacks on `lib/run` through its arguments, apart from one bad branch name.
- ARM machines. CI uses x86.

## Before you use it

1. Read `lib/common.sh` and `lib/run`.
2. Run `install.sh --dry-run` and read what it prints.
3. Look for world-readable secrets: `sudo -u nobody find /etc /opt /var -type f -readable -size -100k`.
4. Add your router's public address and your IPv6 prefix to `BLOCK`.
5. Make sure nobody else on the machine uses `AGENT_PORTS`.
6. Install, then run `check`, and run it again after upgrades and network changes.
7. Make an API key for this only, with a spending limit.
