#!/bin/sh
# Builds coralogix-roi-hooks.zip from this folder and the hook scripts in ../hooks.
set -eu
cd "$(dirname "$0")"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cp -R .claude-plugin hooks README.md "$tmp/"
mkdir "$tmp/scripts"
cp ../hooks/claude.sh ../hooks/claude.ps1 "$tmp/scripts/"
chmod 755 "$tmp/scripts/claude.sh"
rm -f coralogix-roi-hooks.zip
(cd "$tmp" && zip -qrX - .claude-plugin hooks scripts README.md) > coralogix-roi-hooks.zip
