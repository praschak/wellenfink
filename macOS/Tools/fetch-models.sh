#!/bin/bash
# Fetch only the data artifacts specified in this checkout. No API token required.
set -euo pipefail
cd "$(dirname "$0")/.."
case "${1:---all}" in
    --app) names=(mpascnet) ;;
    --all) names=(mpascnet apollo) ;;
    *) echo 'Usage: Tools/fetch-models.sh [--app|--all]' >&2; exit 2 ;;
esac
base=https://github.com/praschak/wellenfink/releases/download/models-v1
tmp=$(mktemp -d "$PWD/Restoration/.fetch.XXXXXX")
trap 'rm -f "$tmp/apollo.safetensors" "$tmp/mpascnet.safetensors"; rmdir "$tmp"' EXIT
for name in "${names[@]}"; do
    file="$name.safetensors"
    expected=$(awk -v file="$file" '$2 == file {print $1}' ../SHA256SUMS)
    [[ "$expected" =~ ^[[:xdigit:]]{64}$ ]]
    [[ "$expected" == "$(plutil -extract archive_sha256 raw -o - "Restoration/$name-manifest.json")" ]]
    if [[ -f "Restoration/$file" && "$(shasum -a 256 "Restoration/$file" | awk '{print $1}')" == "$expected" ]]; then
        echo "$file verified"
        continue
    fi
    curl --fail --show-error --location --proto '=https' --proto-redir '=https' \
         --retry 3 --max-time 1800 --output "$tmp/$file" "$base/$file"
    (cd "$tmp"; printf '%s  %s\n' "$expected" "$file" | shasum -a 256 -c -)
    mv -f "$tmp/$file" "Restoration/$file"
done
