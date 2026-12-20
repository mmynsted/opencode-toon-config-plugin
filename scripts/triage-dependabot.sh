#!/usr/bin/env bash
# Triage open Dependabot PRs. Runs `just ci` on each PR branch in a temporary
# detached worktree and prints one result table. Report-only by default.
# With --apply, squash-merges passing minor and patch bumps. Major bumps are
# never merged by this script.
set -euo pipefail

apply=false
case "${1:-}" in
    "") ;;
    --apply) apply=true ;;
    *)
        echo "usage: triage-dependabot.sh [--apply]" >&2
        exit 2
        ;;
esac

for tool in gh git bun just; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        echo "triage FAILED: $tool not found on PATH" >&2
        exit 1
    fi
done

work_root="$(mktemp -d "${TMPDIR:-/tmp}/toon-triage.XXXXXX")"
worktrees=()
cleanup() {
    for wt in ${worktrees[@]+"${worktrees[@]}"}; do
        git worktree remove --force "$wt" >/dev/null 2>&1 || true
    done
    rm -rf "$work_root"
}
trap cleanup EXIT

# Bump kind from a Dependabot title such as "... bump foo from 1.2.3 to 1.3.0".
bump_type() {
    local from to fmaj fmin tmaj tmin _
    from="$(sed -n 's/.* from \([^ ]*\) to .*/\1/p' <<<"$1")"
    to="$(sed -n 's/.* to \([^ ]*\)$/\1/p' <<<"$1")"
    if [ -z "$from" ] || [ -z "$to" ]; then
        echo "unknown"
        return
    fi
    IFS=. read -r fmaj fmin _ <<<"$from"
    IFS=. read -r tmaj tmin _ <<<"$to"
    if [ "$fmaj" != "$tmaj" ]; then
        echo "major"
    elif [ "$fmin" != "$tmin" ]; then
        echo "minor"
    else
        echo "patch"
    fi
}

# Runs `just ci` on one PR branch. Returns non-zero on failure.
run_ci() {
    local number="$1" branch="$2" dir="$work_root/pr-$1" log="$work_root/pr-$1.log"
    git fetch --quiet origin "$branch" || return 1
    git worktree add --quiet --detach "$dir" FETCH_HEAD || return 1
    worktrees+=("$dir")
    (cd "$dir" && bun install </dev/null && just ci </dev/null) >"$log" 2>&1
}

prs_file="$work_root/prs"
merge_file="$work_root/merge"
: >"$merge_file"

gh pr list --state open --limit 100 \
    --json number,title,headRefName \
    --jq '.[] | select(.headRefName | startswith("dependabot/")) | [.number, .headRefName, .title] | @tsv' \
    >"$prs_file"

if [ ! -s "$prs_file" ]; then
    echo "triage: no open Dependabot PRs"
    exit 0
fi

printf '%-6s %-40s %-6s %s\n' PR PACKAGE BUMP RESULT
while IFS=$'\t' read -r number branch title; do
    bump="$(bump_type "$title")"
    pkg="$(sed -n 's/.* bump \([^ ]*\) from .*/\1/p' <<<"$title")"
    if run_ci "$number" "$branch"; then
        status="PASS"
        if [ "$bump" = "minor" ] || [ "$bump" = "patch" ]; then
            echo "$number" >>"$merge_file"
        fi
    else
        status="FAIL (tail of log below)"
    fi
    printf '%-6s %-40s %-6s %s\n' "#$number" "$pkg" "$bump" "$status"
    if [ "$status" != "PASS" ]; then
        tail -n 5 "$work_root/pr-$number.log" | sed 's/^/    /'
    fi
done <"$prs_file"

echo
if [ "$apply" = true ]; then
    while read -r number; do
        echo "triage: merging #$number (squash)"
        if ! gh pr merge "$number" --squash </dev/null; then
            echo "triage: merge FAILED for #$number (conflict or branch protection)"
        fi
    done <"$merge_file"
    echo "triage: merge step done. Major bumps were left open for review."
else
    echo "triage: report only. Passing minor and patch PRs that --apply would merge:"
    sed 's/^/  #/' "$merge_file"
    echo "triage: re-run with --apply to merge them. Majors are never merged here."
fi
