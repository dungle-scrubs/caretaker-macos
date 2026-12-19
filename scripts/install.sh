#!/bin/sh
# Install a user-local bundle. Preserve any existing copy.
set -eu
cd "$(dirname "$0")/.."
dest="${1:-$HOME/Applications}/Caretaker-macOS.app"
case "$dest" in
    /*) ;;
    *) echo "Expected an absolute installation directory." >&2; exit 2 ;;
esac
if [ -e "$dest" ] || [ -L "$dest" ]; then
    echo "Already exists: $dest" >&2
    exit 1
fi
sh scripts/build-app.sh
mkdir -p "$(dirname "$dest")"
mkdir "$dest"
ditto .build/Caretaker.app "$dest"
codesign --verify --strict "$dest"
printf 'Installed %s\n' "$dest"
