#!/bin/zsh
# Installs to ~/Applications/NotchUsage.app.
set -euo pipefail
cd "$(dirname "$0")/.."
./scripts/build-app.sh
mkdir -p "$HOME/Applications"
rm -rf "$HOME/Applications/NotchUsage.app"
cp -R build/NotchUsage.app "$HOME/Applications/NotchUsage.app"
echo "installed ~/Applications/NotchUsage.app"
