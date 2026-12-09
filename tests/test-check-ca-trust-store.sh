#!/usr/bin/env bash
# Unit tests for scripts/check-ca-trust-store.sh
#
# A mock docker serves CA bundles from files, so no Docker daemon or network is needed.
# "Wolfi" gets this machine's CA bundle minus its first root. An image named *old* gets the
# whole bundle, so it trusts one root Wolfi has removed. Any other image gets Wolfi's bundle.
#
# Usage: bash tests/test-check-ca-trust-store.sh
# Requires: bash, jq, openssl

set -uo pipefail

SCRIPT="$(cd "$(dirname "$0")/.." && pwd)/scripts/check-ca-trust-store.sh"
PASS=0
FAIL=0

# ── helpers ──────────────────────────────────────────────────────────────────

pass() {
	echo "PASS [$1]"
	PASS=$((PASS + 1))
}

fail() {
	echo "FAIL [$1]: $2"
	FAIL=$((FAIL + 1))
}

SYSTEM_BUNDLE=""
for candidate in /etc/ssl/certs/ca-certificates.crt /etc/ssl/cert.pem; do
	if [[ -s "$candidate" ]]; then
		SYSTEM_BUNDLE="$candidate"
		break
	fi
done
if [[ -z "$SYSTEM_BUNDLE" ]]; then
	echo "No system CA bundle found to build test bundles from"
	exit 1
fi

WORK_DIR=$(mktemp -d)
trap 'rm -rf "$WORK_DIR"' EXIT

mkdir -p "$WORK_DIR/full/etc/ssl/certs" "$WORK_DIR/wolfi/etc/ssl/certs" "$WORK_DIR/empty/etc/ssl/certs" "$WORK_DIR/bin"
cp "$SYSTEM_BUNDLE" "$WORK_DIR/full/etc/ssl/certs/ca-certificates.crt"
awk '/BEGIN CERTIFICATE/ { count++ } count != 1 { print }' "$SYSTEM_BUNDLE" >"$WORK_DIR/wolfi/etc/ssl/certs/ca-certificates.crt"
: >"$WORK_DIR/empty/etc/ssl/certs/ca-certificates.crt"

# The subject of the root that only the "old" image has.
REMOVED_SUBJECT=$(awk '/BEGIN CERTIFICATE/ { count++ } count == 1 { print } /END CERTIFICATE/ && count == 1 { exit }' "$SYSTEM_BUNDLE" |
	openssl x509 -noout -subject -nameopt RFC2253 | sed 's/^subject= *//')

# Mock docker. The container id it prints is the bundle directory to serve.
# MOCK_WOLFI_BUNDLE picks the directory for the Wolfi image (default: wolfi).
# Pulling an image named *broken* fails, and so does pulling Wolfi when MOCK_WOLFI_PULL_FAILS is set.
cat >"$WORK_DIR/bin/docker" <<EOF
#!/usr/bin/env bash
case "\$1" in
	pull)
		image="\${@: -1}"
		case "\$image" in
			*broken*) exit 1 ;;
			*wolfi*) [[ -z "\${MOCK_WOLFI_PULL_FAILS:-}" ]] || exit 1 ;;
		esac
		exit 0
		;;
	rm) exit 0 ;;
	create)
		image="\$4"
		case "\$image" in
			*wolfi*) echo "\${MOCK_WOLFI_BUNDLE:-wolfi}" ;;
			*old*) echo full ;;
			*) echo wolfi ;;
		esac
		;;
	cp)
		directory="\${3%%:*}"
		tar -C "$WORK_DIR/\$directory" -cf - etc/ssl/certs/ca-certificates.crt
		;;
esac
EOF
chmod +x "$WORK_DIR/bin/docker"

# Runs the script with the mock docker. Sets OUTPUT and EXIT_CODE.
run_check() {
	OUTPUT=$(PATH="$WORK_DIR/bin:$PATH" bash "$SCRIPT" "$@" 2>&1)
	EXIT_CODE=$?
}

# ── tests ─────────────────────────────────────────────────────────────────────

name="an image that trusts a removed root fails and names the root"
run_check example/old:v1
if [[ $EXIT_CODE -eq 1 && "$OUTPUT" == *"FAIL: trusts roots that Wolfi has removed"* && "$OUTPUT" == *"$REMOVED_SUBJECT"* ]]; then
	pass "$name"
else
	fail "$name" "exit $EXIT_CODE, output: $OUTPUT"
fi

