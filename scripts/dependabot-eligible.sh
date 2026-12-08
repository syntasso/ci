#!/usr/bin/env bash
# Determines whether a Dependabot PR is eligible for auto-merge.
#
# Required env vars (set from GitHub Actions step outputs):
#   UPDATE_TYPE        e.g. version-update:semver-patch
#   PREV_VERSION       e.g. 1.2.3
#   NEW_VERSION        e.g. 1.2.4
#   DEPENDENCY_NAMES   e.g. github.com/some/dep
#   PACKAGE_ECOSYSTEM  e.g. gomod, github-actions, npm
#   GITHUB_REPOSITORY  e.g. syntasso/enterprise-kratix
#   GITHUB_OUTPUT      path to the step output file (set by Actions runner)
#
# Outputs (written to $GITHUB_OUTPUT):
#   result=true|false
#   reason=<human-readable explanation>
#
# Exit codes: 0 always (failure written to GITHUB_OUTPUT, not exit code)

set -euo pipefail

: "${GITHUB_REPOSITORY:?}"
: "${GITHUB_OUTPUT:?}"

TYPE="${UPDATE_TYPE:-}"
PREV="${PREV_VERSION:-}"
NEW="${NEW_VERSION:-}"
DEPS="${DEPENDENCY_NAMES:-}"
ECOSYSTEM="${PACKAGE_ECOSYSTEM:-}"

# fetch-metadata can emit empty values for non-semver or digest-only updates.
# Treat missing metadata as ineligible rather than failing the job.
if [[ -z "$TYPE" || -z "$DEPS" || -z "$ECOSYSTEM" ]]; then
	echo "result=false" >>"$GITHUB_OUTPUT"
	echo "reason=missing or non-semver metadata — requires human review" >>"$GITHUB_OUTPUT"
	exit 0
fi

echo "Update type: $TYPE"
echo "Version: $PREV → $NEW"
echo "Dependencies: $DEPS"
echo "Ecosystem: $ECOSYSTEM"

if echo "$DEPS" | grep -qE '(^|,\s*)(k8s\.io/|sigs\.k8s\.io/controller-runtime)'; then
	echo "result=false" >>"$GITHUB_OUTPUT"
	echo "reason=k8s ecosystem bump — must be coordinated manually" >>"$GITHUB_OUTPUT"
	exit 0
fi

if echo "$DEPS" | grep -qiE '(^|,\s*)(headlamp|backstage)'; then
	echo "result=false" >>"$GITHUB_OUTPUT"
	echo "reason=fork dep (headlamp/backstage) — requires human review" >>"$GITHUB_OUTPUT"
	exit 0
fi

# Major bumps always require human review.
if [[ "$TYPE" != "version-update:semver-patch" && "$TYPE" != "version-update:semver-minor" ]]; then
	echo "result=false" >>"$GITHUB_OUTPUT"
	echo "reason=major bump — manual review required" >>"$GITHUB_OUTPUT"
	exit 0
fi

echo "result=true" >>"$GITHUB_OUTPUT"
echo "reason=${TYPE} ($PREV → $NEW)" >>"$GITHUB_OUTPUT"
