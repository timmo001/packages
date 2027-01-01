#!/usr/bin/env bash
# Checks the public RPM or APT repository: the signed metadata verifies with
# the published key, lists exactly the active packages of the signed recovery
# manifest, and every active package matches its manifest checksum.
# Usage: health-check-packages.sh <rpm|deb>

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/lib/common.sh"

format="${1:-}"
[[ "$format" == rpm || "$format" == deb ]] || {
  printf 'Usage: %s <rpm|deb>\n' "$0" >&2
  exit 2
}

for command in curl gpg gzip jq sha256sum; do require_command "$command"; done
verify_public_key

hostname="$(config_value '.hostname')"
repository="$(config_value '.repository')"
root_path="$(format_value "$format" path)"
architecture="$(format_value "$format" architecture)"
base_url="https://$hostname/$root_path"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# A download that stalls is dropped and tried again
fetch() {
  curl -fsS --connect-timeout 10 --speed-limit 1024 --speed-time 30 \
    --retry 3 --retry-delay 2 --retry-all-errors "$@"
}

fetch "https://$hostname/timmo-arch-repo.asc" -o "$work/key.asc"
cmp -s "$work/key.asc" "$(public_key_file)" || { printf 'Published key differs from Git source\n' >&2; exit 1; }
export GNUPGHOME="$work/gnupg"
mkdir -m 0700 "$GNUPGHOME"
gpg --batch --import "$work/key.asc" >/dev/null 2>&1

fetch "$base_url/recovery/current.json" -o "$work/current.json"
fetch "$base_url/recovery/current.json.sig" -o "$work/current.json.sig"
verify_signature "$work/current.json.sig" "$work/current.json"
jq -e \
  --arg repository "$repository" --arg format "$format" \
  --arg architecture "$architecture" --arg fingerprint "$(normalised_fingerprint)" '
  .schemaVersion == 1 and
  .repository == $repository and
  .format == $format and
  .architecture == $architecture and
  .signingFingerprint == $fingerprint and
  all(.packages[];
    (.name | test("^[a-z0-9@_+][a-z0-9@._+-]*$")) and
    (.filename | test("^[A-Za-z0-9._+@/-]+$")) and
    (.filename | contains("..") | not) and
    (.sha256 | test("^[a-f0-9]{64}$")) and
    (.sourceSha | test("^[a-f0-9]{40}$")))
' "$work/current.json" >/dev/null || {
  printf 'Recovery manifest is invalid\n' >&2
  exit 1
}

listed="$work/listed"
case "$format" in
  rpm)
    fetch "$base_url/$repository.repo" -o /dev/null
    repodata="$base_url/$architecture/repodata"
    fetch "$repodata/repomd.xml" -o "$work/repomd.xml"
    fetch "$repodata/repomd.xml.asc" -o "$work/repomd.xml.asc"
    verify_signature "$work/repomd.xml.asc" "$work/repomd.xml"
    IFS=$'\t' read -r primary_sha256 primary_href < <(awk '
      /<data type="primary">/ { primary = 1 }
      primary && /<checksum type="sha256">/ {
        sub(/.*<checksum type="sha256">/, ""); sub(/<.*/, ""); checksum = $0
      }
      primary && /<location href="/ {
        sub(/.*<location href="/, ""); sub(/".*/, ""); print checksum "\t" $0; exit
      }
    ' "$work/repomd.xml")
    [[ "$primary_href" =~ ^repodata/[A-Za-z0-9._-]+$ ]] || {
      printf 'Unexpected primary metadata location: %s\n' "$primary_href" >&2
      exit 1
    }
    fetch "$base_url/$architecture/$primary_href" -o "$work/primary.gz"
    [[ "$(sha256_file "$work/primary.gz")" == "$primary_sha256" ]] || {
      printf 'Primary metadata checksum mismatch\n' >&2
      exit 1
    }
    gzip -dc "$work/primary.gz" \
      | sed -n 's|.*<location href="\([^"]*\)".*|\1|p' \
      | sed "s|^|$architecture/|" | sort > "$listed"
    ;;
  deb)
    fetch "$base_url/$repository.sources" -o /dev/null
    suite="$(format_value deb suite)"
    component="$(format_value deb component)"
    dist="$base_url/dists/$suite"
    fetch "$dist/InRelease" -o "$work/InRelease"
    fetch "$dist/Release" -o "$work/Release"
    fetch "$dist/Release.gpg" -o "$work/Release.gpg"
    verify_signature "$work/Release.gpg" "$work/Release"
    gpg --batch --quiet --output "$work/InRelease.content" --decrypt "$work/InRelease" 2>/dev/null || {
      printf 'InRelease signature is invalid\n' >&2
      exit 1
    }
    # Extracting a clearsigned message drops the final newline, which command
    # substitution ignores
    [[ "$(< "$work/InRelease.content")" == "$(< "$work/Release")" ]] || {
      printf 'InRelease and Release differ\n' >&2
      exit 1
    }
    packages_index="$component/binary-$architecture/Packages"
    expected_sha256="$(awk -v path="$packages_index" '
      /^SHA256:/ { section = 1; next }
      /^[^ ]/ { section = 0 }
      section && $3 == path { print $1; exit }
    ' "$work/Release")"
    fetch "$dist/$packages_index" -o "$work/Packages"
    [[ -n "$expected_sha256" && "$(sha256_file "$work/Packages")" == "$expected_sha256" ]] || {
      printf 'Packages index checksum mismatch\n' >&2
      exit 1
    }
    sed -n 's/^Filename: //p' "$work/Packages" | sort > "$listed"
    ;;
esac

jq -r '.packages[] | select(.active) | .filename' "$work/current.json" | sort > "$work/active"
cmp -s "$listed" "$work/active" || {
  printf 'Repository metadata differs from active recovery manifest\n' >&2
  exit 1
}

while IFS=$'\t' read -r filename sha256; do
  fetch "$base_url/$filename" -o "$work/package"
  [[ "$(sha256_file "$work/package")" == "$sha256" ]] || {
    printf 'Package checksum mismatch: %s\n' "$filename" >&2
    exit 1
  }
done < <(jq -r '.packages[] | select(.active) | [.filename,.sha256] | @tsv' "$work/current.json")

printf 'Public %s repository health check passed\n' "$format"
