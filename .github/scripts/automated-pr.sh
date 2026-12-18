#!/usr/bin/env bash
# Say whether every commit a pull request adds over its base is automated, before a sweep merges
# it. A squash merge is authored by whoever opened the pull request, so a person's commit pushed
# onto a bot's branch would otherwise reach main as the bot's and pass the release check.
#
# It lists the commits as GitHub's compare API does (<base>...<head>), fetches them, and runs
# automated-only.sh --commit on each. It exits 0 when every one passes. When one doesn't, it
# prints each commit that didn't, with what GitHub reports about it, and exits 1. When it can't
# tell, because it couldn't list or fetch the commits or get GitHub's verdict on one, it says why
# and exits 2, so a sweep can report that rather than quietly leave the pull request. It reads
# GitHub through gh, so it needs GH_TOKEN, which also fetches the commits from a private
# repository.
#
# Usage: bash scripts/release/automated-pr.sh <base> <head>
set -euo pipefail

# Only a commit found not to be a bot's exits 1; anything else that stops the check is an error.
refused=false
trap 'status=$?; if ((status == 1)) && [[ "${refused}" != true ]]; then exit 2; fi' EXIT

if (($# != 2)); then
  echo "usage: $0 <base> <head>"
  exit 2
fi
base="$1"
head="$2"
repo="${GH_REPO:-${GITHUB_REPOSITORY:-}}"
if [[ -z "${repo}" ]]; then
  echo "Set GH_REPO or GITHUB_REPOSITORY to the repository to check."
  exit 2
fi
here="$(dirname "${BASH_SOURCE[0]}")"

# In a workflow, git takes GH_TOKEN as x-access-token, as actions/checkout does. Elsewhere it uses
# its own credentials.
fetch() {
  if [[ "${GITHUB_ACTIONS:-}" != true || -z "${GH_TOKEN:-}" ]]; then
    git fetch --quiet --no-tags "$@"
    return
  fi
  GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=http.https://github.com/.extraheader \
    GIT_CONFIG_VALUE_0="AUTHORIZATION: basic $(printf 'x-access-token:%s' "${GH_TOKEN}" | base64 | tr -d '\n')" \
    git fetch --quiet --no-tags "$@"
}

if ! compare="$(gh api "repos/${repo}/compare/${base}...${head}?per_page=100" 2>&1)" ||
  ! total="$(jq -er '.total_commits' <<<"${compare}" 2>/dev/null)"; then
  echo "Couldn't list the commits ${head:0:7} adds over ${base:0:7}: $(tail -n1 <<<"${compare}")"
  exit 2
fi
listed="$(jq -r '.commits[] | [
    .sha,
    (.commit.message | split("\n")[0]),
    .commit.author.email,
    (.committer.login // .commit.committer.email),
    (if .commit.verification.verified then "verified" else .commit.verification.reason // "unknown" end)
  ] | @tsv' <<<"${compare}")"
if [[ "${total}" -eq 0 || "$(grep -c . <<<"${listed}")" -ne "${total}" ]]; then
  echo "GitHub listed $(grep -c . <<<"${listed}") of the ${total} commits ${head:0:7} adds over ${base:0:7}, so they weren't checked."
  exit 2
fi

if ! git cat-file -e "${head}^{commit}" 2>/dev/null; then
  depth=()
  if [[ "$(git rev-parse --is-shallow-repository)" == true ]]; then
    depth=(--depth "$((total + 1))")
  fi
  if ! fetched="$(fetch ${depth[@]+"${depth[@]}"} origin "${head}" 2>&1)"; then
    echo "Couldn't fetch ${head:0:7}: $(tail -n1 <<<"${fetched}")"
    exit 2
  fi
fi

report=()
person=false
while IFS=$'\t' read -r sha subject author committer signature; do
  status=0
  said="$(GH_REPO="${repo}" bash "${here}/automated-only.sh" --commit "${sha}" 2>&1)" || status=$?
  if ((status == 1)) && [[ -z "${said}" ]]; then
    report+=("${sha:0:7} (${subject}) isn't a bot's commit that GitHub signed: author ${author}, committer ${committer}, signature ${signature}")
    person=true
  elif ((status != 0)); then
    said="$(tail -n1 <<<"${said}")"
    said="${said#::warning::}"
    report+=("Couldn't check ${sha:0:7} (${subject}): ${said:-automated-only.sh exited ${status}}")
  fi
done <<<"${listed}"

if ((${#report[@]})); then
  joined="${report[0]}"
  for line in "${report[@]:1}"; do
    joined+="; ${line}"
  done
  echo "${joined}"
  # A person's commit decides the pull request, whatever happened to the others.
  if [[ "${person}" == true ]]; then
    refused=true
    exit 1
  fi
  exit 2
fi
