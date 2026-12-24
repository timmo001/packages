#!/usr/bin/env bash

# Lists, and with DELETE=true deletes, the stored files of Arch packages that are
# no longer allowlisted or listed in the database.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/lib/common.sh"

for command in aws jq tar; do
  require_command "$command"
done

: "${BUCKET:?Set BUCKET}"
: "${PACKAGES:?Set PACKAGES}"

repository="$(config_value '.repository')"
architecture="$(config_value '.architectures[0]')"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

list_keys() {
  aws s3api list-objects-v2 --bucket "$BUCKET" --prefix "$architecture/" \
    --output json | jq -r '.Contents[]?.Key'
}

aws s3api get-object --bucket "$BUCKET" \
  --key "$architecture/$repository.db" "$work/database" >/dev/null
tar -tf "$work/database" > "$work/entries"
list_keys > "$work/keys"
printf 'Stored objects:\n'
cat "$work/keys"

: > "$work/selected"
read -r -a names <<< "$PACKAGES"
for name in "${names[@]}"; do
  [[ "$name" =~ ^[a-z0-9][a-z0-9._+-]*$ ]] || {
    printf 'Invalid package name: %s\n' "$name" >&2
    exit 1
  }
  jq -e --arg name "$name" '.packages | has($name) | not' \
    "$PACKAGE_CONFIG" >/dev/null || {
    printf 'Package is still allowlisted: %s\n' "$name" >&2
    exit 1
  }
  pattern="${name//./\\.}"
  pattern="${pattern//+/\\+}"
  # pkgver and pkgrel have no hyphens, so foo never matches foo-git's files.
  entry="^$pattern-[^-]+-[^-]+/"
  if grep -qE "$entry" "$work/entries"; then
    printf 'Package is still in the database: %s\n' "$name" >&2
    exit 1
  fi
  object="^$architecture/$pattern-[^-/]+-[^-/]+-($architecture|any)\.pkg\.tar\.zst(\.sig)?$"
  grep -E "$object" "$work/keys" >> "$work/selected" || true
done

printf '\nSelected objects:\n'
cat "$work/selected"

if [[ "${DELETE:-false}" != true ]]; then
  printf '\nDry run: nothing deleted\n'
  exit 0
fi

while IFS= read -r key; do
  aws s3api delete-object --bucket "$BUCKET" --key "$key" >/dev/null
  printf 'Deleted %s\n' "$key"
done < "$work/selected"

printf '\nStored objects after deletion:\n'
list_keys
