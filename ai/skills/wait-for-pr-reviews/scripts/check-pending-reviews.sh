#!/usr/bin/env bash
# check-pending-reviews.sh - Report which reviewers are still mid-review on a PR.
#
# Two in-flight signals:
#
#   - A person's `@posthog review` comment: ReviewHog (PostHog's review bot) runs
#     a round when someone comments it on the PR. It posts as posthog[bot] with
#     `<!-- reviewhog: -->` HTML markers on its review and status comment, and
#     the trigger comment stays after the round completes, so "pending" means: no
#     marked completion since the latest trigger comment. An updated status
#     comment that still says "reviewing" is not a completion. A `--deep`
#     trigger needs a Deep review, because a Standard review can land after it.
#     A published review of the PR's head completes the round even when it
#     predates the trigger, because ReviewHog starts no run for a head it
#     already published a review of.
#   - Requested bot reviewers (Copilot, Greptile, …): GitHub clears the entry
#     when the review is submitted, so any bot still requested is mid-review.
#     The list comes from GraphQL `reviewRequests`, which returns App reviewers
#     as Bot nodes; REST `requested_reviewers` omits them entirely. Team entries
#     linger until a human member reviews, which a bot never satisfies, so teams
#     are excluded.
#   - Veria AI: it reviews a ready PR after every push and keeps one overview
#     comment. The line for each commit under its "### Reviews" heading reads
#     "In progress" until its review posts. Veria is pending at the head while
#     the head's line reads "In progress". With no line for the head, it is
#     pending while the head has a Veria check run, and otherwise for 5 minutes
#     after a push or a ready flip. A check run never ends the wait. One
#     GraphQL query (helpers/veria.graphql) fetches whether the repo uses Veria,
#     the PR's draft, fork, and author state, and the head's check suites.
#
# READ-ONLY: never requests a review, comments, or labels anything.
# The verdict is a pure function (helpers/pending-reviews.jq); this wrapper only
# gathers inputs - six gh invocations, three of which paginate (timeline,
# reviews, comments) at one request per 100-item page, so six requests is the
# small-PR floor and an old PR with a long history issues many more per check.
# Budget the wait loop's 30s cadence against gh's 5000/hour limit accordingly.
#
# Requires gh 2.53+ for `api --slurp`.
#
# Usage: check-pending-reviews.sh <repo> <pr_number>
#
# Output: JSON { pending: [{reviewer, signal: "comment"|"requested_reviewer"|"check_run", since}],
#                veria: {state, reason, head_sha, since},
#                warnings: [<string>] }
#   veria.state is "not_applicable", "pending", "done", or "not_started". go's
#   Veria review step reads it.
#   The jq's reviewhog field is dropped here. Only go's merge-gate.py reads it.
# Exit: 0 when a verdict was computed (non-empty pending is not an error),
#       1 when an input could not be fetched (message on stderr).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/logging.sh
source "${SCRIPT_DIR}/lib/logging.sh"
# shellcheck source=lib/github.sh
source "${SCRIPT_DIR}/lib/github.sh"

PENDING_JQ="${SCRIPT_DIR}/helpers/pending-reviews.jq"
VERIA_QUERY="${SCRIPT_DIR}/helpers/veria.graphql"

if [[ $# -lt 2 ]]; then
  echo "Usage: $(basename "$0") <repo> <pr_number>" >&2
  exit 1
fi

REPO="$1"
PR_NUMBER="$2"

die() {
  log_error "$1"
  exit 1
}

# Every gh fallback puts `||` outside the command substitution: `gh api` writes
# HTTP error bodies to stdout, so a fallback inside the substitution would
# capture the error body concatenated with the default - not one JSON document.

head_sha=$(gh api "repos/${REPO}/pulls/${PR_NUMBER}" 2>/dev/null | jq -r '.head.sha // ""') \
  || die "could not fetch the head of ${REPO}#${PR_NUMBER}"

# The script reads the clock before it fetches Veria's state. A later reading
# could put the end of the grace window before a run that started after the fetch.
now=$(date -u +%Y-%m-%dT%H:%M:%SZ)

# A null repository or pull request is a failed fetch, not a repo without Veria.
veria_repo=$(gh api graphql -f query="$(cat "${VERIA_QUERY}")" \
  -f owner="${REPO%%/*}" -f name="${REPO##*/}" -F number="${PR_NUMBER}" \
  --jq '.data.repository | select(.pullRequest != null)' 2>/dev/null) \
  || veria_repo=""
[[ -n "${veria_repo}" ]] || die "could not fetch Veria AI's state for ${REPO}#${PR_NUMBER}"

# --slurp cannot be combined with --jq, so projection happens downstream. The
# timeline dates review requests; everything else on it is dropped here.
timeline=$(gh api --paginate --slurp \
  "repos/${REPO}/issues/${PR_NUMBER}/timeline?per_page=100" 2>/dev/null \
  | jq '[ .[][]
          | select(.event == "review_requested")
          | { event,
              reviewer: (.requested_reviewer.login // null),
              created_at: (.created_at // null) } ]') \
  || die "could not fetch timeline for ${REPO}#${PR_NUMBER}"

reviews=$(gh api --paginate --slurp \
  "repos/${REPO}/pulls/${PR_NUMBER}/reviews?per_page=100" 2>/dev/null \
  | jq '[ .[][]
          | { login: (.user.login // ""),
              type: (.user.type // ""),
              body: (.body // ""),
              commit_id: (.commit_id // ""),
              submitted_at: (.submitted_at // null) } ]') \
  || die "could not fetch reviews for ${REPO}#${PR_NUMBER}"

comments=$(gh api --paginate --slurp \
  "repos/${REPO}/issues/${PR_NUMBER}/comments?per_page=100" 2>/dev/null \
  | jq '[ .[][]
          | { login: (.user.login // ""),
              type: (.user.type // ""),
              body: (.body // ""),
              created_at: (.created_at // null),
              updated_at: (.updated_at // null) } ]') \
  || die "could not fetch comments for ${REPO}#${PR_NUMBER}"

requested_users=$(get_requested_reviewers "$REPO" "$PR_NUMBER" 2>/dev/null) \
  || die "could not fetch requested reviewers for ${REPO}#${PR_NUMBER}"

jq -n \
  --arg head_sha "${head_sha}" \
  --argjson timeline "${timeline}" \
  --argjson reviews "${reviews}" \
  --argjson comments "${comments}" \
  --argjson requested_users "${requested_users}" \
  --argjson veria_repo "${veria_repo}" \
  --arg now "${now}" \
  '{head_sha: $head_sha, timeline: $timeline, reviews: $reviews,
    comments: $comments, requested_users: $requested_users,
    veria_repo: $veria_repo, now: $now}' \
  | jq -f "${PENDING_JQ}" \
  | jq 'del(.reviewhog)'
