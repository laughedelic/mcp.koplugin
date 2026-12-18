#!/bin/sh
# Builds the ZIP to upload to the ChatGPT plugin directory
# (platform.openai.com > Plugins). It holds chatgpt/plugin.json with the
# version from _meta.lua, chatgpt/mcp.json, the skills in chatgpt/skills
# and the icon as assets/logo.png.
# Usage: scripts/build-chatgpt-plugin.sh [output.zip]
set -eu
cd "$(dirname "$0")/.."
version=$(sed -n 's/.*version = "\([0-9][0-9.]*\)".*/\1/p' _meta.lua)
[ -n "$version" ] || { echo "No version in _meta.lua" >&2; exit 1; }
out=${1:-dist/koreader-chatgpt-plugin-$version.zip}
case "$out" in /*) ;; *) out="$PWD/$out" ;; esac
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/assets" "$(dirname "$out")"
sed "s/\"version\": \"[^\"]*\"/\"version\": \"$version\"/" chatgpt/plugin.json > "$work/plugin.json"
cp chatgpt/mcp.json "$work/mcp.json"
cp -R chatgpt/skills "$work/skills"
cp assets/icon.png "$work/assets/logo.png"
rm -f "$out"
(cd "$work" && zip -q -r "$out" plugin.json mcp.json skills assets)
echo "$out"
