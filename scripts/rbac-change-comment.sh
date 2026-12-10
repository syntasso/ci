#!/usr/bin/env bash
# Builds the PR comment that lists the permission changes in a PR.
#
# Required env vars:
#   WATCH          One entry per line: "<path prefix> [docs URL]". A changed file whose path
#                  starts with a prefix is a permission change. The docs URL is where that
#                  component's permissions are documented; leave it out if there is none.
#                  Blank lines and lines starting with # are ignored.
#   FILES_JSON     Path to a JSON array of the PR's changed files, as the GitHub API lists
#                  them (filename, status, patch).
#   COMMENT_FILE   Path to write the comment body to.
#   GITHUB_OUTPUT  Path to the step output file (set by the Actions runner).
#
# Optional env vars:
#   MAX_LINES      Most diff lines to show for each file. Default 60.
#
# Outputs (written to $GITHUB_OUTPUT):
#   changed=true|false
#
# Exit codes: 0 unless the input is malformed.

set -euo pipefail

: "${WATCH:?}"
: "${FILES_JSON:?}"
: "${COMMENT_FILE:?}"
: "${GITHUB_OUTPUT:?}"

MAX_LINES="${MAX_LINES:-60}"
# The workflow finds its own comment by this marker, to update or delete it.
MARKER='<!-- rbac-change-check -->'

prefixes=()
urls=()
while IFS= read -r line; do
	line="${line%$'\r'}"
	if [[ -z "${line//[[:space:]]/}" || "$line" =~ ^[[:space:]]*# ]]; then
		continue
	fi
	read -r prefix url _ <<<"$line"
	prefixes+=("$prefix")
	urls+=("${url:-}")
done <<<"$WATCH"

if [[ ${#prefixes[@]} -eq 0 ]]; then
	echo "::error::WATCH has no path prefixes."
	exit 1
fi

sections=""
docs=()

while IFS= read -r file; do
	name=$(jq -r '.filename' <<<"$file")

	match=-1
	for i in "${!prefixes[@]}"; do
		if [[ "$name" == "${prefixes[$i]}"* ]]; then
			match=$i
			break
		fi
	done
	if [[ $match -lt 0 ]]; then
		continue
	fi

	url="${urls[$match]}"
	if [[ -n "$url" && ! " ${docs[*]-} " =~ " $url " ]]; then
		docs+=("$url")
	fi

	status=$(jq -r '.status' <<<"$file")
	# The API leaves patch out for files whose diff is too large.
	patch=$(jq -r '.patch // empty' <<<"$file")

	sections+=$'\n'"🔑 **\`$name\`** ($status)"$'\n'
	if [[ -n "$patch" ]]; then
		# Keep the unchanged lines around each change, so the comment shows which rule changed.
		total=$(wc -l <<<"$patch" | tr -d ' ')
		sections+=$'\n```diff\n'"$(head -n "$MAX_LINES" <<<"$patch")"$'\n```\n'
		if [[ $total -gt $MAX_LINES ]]; then
			sections+=$'\n'"Showing $MAX_LINES of $total diff lines. See **Files changed** for the rest."$'\n'
		fi
	elif [[ "$status" != "renamed" ]]; then
		sections+=$'\nThe diff is too large to show here. See **Files changed**.\n'
	fi
done < <(jq -c '.[]' "$FILES_JSON")

if [[ -z "$sections" ]]; then
	echo "changed=false" >>"$GITHUB_OUTPUT"
	: >"$COMMENT_FILE"
	exit 0
fi

{
	echo "$MARKER"
	echo "> [!WARNING]"
	echo "> ### 🚨 Permissions changed 🚨"
	echo "> Heads up! 👀 This PR changes what a component is allowed to do in the cluster."
	printf '%s\n' "$sections"
	echo "🧯 **Before this ships**"
	echo
	echo "- 📝 Release notes: say what changed and why"
	if [[ ${#docs[@]} -eq 0 ]]; then
		echo "- 📚 Docs: update the permissions docs for this component, if it has any"
	else
		for url in "${docs[@]}"; do
			echo "- 📚 Docs: update $url"
		done
	fi
} >"$COMMENT_FILE"

echo "changed=true" >>"$GITHUB_OUTPUT"
