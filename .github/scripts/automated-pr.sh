#!/usr/bin/env bash
# Say whether every commit a pull request adds over its base is automated, before a sweep merges
# it. A squash merge is authored by whoever opened the pull request, so a person's commit pushed
# onto a bot's branch would otherwise reach main as the bot's and pass the release check.
#
# It lists the commits as GitHub's compare API does (<base>...<head>), fetches them, and runs
# automated-only.sh --commit on each. It exits 0 when every one passes. Otherwise it prints each
# commit that didn't, with what GitHub reports about it, and exits 1. Commits it can't list or
# fetch fail too. It reads GitHub through gh, so it needs GH_TOKEN, which also fetches the commits
# from a private repository.
#
# Usage: bash scripts/release/automated-pr.sh <base> <head>
set -euo pipefail

usage="usage: $0 <base> <head>"
base="${1:?${usage}}"
head="${2:?${usage}}"
repo="${GH_REPO:-${GITHUB_REPOSITORY:-}}"
if [[ -z "${repo}" ]]; then
  echo "Set GH_REPO or GITHUB_REPOSITORY to the repository to check."
  exit 1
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
  exit 1
fi
if [[ "${total}" -eq 0 || "$(jq '.commits | length' <<<"${compare}")" -ne "${total}" ]]; then
  echo "GitHub listed $(jq '.commits | length' <<<"${compare}") of the ${total} commits ${head:0:7} adds over ${base:0:7}, so they weren't checked."
  exit 1
fi

if ! git cat-file -e "${head}^{commit}" 2>/dev/null; then
  depth=()
  if [[ "$(git rev-parse --is-shallow-repository)" == true ]]; then
    depth=(--depth "$((total + 1))")
  fi
  if ! fetched="$(fetch ${depth[@]+"${depth[@]}"} origin "${head}" 2>&1)"; then
    echo "Couldn't fetch ${head:0:7}: $(tail -n1 <<<"${fetched}")"
    exit 1
  fi
fi

failures=()
while IFS=$'\t' read -r sha subject author committer signature; do
  if ! GH_REPO="${repo}" bash "${here}/automated-only.sh" --commit "${sha}"; then
    failures+=("${sha:0:7} (${subject}) isn't a bot's commit that GitHub signed: author ${author}, committer ${committer}, signature ${signature}")
  fi
done < <(jq -r '.commits[] | [
    .sha,
    (.commit.message | split("\n")[0]),
    .commit.author.email,
    (.committer.login // .commit.committer.email),
    (if .commit.verification.verified then "verified" else .commit.verification.reason // "unknown" end)
  ] | @tsv' <<<"${compare}")

if ((${#failures[@]})); then
  report="${failures[0]}"
  for failure in "${failures[@]:1}"; do
    report+="; ${failure}"
  done
  echo "${report}"
  exit 1
fi
