#!/bin/zsh
# Fails if personal data (paths, emails, seat names, org ids) is found in the
# tracked sources — this repo is meant to be public. Run by build-app.sh.
set -uo pipefail
cd "$(dirname "$0")/.."
PATTERNS='justinperea|goodmachines|gmail|rebeca|research@|socials@|jp@|user_01'
HITS=$(grep -rniE "$PATTERNS" Sources Tests scripts AGENTS.md implementation-notes.md README.md 2>/dev/null \
       | grep -v 'check-no-personal-data.sh')
if [[ -n "$HITS" ]]; then
  echo "personal data found in repo:" >&2
  echo "$HITS" >&2
  exit 1
fi
exit 0
