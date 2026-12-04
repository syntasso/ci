#!/usr/bin/env bash

# Fails if any of the given images still trusts a CA root that the latest
# Wolfi CA bundle no longer has.
#
# Mozilla removes a root from its trust store when the CA is compromised or
# retired, and Wolfi's ca-certificates-bundle follows it. Every image we ship
# is built on Wolfi, so a root that Wolfi has dropped but our image still has
# means the image needs a rebuild and a new release.
#
# Only /etc/ssl/certs/ca-certificates.crt is checked. Roots compiled into
# binaries, or in other bundles such as Python's certifi, are not.
#
# Usage: check-ca-trust-store.sh <image> [<image> ...]
#
# Set CA_TRUST_STORE_RESULTS_FILE to also write the results to that file as
# JSON, for tools that read the results. Writing it needs jq:
#
#   {"wolfi_image": "...", "checked_at": "...", "images": [
#     {"image": "...", "status": "ok" | "removed_roots",
#      "removed_roots": [{"subject": "CN=...", "sha256": "AB:CD:..."}]}]}
#
# Exits 1 if any image trusts a removed root. Callers that only want to record
# the result use continue-on-error.

set -euo pipefail

# sort and comm must agree on the order of lines.
export LC_ALL=C

WOLFI_IMAGE="cgr.dev/chainguard/wolfi-base:latest"
CA_BUNDLE="/etc/ssl/certs/ca-certificates.crt"
RESULTS_FILE="${CA_TRUST_STORE_RESULTS_FILE:-}"

work_dir=$(mktemp -d)
trap 'rm -rf "$work_dir"' EXIT

# One JSON object per line, one line per image. Only used when RESULTS_FILE is set.
results_lines="$work_dir/results.jsonl"
touch "$results_lines"

# Prints the CA bundle from the image.
read_ca_bundle() {
  local image=$1 container

  docker pull --quiet --platform linux/amd64 "$image" >/dev/null

  # docker create needs a command, and many of our images have none. The
  # container is never started, so any command will do.
  container=$(docker create --platform linux/amd64 "$image" unused)

  # -L follows the bundle if it is a symlink. docker cp writes a tar archive to stdout.
  docker cp -L "$container:$CA_BUNDLE" - | tar -xO

  docker rm "$container" >/dev/null
}

# Reads a PEM bundle and prints each certificate as one line of base64, sorted.
certificates_one_per_line() {
  awk '
    /-----BEGIN CERTIFICATE-----/ { certificate = ""; next }
    /-----END CERTIFICATE-----/   { print certificate; next }
                                  { certificate = certificate $0 }
  ' | sort
}

# Prints the subject and SHA-256 fingerprint of a certificate given as one line of base64.
describe_certificate() {
  base64 -d <<< "$1" | openssl x509 -inform DER -noout -subject -fingerprint -sha256 -nameopt RFC2253
}

# Prints a certificate given as one line of base64 as a JSON object with its subject and SHA-256 fingerprint.
certificate_as_json() {
  local subject fingerprint
  subject=$(base64 -d <<< "$1" | openssl x509 -inform DER -noout -subject -nameopt RFC2253 | sed 's/^subject= *//')
  fingerprint=$(base64 -d <<< "$1" | openssl x509 -inform DER -noout -fingerprint -sha256 | sed 's/^.*Fingerprint=//')
  jq -cn --arg subject "$subject" --arg sha256 "$fingerprint" '{subject: $subject, sha256: $sha256}'
}

# Adds one image's result to the results file. Does nothing unless RESULTS_FILE is set.
record_result() {
  local image=$1 status=$2 removed_roots=$3

  if [[ -z "$RESULTS_FILE" ]]; then
    return
  fi

  local removed_roots_json="[]"
  if [[ -n "$removed_roots" ]]; then
    removed_roots_json=$(while read -r root; do certificate_as_json "$root"; done <<< "$removed_roots" | jq -s .)
  fi

  jq -cn --arg image "$image" --arg status "$status" --argjson removed_roots "$removed_roots_json" \
    '{image: $image, status: $status, removed_roots: $removed_roots}' >> "$results_lines"
}

# Writes every recorded result to RESULTS_FILE. Does nothing unless RESULTS_FILE is set.
write_results_file() {
  if [[ -z "$RESULTS_FILE" ]]; then
    return
  fi

  jq -s --arg wolfi_image "$WOLFI_IMAGE" --arg checked_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    '{wolfi_image: $wolfi_image, checked_at: $checked_at, images: .}' "$results_lines" > "$RESULTS_FILE"
}

if [[ $# -eq 0 ]]; then
  echo "Usage: $(basename "$0") <image> [<image> ...]" >&2
  exit 1
fi

echo "Reading the CA bundle from $WOLFI_IMAGE"
read_ca_bundle "$WOLFI_IMAGE" | certificates_one_per_line > "$work_dir/wolfi-roots"

# An empty list would make every root in every image look removed.
if [[ ! -s "$work_dir/wolfi-roots" ]]; then
  echo "Found no certificates in the Wolfi CA bundle" >&2
  exit 1
fi

found_removed_roots=false

for image in "$@"; do
  echo
  echo "Checking $image"
  read_ca_bundle "$image" | certificates_one_per_line > "$work_dir/image-roots"

  # comm -23 prints the lines that are only in the first file.
  removed_roots=$(comm -23 "$work_dir/image-roots" "$work_dir/wolfi-roots")

  if [[ -z "$removed_roots" ]]; then
    echo "  OK"
    record_result "$image" ok ""
    continue
  fi

  found_removed_roots=true
  echo "  FAIL: trusts roots that Wolfi has removed:"
  while read -r root; do
    describe_certificate "$root" | sed 's/^/    /'
  done <<< "$removed_roots"
  record_result "$image" removed_roots "$removed_roots"
done

write_results_file

echo
if [[ "$found_removed_roots" == "true" ]]; then
  echo "Some images trust CA roots that Wolfi has removed. Rebuild them on the latest Wolfi base and release them." >&2
  exit 1
fi

echo "No image trusts a CA root that Wolfi has removed"
