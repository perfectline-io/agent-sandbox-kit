# Security

## Report a problem

Use "Report a vulnerability" in the Security tab of this repository on GitHub. Please don't open a public issue for a way out of the sandbox. Say which promise in the README breaks, on which Ubuntu version, and the commands that show it. A failing case for `tests/live.sh` is the best report there is.

This is a small project without a security team, so there is no guaranteed response time.

## What counts

A run that breaks a promise in the README's table, an owner who gets more than the one root script through the kit, a bundle that gets past the check in `agent-sandbox result`, and an uninstall that leaves something behind. The points under "Not stopped" in [THREATS.md](THREATS.md) are known limits, but tell us if one is worse than it says.

## Supported versions

The latest version on `main`, on Ubuntu 24.04 and 26.04.