name="an image with only Wolfi's roots passes"
run_check example/new:v2
if [[ $EXIT_CODE -eq 0 && "$OUTPUT" == *"  OK"* && "$OUTPUT" == *"No image trusts a CA root that Wolfi has removed"* ]]; then
	pass "$name"
else
	fail "$name" "exit $EXIT_CODE, output: $OUTPUT"
fi

name="CA_TRUST_STORE_RESULTS_FILE gets one result per image"
RESULTS="$WORK_DIR/results.json"
CA_TRUST_STORE_RESULTS_FILE="$RESULTS" run_check example/old:v1 example/new:v2
statuses=$(jq -c '[.images[] | {image, status}]' "$RESULTS" 2>/dev/null)
removed_subject=$(jq -r '.images[0].removed_roots[0].subject' "$RESULTS" 2>/dev/null)
fingerprint=$(jq -r '.images[0].removed_roots[0].sha256' "$RESULTS" 2>/dev/null)
if [[ "$statuses" == '[{"image":"example/old:v1","status":"removed_roots"},{"image":"example/new:v2","status":"ok"}]' &&
	"$removed_subject" == "$REMOVED_SUBJECT" && "$fingerprint" =~ ^([0-9A-F]{2}:){31}[0-9A-F]{2}$ ]]; then
	pass "$name"
else
	fail "$name" "statuses $statuses, subject $removed_subject, fingerprint $fingerprint"
fi

name="without CA_TRUST_STORE_RESULTS_FILE no results file is written"
rm -f "$RESULTS"
run_check example/old:v1
if [[ ! -e "$RESULTS" ]]; then
	pass "$name"
else
	fail "$name" "found $RESULTS"
fi

name="an empty Wolfi bundle is an error, not every root removed"
MOCK_WOLFI_BUNDLE=empty run_check example/new:v2
if [[ $EXIT_CODE -eq 1 && "$OUTPUT" == *"Found no certificates in the Wolfi CA bundle"* ]]; then
	pass "$name"
else
	fail "$name" "exit $EXIT_CODE, output: $OUTPUT"
fi

name="a Wolfi image that can't be pulled records every image as an error"
rm -f "$RESULTS"
MOCK_WOLFI_PULL_FAILS=1 CA_TRUST_STORE_RESULTS_FILE="$RESULTS" run_check example/old:v1 example/new:v2
statuses=$(jq -c '[.images[] | {image, status}]' "$RESULTS" 2>/dev/null)
error=$(jq -r '.images[0].error' "$RESULTS" 2>/dev/null)
if [[ $EXIT_CODE -eq 1 && "$statuses" == '[{"image":"example/old:v1","status":"error"},{"image":"example/new:v2","status":"error"}]' &&
	"$error" == "Could not read the CA bundle from cgr.dev/chainguard/wolfi-base:latest" ]]; then
	pass "$name"
else
	fail "$name" "exit $EXIT_CODE, statuses $statuses, error $error, output: $OUTPUT"
fi

name="an empty Wolfi bundle records every image as an error"
rm -f "$RESULTS"
MOCK_WOLFI_BUNDLE=empty CA_TRUST_STORE_RESULTS_FILE="$RESULTS" run_check example/new:v2
statuses=$(jq -c '[.images[] | {image, status}]' "$RESULTS" 2>/dev/null)
if [[ $EXIT_CODE -eq 1 && "$statuses" == '[{"image":"example/new:v2","status":"error"}]' ]]; then
	pass "$name"
else
	fail "$name" "exit $EXIT_CODE, statuses $statuses"
fi

name="an image that can't be pulled is an error, and the others are still checked"
rm -f "$RESULTS"
CA_TRUST_STORE_RESULTS_FILE="$RESULTS" run_check example/broken:v1 example/new:v2
statuses=$(jq -c '[.images[] | {image, status}]' "$RESULTS" 2>/dev/null)
if [[ $EXIT_CODE -eq 1 && "$OUTPUT" == *"ERROR: could not read the CA bundle from this image"* &&
	"$statuses" == '[{"image":"example/broken:v1","status":"error"},{"image":"example/new:v2","status":"ok"}]' ]]; then
	pass "$name"
else
	fail "$name" "exit $EXIT_CODE, statuses $statuses, output: $OUTPUT"
fi

name="no images is a usage error"
run_check
if [[ $EXIT_CODE -eq 1 && "$OUTPUT" == *"Usage:"* ]]; then
	pass "$name"
else
	fail "$name" "exit $EXIT_CODE, output: $OUTPUT"
fi

# ── summary ───────────────────────────────────────────────────────────────────

echo ""
echo "Results: $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
