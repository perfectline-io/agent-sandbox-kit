#!/bin/bash
# Fails when a private name or address of the people who wrote this is in the files. The kit grew out of a
# private setup, and nothing of that setup belongs here.
#   tests/scrub.sh [DIR]
set -uo pipefail
cd "${1:-$(dirname "${BASH_SOURCE[0]}")/..}" || exit 2
company='perfect''line'         # written in two halves, so this file passes its own check
product='Perfect''Line Sandbox'
names='eth''an|jer''emy'
queue='(^|[^a-z])ti''x([^a-z]|$)'
found=0

report() { [ -z "$2" ] || { printf '%s:\n%s\n' "$1" "$2"; found=1; }; }
files() { if git rev-parse --git-dir >/dev/null 2>&1; then git ls-files -co --exclude-standard; else find . -type f -not -path './.git/*'; fi; }

while IFS= read -r f; do
  [ -f "$f" ] || continue
  report "a name in the path" "$(grep -iE "$company|$names|$queue" <<< "$f")"
  report "a personal name in $f" "$(grep -niE "$names" "$f")"
  report "an internal tool in $f" "$(grep -niE "$queue" "$f")"
  # the company may appear in the licence, inside links and in the product's own name, written exactly so
  [ "$f" = LICENSE ] || report "the company in $f" "$(sed -E "s#https?://[^ )>]*##g; s#$product##g" "$f" | grep -ni "$company")"
  # 100.64.0.0/10 as a range is fine, and so is the made-up address the probe tries. Others may be real.
  report "a VPN address in $f" "$(sed -E 's#100\.64\.0\.0/10|100\.127\.255\.254##g' "$f" | grep -nE '(^|[^0-9.])100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.[0-9]+\.[0-9]+')"
done < <(files)

[ "$found" = 0 ] || exit 1
echo "scrub: nothing private found"
