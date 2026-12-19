#!/usr/bin/env bash
# Keep an issue open while a merge sweep has a problem someone needs to look at: a bot's pull
# request whose validation failed on its current head, a commit check that couldn't run
# (automated-pr.sh exiting 2), a merge GitHub refused, an approval that failed or a run that
# failed. A failed run is mailed only to the account that started it, which nobody reads, so the
# issue is how anyone hears about it. A pull request left for a person because a person's commit
# is on it is the check working, and raises nothing.
#
# <clean> holds a "#<number>" line for each pull request the run went through without a problem,
# and <problems> a "#<number>: <what went wrong>" line for each problem. Problems open the issue,
# or are added to the open one when it doesn't show them yet. When the job failed
# (JOB_STATUS=failure) without recording a problem, the failure is one. With no problem, the
# issue closes once every pull request it names went through this run cleanly or is closed.
# Either file may be missing.
#
# It needs GH_TOKEN with issues: write, and GH_REPO or GITHUB_REPOSITORY.
#
# Usage: JOB_STATUS=<status> bash scripts/release/automated-pr-issue.sh <clean> <problems>
set -euo pipefail

if (($# != 2)); then
  echo "usage: $0 <clean> <problems>" >&2
  exit 2
fi
repo="${GH_REPO:-${GITHUB_REPOSITORY:?Set GH_REPO or GITHUB_REPOSITORY}}"
clean="$(cat "$1" 2>/dev/null || true)"
problems="$(cat "$2" 2>/dev/null || true)"
if [[ -z "${problems}" && "${JOB_STATUS:-}" == failure ]]; then
  problems="A run failed without naming a pull request."
fi
title="The merge sweep needs attention"
run=''
if [[ -n "${GITHUB_RUN_ID:-}" ]]; then
  run=" ([run](${GITHUB_SERVER_URL:-https://github.com}/${repo}/actions/runs/${GITHUB_RUN_ID}))"
fi

# The open issues with that title, oldest first.
open_issues() {
  gh api --paginate "repos/${repo}/issues?state=open&per_page=100" |
    jq -r --arg title "${title}" '.[] | select(.pull_request == null and .title == $title) | .number' |
    sort -n
}

# Everything the issue says.
shown() {
  gh api "repos/${repo}/issues/$1" --jq '.body // ""' &&
    gh api --paginate "repos/${repo}/issues/$1/comments" --jq '.[].body'
}

comment() {
  gh api "repos/${repo}/issues/$1/comments" -f body="$2" >/dev/null
}

close() {
  comment "$1" "$2"
  gh api -X PATCH "repos/${repo}/issues/$1" -f state=closed -f state_reason="$3" >/dev/null
}

# Comments the lines issue $1 doesn't show yet.
add() {
  local text new
  text="$(shown "$1" | tr -d '\r')"
  new="$(grep -vxF -f <(printf '%s\n' "${text}") <<<"$2" || true)"
  if [[ -n "${new}" ]]; then
    comment "$1" "A later run ran into these too${run}:

${new}"
  fi
}

# Two runs can open the issue at once, so a run that finds more than one, counting any it just
# opened, keeps the oldest and closes the rest into it.
dedupe() {
  local listed extra
  listed="$(open_issues)"
  issues="$(printf '%s\n' "${listed}" "$@" | sed '/^$/d' | sort -nu)"
  issue="${issues%%$'\n'*}"
  for extra in $(tail -n +2 <<<"${issues}"); do
    add "${issue}" "$(shown "${extra}" | tr -d '\r' | grep '^- ' || true)"
    close "${extra}" "Duplicate of #${issue}." not_planned
  done
}

dedupe

if [[ -n "${problems}" ]]; then
  lines="- ${problems//$'\n'/$'\n'- }"
  if [[ -z "${issue}" ]]; then
    created="$(gh api "repos/${repo}/issues" -f title="${title}" --jq .number \
      -f body="The merge sweep ran into these problems${run}. It closes this issue once every pull request named here has merged, been closed or gone through a run cleanly, and a run has no problems.

${lines}")"
    # GitHub lists a new issue a few seconds late, another run's included.
    sleep 10
    dedupe "${created}"
  fi
  add "${issue}" "${lines}"
  exit 0
fi

if [[ -z "${issue}" ]]; then
  exit 0
fi
named="$(shown "${issue}" | sed -n 's/^- #\([0-9][0-9]*\): .*/\1/p' | sort -un)"
for pr in ${named}; do
  if grep -qx "#${pr}" <<<"${clean}"; then
    continue
  fi
  state="$(gh api "repos/${repo}/pulls/${pr}" --jq .state)"
  if [[ "${state}" == open ]]; then
    exit 0
  fi
done
close "${issue}" "Every pull request named here has merged, been closed or gone through a run cleanly, and this run had no problems${run}." completed
