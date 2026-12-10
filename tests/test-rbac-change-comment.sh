#!/usr/bin/env bash
# Unit tests for scripts/rbac-change-comment.sh
#
# Usage: bash tests/test-rbac-change-comment.sh
# Requires: bash, jq

set -uo pipefail

SCRIPT="$(cd "$(dirname "$0")/.." && pwd)/scripts/rbac-change-comment.sh"
PASS=0
FAIL=0
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

WATCH_DEFAULT='# comment lines and blank lines are ignored

ske-operator/config/rbac/ https://docs.kratix.io/ske/operations/security/component-permissions#ske-operator
k8s-health-agent/config/rbac/ https://docs.kratix.io/ske/operations/security/component-permissions#ske-health-agent
ske-platform-manager/config/rbac/'

# Runs the script with the given WATCH and changed files JSON.
# Leaves the comment in $TMP/comment and the outputs in $TMP/output.
run() {
	local watch="$1" files="$2"
	printf '%s' "$files" >"$TMP/files.json"
	: >"$TMP/output"
	WATCH="$watch" FILES_JSON="$TMP/files.json" COMMENT_FILE="$TMP/comment" \
		GITHUB_OUTPUT="$TMP/output" MAX_LINES="${MAX_LINES:-60}" \
		bash "$SCRIPT" >"$TMP/stdout" 2>&1
}

pass() {
	echo "PASS [$1]"
	PASS=$((PASS + 1))
}

fail() {
	echo "FAIL [$1]: $2"
	FAIL=$((FAIL + 1))
}

expect_changed() {
	local name="$1" want="$2" got
	got=$(grep '^changed=' "$TMP/output" | cut -d= -f2)
	if [[ "$got" == "$want" ]]; then pass "$name: changed=$want"; else fail "$name" "expected changed=$want, got ${got:-<empty>}"; fi
}

expect_in_comment() {
	local name="$1" text="$2"
	if grep -qF -- "$text" "$TMP/comment"; then pass "$name: has '$text'"; else fail "$name" "comment does not contain '$text'"; fi
}

expect_not_in_comment() {
	local name="$1" text="$2"
	if grep -qF -- "$text" "$TMP/comment"; then fail "$name" "comment should not contain '$text'"; else pass "$name: no '$text'"; fi
}

# ── no permission files changed ──────────────────────────────────────────────

run "$WATCH_DEFAULT" '[
  {"filename": "ske-operator/internal/controller/kratix.go", "status": "modified", "patch": "@@ -1 +1 @@\n-a\n+b"},
  {"filename": "README.md", "status": "modified", "patch": "@@ -1 +1 @@\n-a\n+b"}
]'
expect_changed "no match" false
if [[ ! -s "$TMP/comment" ]]; then pass "no match: empty comment"; else fail "no match" "comment should be empty"; fi

# ── a role change shows the changed lines and the matching docs link ────────

run "$WATCH_DEFAULT" '[
  {"filename": "ske-operator/config/rbac/role.yaml", "status": "modified",
   "patch": "@@ -10,6 +10,7 @@ rules:\n   resources:\n   - secrets\n   verbs:\n+  - create\n   - get\n-  - watch"}
]'
expect_changed "role change" true
expect_in_comment "role change" "<!-- rbac-change-check -->"
expect_in_comment "role change" "> [!WARNING]"
expect_in_comment "role change" "📝 Release notes: say what changed and why"
expect_in_comment "role change" '🔑 **`ske-operator/config/rbac/role.yaml`** (modified)'
expect_in_comment "role change" "+  - create"
expect_in_comment "role change" "-  - watch"
expect_in_comment "role change" "   - secrets"
expect_in_comment "role change" "📚 Docs: update https://docs.kratix.io/ske/operations/security/component-permissions#ske-operator"
expect_not_in_comment "role change" "#ske-health-agent"

# ── a prefix with no docs URL gets the generic reminder ──────────────────────

run "$WATCH_DEFAULT" '[
  {"filename": "ske-platform-manager/config/rbac/attribution_role.yaml", "status": "added", "patch": "@@ -0,0 +1 @@\n+kind: ClusterRole"}
]'
expect_changed "no docs URL" true
expect_in_comment "no docs URL" "📚 Docs: update the permissions docs for this component, if it has any"

# ── two components, each docs link listed once ───────────────────────────────

run "$WATCH_DEFAULT" '[
  {"filename": "ske-operator/config/rbac/role.yaml", "status": "modified", "patch": "@@ -1 +1 @@\n-a\n+b"},
  {"filename": "ske-operator/config/rbac/role_binding.yaml", "status": "modified", "patch": "@@ -1 +1 @@\n-a\n+b"},
  {"filename": "k8s-health-agent/config/rbac/role.yaml", "status": "modified", "patch": "@@ -1 +1 @@\n-a\n+b"}
]'
expect_changed "two components" true
count=$(grep -cF "#ske-operator" "$TMP/comment")
if [[ "$count" -eq 1 ]]; then pass "two components: operator link once"; else fail "two components" "operator link appears $count times"; fi
expect_in_comment "two components" "#ske-health-agent"

# ── a deleted file and a diff the API left out ───────────────────────────────

run "$WATCH_DEFAULT" '[
  {"filename": "ske-operator/config/rbac/old_role.yaml", "status": "removed", "patch": "@@ -1,2 +0,0 @@\n-kind: Role\n-rules: []"},
  {"filename": "ske-operator/config/rbac/big_role.yaml", "status": "modified"}
]'
expect_changed "removed and large" true
expect_in_comment "removed and large" '**`ske-operator/config/rbac/old_role.yaml`** (removed)'
expect_in_comment "removed and large" "-kind: Role"
expect_in_comment "removed and large" "The diff is too large to show here."

# ── long diffs are cut short ─────────────────────────────────────────────────

long_patch="@@ -0,0 +1,5 @@"
for n in 1 2 3 4 5; do long_patch+="\\n+line $n"; done
MAX_LINES=3 run "$WATCH_DEFAULT" "[{\"filename\": \"ske-operator/config/rbac/role.yaml\", \"status\": \"added\", \"patch\": \"$long_patch\"}]"
expect_in_comment "truncated" "+line 2"
expect_not_in_comment "truncated" "+line 3"
expect_in_comment "truncated" "Showing 3 of 6 diff lines."

# ── a WATCH with no prefixes is an error ─────────────────────────────────────

if run "# only a comment" '[]'; then
	fail "empty WATCH" "expected a non-zero exit"
else
	pass "empty WATCH: exits non-zero"
fi

echo
echo "Results: $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
