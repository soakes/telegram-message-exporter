#!/usr/bin/env bash
# Say whether a release is made up only of automated updates.
#
# Updates from Dependabot, Renovate and this repository's own workflows release on their own, all
# the way to stable. A release-bearing change that a person merged waits for someone to promote
# it. This checks every release-bearing commit in <since>..<until> and prints automated_only=true
# when each one is automated, or false when any isn't, with human_commits=<n>. Without <since>,
# the range is the whole history. With --commit, it checks one commit of any type and exits 0
# when it's automated.
#
# A commit is automated only when GitHub signed it as well as named it: its author email is one
# of the accounts below, GitHub reports its signature as verified, and its committer is GitHub's
# web-flow, which is what a squash merge or a commit the workflows make through GitHub's API has.
# Anyone who can push can write any author email into a commit, but only GitHub signs as
# web-flow, and when it makes a commit itself it names the account that asked as the author. A
# rebase or merge commit keeps whatever author it's given, which is why these repositories allow
# squash merges only. GitHub's verdict comes from its commits API through gh, so a workflow needs
# GH_TOKEN. A commit it can't get a verdict on counts as a person's.
#
# A commit counts as release-bearing if the next-release.sh of any repository carrying this script
# would release it: the union of their types (feat, fix, perf, revert, container, build, deps,
# packaging and release), plus breaking changes. So it never treats a commit as non-releasing that
# one of them would release. In a repository that counts fewer types, a person's commit of one of
# the others holds a bot-only release at the candidate, which is the safe side to err on.
#
# It matches the author's email rather than their name. A squash merge takes the name from the PR
# author's profile, which anyone can set to "dependabot[bot]", but the email is the account's
# ID-prefixed noreply address, which nobody else can claim.
#
# The repositories' own workflows commit as soakes[bot], the GitHub App installed on
# them; github-actions[bot] covers anything squash-merged from a pull request GITHUB_TOKEN opened.
# Nobody signs in as the App, but its private key mints tokens that can commit as it, so it's
# trusted here only because that key is kept in the repositories' release Environments and nobody
# uses it by hand.
#
# Usage: bash scripts/release/automated-only.sh [<since tag>] [<until ref>]
#        bash scripts/release/automated-only.sh --commit <commit>
set -euo pipefail

usage="usage: $0 [<since tag>] [<until ref>] | --commit <commit>"

# Prints "<commit> <1 when an automated account wrote it, else 0>" for each commit git log lists
# with the given arguments that's release-bearing, or for every one when all=1.
commits() {
  git log --format='%H%x1f%ae%x1f%s%x1f%b%x1e' "$@" | awk -v all="${all:-0}" '
    BEGIN {
      RS = "\036"; FS = "\037"
      automated["49699333+dependabot[bot]@users.noreply.github.com"] = 1
      automated["29139614+renovate[bot]@users.noreply.github.com"] = 1
      automated["41898282+github-actions[bot]@users.noreply.github.com"] = 1
      automated["372383869+soakes[bot]@users.noreply.github.com"] = 1
    }
    {
      commit = $1
      sub(/^\n+/, "", commit)
      email = $2
      subject = $3
      if (commit == "") next
      release_bearing = (subject ~ /^(feat|fix|perf|revert|container|build|deps|packaging|release)(\([^)]+\))?!?: / ||
        subject ~ /^[[:alnum:]][[:alnum:]-]*(\([^)]+\))?!: / || $4 ~ /BREAKING CHANGE:/)
      if (!release_bearing && all != 1) next
      print commit, ((email in automated) ? 1 : 0)
    }
  '
}

# Exits 0 when GitHub says it signed <commit> itself, as web-flow.
signed_by_github() {
  local repo verdict
  repo="${GH_REPO:-${GITHUB_REPOSITORY:-}}"
  repo="${repo:-"{owner}/{repo}"}"
  if ! verdict="$(gh api "repos/${repo}/commits/$1" --jq '
    [.commit.verification.verified == true,
      .commit.committer.email == "noreply@github.com",
      .committer.login == "web-flow"] | all' 2>&1)"; then
    echo "::warning::Couldn't get GitHub's verdict on $1, so it counts as a person's: ${verdict}" >&2
    return 1
  fi
  [ "${verdict}" = true ]
}

automated_commit() {
  [ "$2" = 1 ] && signed_by_github "$1"
}

if [ "${1:-}" = --commit ]; then
  if [ "$#" -ne 2 ]; then
    echo "${usage}" >&2
    exit 2
  fi
  commit="$(git rev-parse --verify "$2^{commit}")"
  read -r commit bot <<<"$(all=1 commits -1 "${commit}")"
  automated_commit "${commit}" "${bot}"
  exit
fi

since="${1:-}"
until_ref="${2:-HEAD}"
range="${until_ref}"
if [ -n "${since}" ]; then
  range="${since}..${until_ref}"
fi

listed="$(commits "${range}")"
human_commits=0
while read -r commit bot; do
  if [ -n "${commit}" ] && ! automated_commit "${commit}" "${bot}"; then
    human_commits=$((human_commits + 1))
  fi
done <<<"${listed}"

if [ "${human_commits}" -eq 0 ]; then
  echo "automated_only=true"
else
  echo "automated_only=false"
fi
echo "human_commits=${human_commits}"
