#!/usr/bin/env bash
# Tests for pending-reviews.jq, the mid-review verdict.
#
# The verdict decides which PR reviewers are still mid-review: a ReviewHog
# trigger comment, requested bot reviewers, and Veria AI's review of the head. ReviewHog completion uses machine
# markers and timestamps, except an updated status comment remains pending
# while its heading still says "reviewing".
#
# Usage: test-pending-reviews.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VERDICT_JQ="${SCRIPT_DIR}/../helpers/pending-reviews.jq"

passes=0
failures=0

# input '<field overrides json>' -> full verdict input with sane defaults
input() {
    jq -n --argjson over "$1" '{
        head_sha: "", timeline: [], reviews: [], comments: [], requested_users: [],
        veria_repo: null, now: "2026-08-12T12:00:00Z"
    } + $over'
}

# assert '<description>' '<overrides json>' '<jq expression>' '<expected>'
# expression is a raw jq filter (not a dotted getpath) so array-shaped output
# like `.pending | length` or `.pending[0].reviewer` can be asserted directly.
# A verdict crash is reported as a FAIL for that one case (with jq's error text)
# instead of aborting the whole suite via errexit.
assert() {
    local description="$1" over="$2" expr="$3" expected="$4"
    local actual
    if ! actual=$({ input "${over}" | jq -f "${VERDICT_JQ}" | jq -r "${expr} | tostring"; } 2>&1); then
        echo "FAIL: ${description}"
        echo "  verdict crashed: ${actual}"
        failures=$((failures + 1))
        return 0
    fi
    if [[ "${actual}" == "${expected}" ]]; then
        passes=$((passes + 1))
    else
        echo "FAIL: ${description}"
        echo "  ${expr}: expected '${expected}', got '${actual}'"
        failures=$((failures + 1))
    fi
}

# review_requested_event '<reviewer>' '<created_at>' -> a "review_requested" timeline event
review_requested_event() {
    jq -c -n --arg r "$1" --arg t "$2" \
        '{event: "review_requested", reviewer: $r, created_at: $t}'
}

# review '<login>' '<type>' '<body>' '<submitted_at or "null">' -> a review object
review() {
    jq -c -n --arg l "$1" --arg ty "$2" --arg b "$3" --arg s "$4" \
        '{login: $l, type: $ty, body: $b,
          submitted_at: ($s | if . == "null" then null else . end)}'
}

# comment '<login>' '<type>' '<body>' '<created_at>' '<updated_at>' -> an issue comment object
comment() {
    jq -c -n --arg l "$1" --arg ty "$2" --arg b "$3" --arg c "$4" --arg u "$5" \
        '{login: $l, type: $ty, body: $b, created_at: $c, updated_at: $u}'
}

REVIEWHOG_MARKER='# ReviewHog Report
<!-- reviewhog:published:abc:sha:flash -->'
DEEP_MARKER='# ReviewHog Report
<!-- reviewhog:published:abc:sha:full -->'

# trigger '<body>' '<created_at>' -> a person's trigger comment
trigger() {
    comment "haacked" "User" "$1" "$2" "$2"
}

# with_trigger '<created_at>' ['<extra jq object>'] -> input with one plain trigger
# comment at that time, merged with the extra fields. Extra comments append
# after the trigger.
with_trigger() {
    local extra="${2:-"{}"}"
    jq -n --argjson t "$(trigger "@posthog review" "$1")" --argjson x "${extra}" \
        '$x + {comments: ([$t] + ($x.comments // []))}'
}

T1="2026-08-12T10:00:00Z"
T2="2026-08-12T11:00:00Z"
T3="2026-08-12T12:00:00Z"

# ── Empty input ──────────────────────────────────────────────────────────────

assert "empty everything -> no pending, no warnings" \
    '{}' '.pending | length' "0"

assert "empty everything -> no warnings" \
    '{}' '.warnings | length' "0"

# ── Requested-reviewer entries ───────────────────────────────────────────────

assert "bot requested reviewer -> one pending entry" \
    "$(jq -n --argjson u "$(jq -c -n '{login: "greptile-apps[bot]", type: "Bot"}')" \
        '{requested_users: [$u]}')" \
    '.pending | length' "1"

assert "bot requested reviewer -> signal is requested_reviewer" \
    "$(jq -n --argjson u "$(jq -c -n '{login: "greptile-apps[bot]", type: "Bot"}')" \
        '{requested_users: [$u]}')" \
    '.pending[0].signal' "requested_reviewer"

assert "bot requested reviewer -> reviewer login preserved" \
    "$(jq -n --argjson u "$(jq -c -n '{login: "greptile-apps[bot]", type: "Bot"}')" \
        '{requested_users: [$u]}')" \
    '.pending[0].reviewer' "greptile-apps[bot]"

assert "copilot login with User type -> included via login match" \
    "$(jq -n --argjson u "$(jq -c -n '{login: "copilot-pull-request-reviewer[bot]", type: "User"}')" \
        '{requested_users: [$u]}')" \
    '.pending | length' "1"

assert "human handle containing copilot -> excluded" \
    "$(jq -n --argjson u "$(jq -c -n '{login: "copilot-fan", type: "User"}')" \
        '{requested_users: [$u]}')" \
    '.pending | length' "0"

assert "requested human -> excluded" \
    "$(jq -n --argjson u "$(jq -c -n '{login: "haacked", type: "User"}')" \
        '{requested_users: [$u]}')" \
    '.pending | length' "0"

# The wrapper's projection turns a missing login into "", never null; a raw
# null is tolerated (null reviewer in the entry) rather than crashing.
assert "null-login bot entry -> tolerated, still pending" \
    '{"requested_users": [{"login": null, "type": "Bot"}]}' \
    '.pending | length' "1"

# ── ReviewHog trigger comment: basic pending ────────────────────────────────

assert "trigger comment, no reviews/comments -> pending" \
    "$(with_trigger "${T1}")" '.pending | length' "1"

assert "trigger comment -> signal is comment" \
    "$(with_trigger "${T1}")" '.pending[0].signal' "comment"

assert "trigger comment -> since is the comment time" \
    "$(with_trigger "${T1}")" '.pending[0].since' "${T1}"

assert "deep trigger comment -> pending" \
    "$(jq -n --argjson t "$(trigger "@posthog review --deep" "${T1}")" '{comments: [$t]}')" \
    '.pending | length' "1"

assert "trigger with leading whitespace and capitals -> pending" \
    "$(jq -n --argjson t "$(trigger "  @PostHog Review --deep" "${T1}")" '{comments: [$t]}')" \
    '.pending | length' "1"

assert "comment that only mentions the trigger mid-sentence -> not pending" \
    "$(jq -n --argjson t "$(trigger "should I run @posthog review here?" "${T1}")" '{comments: [$t]}')" \
    '.pending | length' "0"

assert "comment starting with a longer word -> not pending" \
    "$(jq -n --argjson t "$(trigger "@posthog reviewers please look" "${T1}")" '{comments: [$t]}')" \
    '.pending | length' "0"

assert "bot comment with the trigger text -> not pending" \
    "$(jq -n --argjson c "$(comment "posthog[bot]" "Bot" "@posthog review" "${T1}" "${T1}")" '{comments: [$c]}')" \
    '.pending | length' "0"

# ── ReviewHog completion via marker review ──────────────────────────────────

assert "marker review after trigger -> not pending" \
    "$(with_trigger "${T1}" "$(jq -n --argjson r "$(review "posthog[bot]" "Bot" "${REVIEWHOG_MARKER}" "${T2}")" '{reviews: [$r]}')")" \
    '.pending | length' "0"

assert "trigger posted again after marker review -> pending again" \
    "$(jq -n --argjson t1 "$(trigger "@posthog review" "${T1}")" \
        --argjson t2 "$(trigger "@posthog review" "${T3}")" \
        --argjson r "$(review "posthog[bot]" "Bot" "${REVIEWHOG_MARKER}" "${T2}")" \
        '{comments: [$t1, $t2], reviews: [$r]}')" \
    '.pending | length' "1"

assert "trigger posted again after marker review -> since is the later trigger" \
    "$(jq -n --argjson t1 "$(trigger "@posthog review" "${T1}")" \
        --argjson t2 "$(trigger "@posthog review" "${T3}")" \
        --argjson r "$(review "posthog[bot]" "Bot" "${REVIEWHOG_MARKER}" "${T2}")" \
        '{comments: [$t1, $t2], reviews: [$r]}')" \
    '.pending[0].since' "${T3}"

# ── A --deep trigger needs a Deep review ────────────────────────────────────

assert "Standard review after a deep trigger -> still pending" \
    "$(jq -n --argjson t "$(trigger "@posthog review --deep" "${T1}")" \
        --argjson r "$(review "posthog[bot]" "Bot" "${REVIEWHOG_MARKER}" "${T2}")" \
        '{comments: [$t], reviews: [$r]}')" \
    '.pending | length' "1"

assert "Deep review after a deep trigger -> not pending" \
    "$(jq -n --argjson t "$(trigger "@posthog review --deep" "${T1}")" \
        --argjson r "$(review "posthog[bot]" "Bot" "${DEEP_MARKER}" "${T2}")" \
        '{comments: [$t], reviews: [$r]}')" \
    '.pending | length' "0"

assert "finished status comment after a deep trigger -> not pending" \
    "$(jq -n --argjson t "$(trigger "@posthog review --deep" "${T1}")" \
        --argjson c "$(comment "posthog[bot]" "Bot" "<!-- reviewhog:status:xyz --> Deep review done" "${T2}" "${T3}")" \
        '{comments: [$t, $c]}')" \
    '.pending | length' "0"

# ── A published review of the current head from before the trigger completes it
# ReviewHog answers a trigger at a head it already published a review of in that
# mode without starting a run, so no review lands after the trigger.

HEAD_SHA="1f0a2b3c4d5e6f708192a3b4c5d6e7f809a1b2c3"
OTHER_SHA="9e8d7c6b5a4f3e2d1c0b9a8f7e6d5c4b3a2f1e0d"

# before_trigger '<trigger body>' '<review login>' '<review body>' ['<review commit>']
# -> the review at T1 on that commit (HEAD_SHA by default), the trigger at T2, and
# the PR's head at HEAD_SHA
before_trigger() {
    jq -n --argjson t "$(trigger "$1" "${T2}")" \
        --argjson r "$(review "$2" "Bot" "$3" "${T1}")" --arg c "${4-${HEAD_SHA}}" --arg h "${HEAD_SHA}" \
        '{head_sha: $h, comments: [$t], reviews: [$r + {commit_id: $c}]}'
}

assert "Standard review of the head before a plain trigger -> not pending" \
    "$(before_trigger "@posthog review" "posthog[bot]" "${REVIEWHOG_MARKER}")" \
    '.pending | length' "0"

assert "Standard review of an older head before a plain trigger -> pending" \
    "$(before_trigger "@posthog review" "posthog[bot]" "${REVIEWHOG_MARKER}" "${OTHER_SHA}")" \
    '.pending | length' "1"

assert "Deep review of the head before a plain trigger -> not pending" \
    "$(before_trigger "@posthog review" "posthog[bot]" "${DEEP_MARKER}")" \
    '.pending | length' "0"

assert "Deep review of the head before a deep trigger -> not pending" \
    "$(before_trigger "@posthog review --deep" "posthog[bot]" "${DEEP_MARKER}")" \
    '.pending | length' "0"

assert "Standard review of the head before a deep trigger -> pending" \
    "$(before_trigger "@posthog review --deep" "posthog[bot]" "${REVIEWHOG_MARKER}")" \
    '.pending | length' "1"

# ReviewHog runs a requested round again at a head with only a clean reply, and
# that round can publish findings after the wait ends.
assert "clean reply on the head before a plain trigger -> pending" \
    "$(before_trigger "@posthog review" "posthog[bot]" "No findings. <!-- reviewhog:clean-reply:abc:${HEAD_SHA} -->")" \
    '.pending | length' "1"

assert "large pull request note on the head before a plain trigger -> pending" \
    "$(before_trigger "@posthog review" "posthog[bot]" "<!-- reviewhog:large-pr-note:abc:${HEAD_SHA} -->")" \
    '.pending | length' "1"

assert "another bot's review of the head quoting the marker -> pending" \
    "$(before_trigger "@posthog review" "copilot-pull-request-reviewer[bot]" "${REVIEWHOG_MARKER}")" \
    '.pending | length' "1"

assert "unknown head -> a review from before the trigger does not count" \
    "$(before_trigger "@posthog review" "posthog[bot]" "${REVIEWHOG_MARKER}" "" | jq '.head_sha = ""')" \
    '.pending | length' "1"

# ── posthog[bot] activity without the marker is not ReviewHog ──────────────

assert "posthog[bot] review WITHOUT marker after trigger -> still pending" \
    "$(with_trigger "${T1}" "$(jq -n --argjson r "$(review "posthog[bot]" "Bot" "just a plain review, no marker here" "${T2}")" '{reviews: [$r]}')")" \
    '.pending | length' "1"

assert "ReviewHog's acknowledgement reply after trigger -> still pending" \
    "$(with_trigger "${T1}" "$(jq -n --argjson c "$(comment "posthog[bot]" "Bot" "<!-- posthog-github-command:1 --> @haacked PostHog Review is reviewing this pull request." "${T2}" "${T2}")" '{comments: [$c]}')")" \
    '.pending | length' "1"

# ── The marker only counts from posthog[bot]: a bot quoting a report is not a
#    completion ────────────────────────────────────────────────────────────────

assert "another bot's review quoting the marker after trigger -> still pending" \
    "$(with_trigger "${T1}" "$(jq -n --argjson r "$(review "copilot-pull-request-reviewer[bot]" "Bot" "quoting: ${REVIEWHOG_MARKER}" "${T2}")" '{reviews: [$r]}')")" \
    '.pending | length' "1"

# ── ReviewHog completion via marker comment ─────────────────────────────────

assert "marker comment updated after trigger and after its own creation -> not pending" \
    "$(with_trigger "${T1}" "$(jq -n --argjson c "$(comment "posthog[bot]" "Bot" "<!-- reviewhog:status:xyz -->" "${T1}" "${T3}")" '{comments: [$c]}')")" \
    '.pending | length' "0"

assert "updated marker comment that is still reviewing -> still pending" \
    "$(with_trigger "${T1}" "$(jq -n --argjson c "$(comment "posthog[bot]" "Bot" "<!-- reviewhog:status:xyz --> ReviewHog is reviewing (step 3 of 6)" "${T2}" "${T3}")" '{comments: [$c]}')")" \
    '.pending | length' "1"

assert "status comment after a progress edit (Deep · reviewing) -> still pending" \
    "$(with_trigger "${T1}" "$(jq -n --argjson c "$(comment "posthog[bot]" "Bot" '<!-- reviewhog:status:xyz -->
### PostHog Review · Deep · reviewing `eb71424`

| Step | Status | Result |' "${T2}" "${T3}")" '{comments: [$c]}')")" \
    '.pending | length' "1"

assert "status comment edited to its finished heading (Deep · reviewed) -> not pending" \
    "$(with_trigger "${T1}" "$(jq -n --argjson c "$(comment "posthog[bot]" "Bot" '<!-- reviewhog:status:xyz -->
### PostHog Review · Deep · reviewed `eb71424`

Found 2 findings, all below the urgency threshold.' "${T2}" "${T3}")" '{comments: [$c]}')")" \
    '.pending | length' "0"

assert "fresh placeholder comment (updated_at == created_at) -> still pending" \
    "$(with_trigger "${T1}" "$(jq -n --argjson c "$(comment "posthog[bot]" "Bot" "<!-- reviewhog:status:xyz -->" "${T3}" "${T3}")" '{comments: [$c]}')")" \
    '.pending | length' "1"

# ── Strict ordering: a timestamp equal to the trigger's is not "after" it ────

assert "marker review submitted at exactly the trigger time -> still pending" \
    "$(with_trigger "${T1}" "$(jq -n --argjson r "$(review "posthog[bot]" "Bot" "${REVIEWHOG_MARKER}" "${T1}")" '{reviews: [$r]}')")" \
    '.pending | length' "1"

assert "marker comment updated at exactly the trigger time -> still pending" \
    "$(with_trigger "${T2}" "$(jq -n --argjson c "$(comment "posthog[bot]" "Bot" "<!-- reviewhog:status:xyz -->" "${T1}" "${T2}")" '{comments: [$c]}')")" \
    '.pending | length' "1"

# ── Marker reviews with no trigger ──────────────────────────────────────────

assert "Standard review with no trigger comment -> not pending" \
    "$(jq -n --argjson r "$(review "posthog[bot]" "Bot" "${REVIEWHOG_MARKER}" "${T2}")" '{reviews: [$r]}')" \
    '.pending | length' "0"

# ── Login-pattern completion path ───────────────────────────────────────────

assert "reviewhog[bot] review without marker after trigger -> not pending" \
    "$(with_trigger "${T1}" "$(jq -n --argjson r "$(review "reviewhog[bot]" "Bot" "no marker here" "${T2}")" '{reviews: [$r]}')")" \
    '.pending | length' "0"

# ── null timestamps are ignored ─────────────────────────────────────────────

assert "marker review with submitted_at null -> ignored, still pending" \
    "$(with_trigger "${T1}" "$(jq -n --argjson r "$(review "posthog[bot]" "Bot" "${REVIEWHOG_MARKER}" "null")" '{reviews: [$r]}')")" \
    '.pending | length' "1"

assert "trigger comment with created_at null -> ignored, not pending" \
    '{"comments": [{"login": "haacked", "type": "User", "body": "@posthog review", "created_at": null, "updated_at": null}]}' \
    '.pending | length' "0"

# ── Requested-reviewer since resolution ─────────────────────────────────────

assert "requested reviewer with matching review_requested event -> since equals it" \
    "$(jq -n --argjson u "$(jq -c -n '{login: "greptile-apps[bot]", type: "Bot"}')" \
        --argjson e "$(review_requested_event "greptile-apps[bot]" "${T1}")" \
        '{requested_users: [$u], timeline: [$e]}')" \
    '.pending[0].since' "${T1}"

assert "requested reviewer with no matching event -> since is null" \
    "$(jq -n --argjson u "$(jq -c -n '{login: "greptile-apps[bot]", type: "Bot"}')" \
        '{requested_users: [$u]}')" \
    '.pending[0].since' "null"

# GitHub logs Copilot's request under "Copilot" but returns the reviewer node as
# "copilot-pull-request-reviewer"; the join treats the aliases as one reviewer.
assert "copilot requested under an alias login -> since equals the timeline event" \
    "$(jq -n --argjson u "$(jq -c -n '{login: "copilot-pull-request-reviewer", type: "Bot"}')" \
        --argjson e "$(review_requested_event "Copilot" "${T1}")" \
        '{requested_users: [$u], timeline: [$e]}')" \
    '.pending[0].since' "${T1}"

assert "unrelated bot does not borrow another reviewer's request event -> since is null" \
    "$(jq -n --argjson u "$(jq -c -n '{login: "greptile-apps[bot]", type: "Bot"}')" \
        --argjson e "$(review_requested_event "Copilot" "${T1}")" \
        '{requested_users: [$u], timeline: [$e]}')" \
    '.pending[0].since' "null"

# ── ReviewHog round times for go's merge gate ───────────────────────────────

assert "no trigger -> no requested or completed time, no triggers" \
    '{}' '.reviewhog' '{"requested_at":null,"completed_at":null,"triggers":[]}'

assert "marker review after trigger -> completed_at is the review time" \
    "$(with_trigger "${T1}" "$(jq -n --argjson r "$(review "posthog[bot]" "Bot" "${REVIEWHOG_MARKER}" "${T2}")" '{reviews: [$r]}')")" \
    '[.reviewhog.requested_at, .reviewhog.completed_at]' "[\"${T1}\",\"${T2}\"]"

assert "no completion -> completed_at is null" \
    "$(with_trigger "${T1}")" \
    '.reviewhog.completed_at' "null"

assert "finished status comment -> completed_at is its updated_at" \
    "$(with_trigger "${T1}" "$(jq -n --argjson c "$(comment "posthog[bot]" "Bot" "<!-- reviewhog:status:xyz --> reviewed" "${T1}" "${T3}")" '{comments: [$c]}')")" \
    '.reviewhog.completed_at' "${T3}"

assert "two completion markers -> completed_at is the earlier one" \
    "$(with_trigger "${T1}" "$(jq -n --argjson r "$(review "posthog[bot]" "Bot" "${REVIEWHOG_MARKER}" "${T3}")" \
        --argjson c "$(comment "posthog[bot]" "Bot" "<!-- reviewhog:status:xyz --> reviewed" "${T1}" "${T2}")" \
        '{reviews: [$r], comments: [$c]}')")" \
    '.reviewhog.completed_at' "${T2}"

assert "--deep trigger with only a Standard review -> not completed" \
    "$(jq -n --argjson t "$(trigger "@posthog review --deep" "${T1}")" \
        --argjson r "$(review "posthog[bot]" "Bot" "${REVIEWHOG_MARKER}" "${T2}")" \
        '{comments: [$t], reviews: [$r]}')" \
    '.reviewhog.completed_at' "null"

assert "later trigger -> requested_at is the later trigger, earlier review does not complete it" \
    "$(jq -n --argjson t1 "$(trigger "@posthog review" "${T1}")" --argjson t2 "$(trigger "@posthog review" "${T3}")" \
        --argjson r "$(review "posthog[bot]" "Bot" "${REVIEWHOG_MARKER}" "${T2}")" \
        '{comments: [$t1, $t2], reviews: [$r]}')" \
    '[.reviewhog.requested_at, .reviewhog.completed_at]' "[\"${T3}\",null]"

assert "triggers lists the index of every person's trigger comment" \
    "$(jq -n --argjson a "$(comment "alice" "User" "nice!" "${T1}" "${T1}")" \
        --argjson t1 "$(trigger "@posthog review" "${T1}")" \
        --argjson b "$(comment "posthog[bot]" "Bot" "@posthog review" "${T2}" "${T2}")" \
        --argjson q "$(comment "alice" "User" "should we ask @posthog review?" "${T2}" "${T2}")" \
        --argjson t2 "$(trigger "@posthog review --deep" "${T3}")" \
        '{comments: [$a, $t1, $b, $q, $t2]}')" \
    '.reviewhog.triggers' '[1,4]'

# ── Malformed input tolerance ────────────────────────────────────────────────

assert "null comment body -> no crash, not pending" \
    '{"comments": [{"login": "haacked", "type": "User", "body": null, "created_at": "2026-08-12T10:00:00Z"}]}' \
    '.pending | length' "0"

# ── Output ordering ──────────────────────────────────────────────────────────
# ReviewHog first, then requested-reviewer entries in input order.

assert "ReviewHog entry sorts before requested-reviewer entries" \
    "$(with_trigger "${T1}" "$(jq -n --argjson u "$(jq -c -n '{login: "greptile-apps[bot]", type: "Bot"}')" '{requested_users: [$u]}')")" \
    '.pending[0].reviewer' "reviewhog"

assert "requested-reviewer entries keep input order" \
    "$(jq -n --argjson ua "$(jq -c -n '{login: "aaa-bot[bot]", type: "Bot"}')" \
        --argjson ub "$(jq -c -n '{login: "zzz-bot[bot]", type: "Bot"}')" \
        '{requested_users: [$ua, $ub]}')" \
    '[.pending[].reviewer]' '["aaa-bot[bot]","zzz-bot[bot]"]'

# ── Veria AI ─────────────────────────────────────────────────────────────────
# Veria reviews a PR when it is marked ready and after each push while it is ready.
# It keeps one issue comment and edits it in place. The comment's "### Reviews" list
# has one line per commit. The line for a commit reads "In progress" until Veria
# posts its review, even when its check run stays IN_PROGRESS for an hour after that.
# The fixtures copy the shape of the live GraphQL response for posthog-js#6094.

VERIA_APP=1723776
VERIA_CHECK="Veria AI - PR Review"
VERIA_LOGIN="veria-ai[bot]"
DRAFT_WARNING="Veria AI reviews this PR only after it is marked ready for review."
NOT_STARTED_WARNING="Veria AI did not start a review of ${HEAD_SHA:0:7}."
# Shares its first seven characters with HEAD_SHA.
SAME_SHORT_SHA="1f0a2b3ffffffffffffffffffffffffffffffff0"

V_SUITE="2026-08-12T10:00:00Z"
V_STARTED="2026-08-12T10:00:10Z"
V_NOW="2026-08-12T10:02:00Z"

# veria_repo '<spec json>' -> the query's data.repository object. Spec fields:
#   history:  the COMPLETED Veria run count of each recent merged PR   (default [1])
#   draft, fork: the PR's isDraft and isCrossRepository                (default false)
#   author:   the PR author's GraphQL __typename                       (default "User")
#   ready_at: the latest ReadyForReviewEvent's createdAt, or null       (default null)
#   created_at: the PR's createdAt, or null                             (default null)
#   oid:      the head commit the query saw                            (default HEAD_SHA)
#   suites:   the head's check suites, built with suite                (default [])
# The query's veriaSuites field holds the suites of Veria's app. Its checkSuites
# field holds only the earliest suite of any app, as checkSuites(first: 1) does.
veria_repo() {
    jq -c -n --argjson spec "$1" --arg head "${HEAD_SHA}" --argjson veria_app "${VERIA_APP}" '
        ({history: [1], draft: false, fork: false, author: "User", ready_at: null,
          created_at: null, oid: $head, suites: []} + $spec) as $s
        | {pullRequests: {nodes: [$s.history[]
             | {commits: {nodes: [{commit: {checkSuites: {nodes: [{checkRuns: {totalCount: .}}]}}}]}}]},
           pullRequest: {
             createdAt: $s.created_at,
             isDraft: $s.draft,
             isCrossRepository: $s.fork,
             author: {__typename: $s.author,
                      login: (if $s.author == "Bot" then "dependabot" else "haacked" end)},
             timelineItems: {nodes: [if $s.ready_at then {createdAt: $s.ready_at} else empty end]},
             commits: {nodes: [{commit: {
               oid: $s.oid,
               veriaSuites: {nodes: [$s.suites[] | select(.app.databaseId == $veria_app) | del(.app)]},
               checkSuites: {nodes: [$s.suites | sort_by(.createdAt) | .[:1][] | {createdAt}]}}}]}}}'
}

# suite '<app id>' '<created_at>' ['<run json>'...] -> a check suite node at the head
suite() {
    local app="$1" created="$2"
    shift 2
    jq -c -n --argjson app "${app}" --arg c "${created}" \
        '{createdAt: $c, app: {databaseId: $app}, checkRuns: {nodes: [$ARGS.positional[] | fromjson]}}' \
        --args "$@"
}

# run '<startedAt or "null">' ['<completedAt>'] -> a check run named like Veria's, COMPLETED when it has a completedAt
run() {
    jq -c -n --arg check "${VERIA_CHECK}" --arg t "$1" --arg completed "${2:-}" \
        '{name: $check, startedAt: (if $t == "null" then null else $t end),
          status: (if $completed == "" then "IN_PROGRESS" else "COMPLETED" end),
          completedAt: (if $completed == "" then null else $completed end)}'
}

# veria_line '<full sha>' '<status>' -> one "### Reviews" line, with Veria's U+2014 separator
veria_line() {
    jq -r -n --arg sha "$1" --arg st "$2" \
        '"- [`\($sha[:7])`](https://github.com/acme/widgets/pull/7/commits/\($sha)) — \($st)"'
}

# veria_body '<line>'... -> an overview comment body holding the lines
veria_body() {
    printf '### PR overview\n\nThis PR adds a flag.\n\n**PR risk:** 2/10\n\n### Reviews\n\n'
    printf '%s\n' "$@"
}

# first_state_body '<line>'... -> the body Veria posts first: only "### Reviews"
first_state_body() {
    printf '### Reviews\n\n'
    printf '%s\n' "$@"
}

# veria_comment '<body>' ['<updated_at>'] ['<login>'] ['<type>'] -> an issue comment
veria_comment() {
    comment "${3:-${VERIA_LOGIN}}" "${4:-Bot}" "$1" "${V_SUITE}" "${2:-${V_NOW}}"
}

# with_veria '<spec json>' ['<extra overrides json>'] -> verdict input at HEAD_SHA, at V_NOW
with_veria() {
    jq -n --arg h "${HEAD_SHA}" --arg now "${V_NOW}" --argjson repo "$(veria_repo "$1")" \
        --argjson x "${2:-"{}"}" '{head_sha: $h, now: $now, veria_repo: $repo} + $x'
}

# comments_json '<comment json>'... -> {comments: [...]}
comments_json() {
    jq -c -n '{comments: [$ARGS.positional[] | fromjson]}' --args "$@"
}

# veria_suites ['<run json>'...] -> a spec whose head has one Veria suite holding the runs
veria_suites() {
    jq -c -n --argjson s "$(suite "${VERIA_APP}" "${V_SUITE}" "$@")" '{suites: [$s]}'
}

HEAD_RUN="$(run "${V_STARTED}")"
RUNNING_SPEC="$(veria_suites "${HEAD_RUN}")"
HEAD_IN_PROGRESS="$(veria_line "${HEAD_SHA}" "In progress")"
HEAD_DONE="$(veria_line "${HEAD_SHA}" "1 new issue")"

# The one pending entry Veria contributes, or null.
VERIA_ENTRY='([.pending[] | select(.reviewer == "veria-ai[bot]")] | if length > 1 then error("several Veria entries") else .[0] end)'

# Detection

assert "veria_repo null -> veria is not applicable" \
    '{}' '.veria.state' "not_applicable"

assert "repo without Veria -> not applicable, reason no_veria" \
    "$(with_veria '{"history": []}')" '.veria | [.state, .reason]' '["not_applicable","no_veria"]'
assert "repo without Veria -> no pending entry" \
    "$(with_veria '{"history": []}')" "[${VERIA_ENTRY}, .veria.reason]" '[null,"no_veria"]'
assert "repo without Veria -> no warning" \
    "$(with_veria '{"history": []}')" '[(.warnings | length), .veria.reason]' '[0,"no_veria"]'

assert "history of bot PRs with Veria suites but no completed run -> no_veria" \
    "$(with_veria '{"history": [0, 0, 0]}')" '.veria.reason' "no_veria"

assert "one merged PR with a completed Veria run and nothing from Veria on this PR -> Veria applies" \
    "$(with_veria '{"history": [0, 0, 1]}')" '.veria | [.state, .reason]' '["pending",null]'

assert "empty history but this PR's head has a Veria run -> Veria applies" \
    "$(with_veria "$(jq -c -n --argjson s "${RUNNING_SPEC}" '$s + {history: []}')")" \
    '.veria.state' "pending"

assert "empty history but the PR has a Veria comment -> Veria applies" \
    "$(with_veria '{"history": []}' "$(comments_json "$(veria_comment "$(veria_body "${HEAD_DONE}")")")")" \
    '.veria.state' "done"

assert "empty history and a Veria-login comment from a User -> no_veria" \
    "$(with_veria '{"history": []}' "$(comments_json "$(veria_comment "$(veria_body "${HEAD_DONE}")" "${V_NOW}" "${VERIA_LOGIN}" User)")")" \
    '.veria.reason' "no_veria"

assert "empty history and a run with Veria's name in another app's suite -> no_veria" \
    "$(with_veria "$(jq -c -n --argjson s "$(suite 15368 "${V_SUITE}" "${HEAD_RUN}")" '{history: [], suites: [$s]}')")" \
    '.veria.reason' "no_veria"

# Applicability

assert "draft in a Veria repo -> not applicable, reason draft" \
    "$(with_veria '{"draft": true}')" '.veria | [.state, .reason]' '["not_applicable","draft"]'
assert "draft in a Veria repo -> no pending entry" \
    "$(with_veria '{"draft": true}')" "[${VERIA_ENTRY}, .veria.reason]" '[null,"draft"]'
assert "draft in a Veria repo -> the ready-for-review warning" \
    "$(with_veria '{"draft": true}')" '.warnings' "[\"${DRAFT_WARNING}\"]"

assert "fork PR -> not applicable, reason cross_repository" \
    "$(with_veria '{"fork": true}')" '.veria | [.state, .reason]' '["not_applicable","cross_repository"]'
assert "fork PR -> no pending entry" \
    "$(with_veria '{"fork": true}')" "[${VERIA_ENTRY}, .veria.reason]" '[null,"cross_repository"]'
assert "fork PR -> no warning" \
    "$(with_veria '{"fork": true}')" '[(.warnings | length), .veria.reason]' '[0,"cross_repository"]'

assert "bot-authored PR -> not applicable, reason bot_author" \
    "$(with_veria '{"author": "Bot"}')" '.veria | [.state, .reason]' '["not_applicable","bot_author"]'
assert "bot-authored PR -> no pending entry" \
    "$(with_veria '{"author": "Bot"}')" "[${VERIA_ENTRY}, .veria.reason]" '[null,"bot_author"]'
assert "bot-authored PR -> no warning" \
    "$(with_veria '{"author": "Bot"}')" '[(.warnings | length), .veria.reason]' '[0,"bot_author"]'

assert "a fork PR that is also a draft -> cross_repository and no warning" \
    "$(with_veria '{"fork": true, "draft": true}')" '[.veria.reason, (.warnings | length)]' '["cross_repository",0]'
assert "a bot-authored draft -> bot_author and no warning" \
    "$(with_veria '{"author": "Bot", "draft": true}')" '[.veria.reason, (.warnings | length)]' '["bot_author",0]'
assert "a draft in a repo without Veria -> no_veria and no warning" \
    "$(with_veria '{"history": [], "draft": true}')" '[.veria.reason, (.warnings | length)]' '["no_veria",0]'

# Done test: the head line under "### Reviews" in the newest Veria comment

assert "a run and head line '1 new issue' -> done" \
    "$(with_veria "${RUNNING_SPEC}" "$(comments_json "$(veria_comment "$(veria_body "${HEAD_DONE}")")")")" \
    "[.veria.state, ${VERIA_ENTRY}]" '["done",null]'

assert "a run and head line 'No new issues' -> done" \
    "$(with_veria "${RUNNING_SPEC}" "$(comments_json "$(veria_comment "$(veria_body "$(veria_line "${HEAD_SHA}" "No new issues")")")")")" \
    "[.veria.state, ${VERIA_ENTRY}]" '["done",null]'

assert "a run and head line '2 new issues, 1 fixed' -> done" \
    "$(with_veria "${RUNNING_SPEC}" "$(comments_json "$(veria_comment "$(veria_body "$(veria_line "${HEAD_SHA}" "2 new issues, 1 fixed")")")")")" \
    "[.veria.state, ${VERIA_ENTRY}]" '["done",null]'

assert "a run and head line 'In progress' -> one check_run entry since the run started" \
    "$(with_veria "${RUNNING_SPEC}" "$(comments_json "$(veria_comment "$(veria_body "${HEAD_IN_PROGRESS}")")")")" \
    "${VERIA_ENTRY}" "{\"reviewer\":\"veria-ai[bot]\",\"signal\":\"check_run\",\"since\":\"${V_STARTED}\"}"
assert "a run and head line 'In progress' -> the veria object" \
    "$(with_veria "${RUNNING_SPEC}" "$(comments_json "$(veria_comment "$(veria_body "${HEAD_IN_PROGRESS}")")")")" \
    '.veria | [.state, .head_sha, .since]' "[\"pending\",\"${HEAD_SHA}\",\"${V_STARTED}\"]"

assert "a run and no comment yet -> pending" \
    "$(with_veria "${RUNNING_SPEC}")" "${VERIA_ENTRY} | .signal" "check_run"

assert "a run with no startedAt and no comment -> pending since null" \
    "$(with_veria "$(veria_suites "$(run null)")")" "${VERIA_ENTRY} | [.signal, .since]" '["check_run",null]'

assert "head line 'in progress' in lower case -> pending" \
    "$(with_veria "${RUNNING_SPEC}" "$(comments_json "$(veria_comment "$(veria_body "$(veria_line "${HEAD_SHA}" "in progress")")")")")" \
    '.veria.state' "pending"

assert "head line 'IN PROGRESS' in capitals -> pending" \
    "$(with_veria "${RUNNING_SPEC}" "$(comments_json "$(veria_comment "$(veria_body "$(veria_line "${HEAD_SHA}" "IN PROGRESS")")")")")" \
    '.veria.state' "pending"

assert "a run, only an older commit's line is done -> pending" \
    "$(with_veria "${RUNNING_SPEC}" "$(comments_json "$(veria_comment "$(veria_body "$(veria_line "${OTHER_SHA}" "1 new issue")")")")")" \
    '.veria.state' "pending"

assert "first-state comment with only ### Reviews and the head line in progress -> pending" \
    "$(with_veria "${RUNNING_SPEC}" "$(comments_json "$(veria_comment "$(first_state_body "${HEAD_IN_PROGRESS}")")")")" \
    '.veria.state' "pending"

assert "first-state comment with only ### Reviews and the head line done -> done" \
    "$(with_veria "${RUNNING_SPEC}" "$(comments_json "$(veria_comment "$(first_state_body "${HEAD_DONE}")")")")" \
    '.veria.state' "done"

assert "a line whose short SHA matches the head but whose link holds another full SHA -> pending" \
    "$(with_veria "${RUNNING_SPEC}" "$(comments_json "$(veria_comment "$(veria_body "$(veria_line "${SAME_SHORT_SHA}" "1 new issue")")")")")" \
    '.veria.state' "pending"

assert "the done head line pasted by a person -> pending" \
    "$(with_veria "${RUNNING_SPEC}" "$(comments_json \
        "$(veria_comment "$(veria_body "${HEAD_IN_PROGRESS}")" "${V_STARTED}")" \
        "$(veria_comment "$(veria_body "${HEAD_DONE}")" "${V_NOW}" "haacked" User)")")" \
    '.veria.state' "pending"

assert "the done head line under Veria's login with type User -> pending" \
    "$(with_veria "${RUNNING_SPEC}" "$(comments_json \
        "$(veria_comment "$(veria_body "${HEAD_IN_PROGRESS}")" "${V_STARTED}")" \
        "$(veria_comment "$(veria_body "${HEAD_DONE}")" "${V_NOW}" "${VERIA_LOGIN}" User)")")" \
    '.veria.state' "pending"

assert "the done head line pasted by another bot -> pending" \
    "$(with_veria "${RUNNING_SPEC}" "$(comments_json \
        "$(veria_comment "$(veria_body "${HEAD_IN_PROGRESS}")" "${V_STARTED}")" \
        "$(veria_comment "$(veria_body "${HEAD_DONE}")" "${V_NOW}" "github-actions[bot]" Bot)")")" \
    '.veria.state' "pending"

# The newer comment comes first in the array, so array position cannot stand in for updated_at.
assert "two Veria comments, the older done and the newer in progress -> pending" \
    "$(with_veria "${RUNNING_SPEC}" "$(comments_json \
        "$(veria_comment "$(veria_body "${HEAD_IN_PROGRESS}")" "${V_NOW}")" \
        "$(veria_comment "$(veria_body "${HEAD_DONE}")" "${V_STARTED}")")")" \
    '.veria.state' "pending"

assert "two Veria comments, the older in progress and the newer done -> done" \
    "$(with_veria "${RUNNING_SPEC}" "$(comments_json \
        "$(veria_comment "$(veria_body "${HEAD_DONE}")" "${V_NOW}")" \
        "$(veria_comment "$(veria_body "${HEAD_IN_PROGRESS}")" "${V_STARTED}")")")" \
    '.veria.state' "done"

assert "an unknown status word -> done" \
    "$(with_veria "${RUNNING_SPEC}" "$(comments_json "$(veria_comment "$(veria_body "$(veria_line "${HEAD_SHA}" "Skipped")")")")")" \
    '.veria.state' "done"

# Only a "### Reviews" list line with a status counts as the head's line.
HEAD_LINK="https://github.com/acme/widgets/pull/7/commits/${HEAD_SHA}"
assert "a prose link to the head commit beside another commit's done line -> pending" \
    "$(with_veria "${RUNNING_SPEC}" "$(comments_json "$(veria_comment "$(veria_body \
        "See [the latest commit](${HEAD_LINK})." "$(veria_line "${OTHER_SHA}" "1 new issue")")")")")" \
    '.veria.state' "pending"

assert "a prose link to the head commit followed by words -> pending" \
    "$(with_veria "${RUNNING_SPEC}" "$(comments_json "$(veria_comment "$(veria_body \
        "See [the latest commit](${HEAD_LINK}) for the change.")")")")" \
    '.veria.state' "pending"

assert "the head's list line with no status after the link -> pending" \
    "$(with_veria "${RUNNING_SPEC}" "$(comments_json "$(veria_comment "$(veria_body \
        "- [\`${HEAD_SHA:0:7}\`](${HEAD_LINK})")")")")" \
    '.veria.state' "pending"

assert "the head's list line with only the separator after the link -> pending" \
    "$(with_veria "${RUNNING_SPEC}" "$(comments_json "$(veria_comment "$(veria_body \
        "- [\`${HEAD_SHA:0:7}\`](${HEAD_LINK}) —")")")")" \
    '.veria.state' "pending"

assert "a list line that links an issue first and the head commit second -> pending" \
    "$(with_veria "${RUNNING_SPEC}" "$(comments_json "$(veria_comment "$(veria_body \
        "$(veria_line "${OTHER_SHA}" "1 new issue")" "" "### Open issues (1)" "" \
        "- [Unvalidated input](https://github.com/acme/widgets/pull/7#discussion_r1) in [\`${HEAD_SHA:0:7}\`](${HEAD_LINK}) for the default value")")")")" \
    '.veria.state' "pending"

OLD_RUN_SUITE="$(suite "${VERIA_APP}" "2026-08-12T09:00:00Z" "$(run "2026-08-12T09:00:10Z")")"

assert "empty history and only a run from before the PR opened -> Veria still applies" \
    "$(with_veria "$(jq -c -n --argjson s "${OLD_RUN_SUITE}" '{history: [], suites: [$s], created_at: "2026-08-12T10:01:00Z"}')")" \
    '.veria | [.state, .reason]' '["pending",null]'

# The unfiltered checkSuites field holds only the earliest suite, here another app's.
# Veria's suite and its run reach the jq only through veriaSuites.
assert "Veria's run only in veriaSuites, its head line in progress -> pending since the run started" \
    "$(with_veria "$(jq -c -n --argjson a "$(suite 15368 "2026-08-12T09:55:00Z")" \
        --argjson v "$(suite "${VERIA_APP}" "${V_SUITE}" "${HEAD_RUN}")" '{suites: [$a, $v]}')" \
        "$(jq -c -n --argjson c "$(comments_json "$(veria_comment "$(veria_body "${HEAD_IN_PROGRESS}")")")" \
            '$c + {now: "2026-08-12T10:10:00Z"}')")" \
    "${VERIA_ENTRY}" \
    "{\"reviewer\":\"veria-ai[bot]\",\"signal\":\"check_run\",\"since\":\"${V_STARTED}\"}"

# The overview comment on posthog-js#6094, copied from the API with its real separators.
REAL_HEAD="b6be0e5aceb8da6c3cc7d275c0d95a7e6250e9d4"
REAL_BODY="$(jq -r -n '"### PR overview\n\nAll previously flagged issues have been addressed. No open security concerns remain on this pull request.\n\n**Fixed/addressed:** 18 · **PR risk:** 0/10\n\n### Reviews\n\n- [`b6be0e5`](https://github.com/PostHog/posthog-js/pull/6094/commits/b6be0e5aceb8da6c3cc7d275c0d95a7e6250e9d4) — 2 new issues, 1 fixed\n- [`6228f69`](https://github.com/PostHog/posthog-js/pull/6094/commits/6228f698451fa9d7856d8279f3e00df563ca6758) — 1 new issue\n- [`cdb8164`](https://github.com/PostHog/posthog-js/pull/6094/commits/cdb8164813ab0d57902702877803c5aefa2c1bc0) — 1 new issue"')"

assert "the live posthog-js#6094 comment beside a run at its head -> done" \
    "$(with_veria "$(jq -c -n --arg h "${REAL_HEAD}" --argjson s "${RUNNING_SPEC}" '$s + {oid: $h}')" \
        "$(jq -c -n --arg h "${REAL_HEAD}" --argjson c "$(comments_json "$(veria_comment "${REAL_BODY}")")" '$c + {head_sha: $h}')")" \
    '.veria.state' "done"

assert "the live posthog-js#6094 comment at a head it has no line for -> pending" \
    "$(with_veria "${RUNNING_SPEC}" "$(comments_json "$(veria_comment "${REAL_BODY}")")")" \
    '.veria.state' "pending"

# A check suite belongs to an app and a commit, so the head can carry a run from another PR at the
# same SHA. A run never completes the review, whatever it reports.
assert "a run and no comment, an hour later -> still pending" \
    "$(with_veria "${RUNNING_SPEC}" '{"now": "2026-08-12T11:02:00Z"}')" \
    '.veria | [.state, .since]' "[\"pending\",\"${V_STARTED}\"]"

assert "a COMPLETED run and no comment -> pending" \
    "$(with_veria "$(veria_suites "$(run "${V_STARTED}" "${V_NOW}")")")" \
    '.veria | [.state, .since]' "[\"pending\",\"${V_STARTED}\"]"

assert "a COMPLETED run and only another commit's done line -> pending" \
    "$(with_veria "$(veria_suites "$(run "${V_STARTED}" "${V_NOW}")")" "$(comments_json "$(veria_comment "$(veria_body "$(veria_line "${OTHER_SHA}" "1 new issue")")")")")" \
    '.veria.state' "pending"

assert "a later COMPLETED run beside an earlier one and head line 'In progress' -> pending since the later start" \
    "$(with_veria "$(veria_suites "$(run "${V_NOW}" "2026-08-12T10:03:00Z")" "${HEAD_RUN}")" "$(comments_json "$(veria_comment "$(veria_body "${HEAD_IN_PROGRESS}")")")")" \
    '.veria | [.state, .since]' "[\"pending\",\"${V_NOW}\"]"

assert "a run and head line 'In progress' in a comment last updated before the run started -> pending" \
    "$(with_veria "${RUNNING_SPEC}" "$(comments_json "$(veria_comment "$(veria_body "${HEAD_IN_PROGRESS}")" "${V_SUITE}")")")" \
    '.veria.state' "pending"

# The run list is read before the comments, so Veria can start a run and post its line between the two reads.
assert "no run, head line 'In progress', six minutes after the anchor -> pending since null" \
    "$(with_veria "$(veria_suites)" "$(jq -c -n --argjson c "$(comments_json "$(veria_comment "$(veria_body "${HEAD_IN_PROGRESS}")")")" \
        '$c + {now: "2026-08-12T10:06:00Z"}')")" \
    "[.veria.state, (${VERIA_ENTRY} | .since), (.warnings | length)]" '["pending",null,0]'

assert "no run, a done head line, six minutes after the anchor -> done" \
    "$(with_veria "$(veria_suites)" "$(jq -c -n --argjson c "$(comments_json "$(veria_comment "$(veria_body "${HEAD_DONE}")")")" \
        '$c + {now: "2026-08-12T10:06:00Z"}')")" \
    '[.veria.state, (.warnings | length)]' '["done",0]'

# Veria reviewed the head commit once its line is done. A later run at the same commit does not reopen the review.
assert "a done head line in a comment last updated before a run started -> done" \
    "$(with_veria "$(veria_suites "$(run "${V_NOW}")")" "$(comments_json "$(veria_comment "$(veria_body "${HEAD_DONE}")" "${V_STARTED}")")")" \
    '.veria.state' "done"

assert "a done head line from before the ready event -> done" \
    "$(with_veria "$(jq -c -n --argjson s "${RUNNING_SPEC}" '$s + {ready_at: "2026-08-12T10:01:00Z"}')" \
        "$(comments_json "$(veria_comment "$(veria_body "${HEAD_DONE}")" "${V_STARTED}")")")" \
    '.veria.state' "done"

# Only the "### Reviews" section holds the head's line.
assert "a bullet under ### PR overview whose first link is the head commit -> pending" \
    "$(with_veria "${RUNNING_SPEC}" "$(comments_json "$(veria_comment "$(printf '%s\n' "### PR overview" "" \
        "- [Latest commit](${HEAD_LINK}) updates the default value" "" "### Reviews" "" "$(veria_line "${OTHER_SHA}" "1 new issue")")")")")" \
    '.veria.state' "pending"

assert "a done head line under a heading after ### Reviews -> pending" \
    "$(with_veria "${RUNNING_SPEC}" "$(comments_json "$(veria_comment "$(veria_body \
        "$(veria_line "${OTHER_SHA}" "1 new issue")" "" "### Open issues (1)" "" "${HEAD_DONE}")")")")" \
    '.veria.state' "pending"

assert "a done head line in a comment with no ### Reviews heading -> pending" \
    "$(with_veria "${RUNNING_SPEC}" "$(comments_json "$(veria_comment "${HEAD_DONE}")")")" \
    '.veria.state' "pending"

assert "a done head line under ### Reviews with CRLF line endings -> done" \
    "$(with_veria "${RUNNING_SPEC}" "$(comments_json "$(veria_comment "$(printf '%s\r\n' "### Reviews" "" "${HEAD_DONE}")")")")" \
    '.veria.state' "done"

# The head's line counts only in the first "### Reviews" section, and only at column 0. The section
# holds blank lines and list lines. Any other line ends it.
OLD_DONE="$(veria_line "${OTHER_SHA}" "1 new issue")"

# assert_body '<description>' '<expected veria.state>' '<body line>'...
assert_body() {
    local description="$1" expected="$2"
    shift 2
    assert "${description}" \
        "$(with_veria "${RUNNING_SPEC}" "$(comments_json "$(veria_comment "$(printf '%s\n' "$@")")")")" \
        '.veria.state' "${expected}"
}

assert_body "the head's 'No new issues' line -> done" "done" \
    "### Reviews" "" "$(veria_line "${HEAD_SHA}" "No new issues")"
assert_body "the head's line with a * list marker -> done" "done" \
    "### Reviews" "" "* ${HEAD_DONE#- }"
assert_body "the head's done line after another commit's line -> done" "done" \
    "### Reviews" "" "${OLD_DONE}" "${HEAD_DONE}"
assert_body "### Reviews with trailing spaces -> done" "done" \
    "### Reviews  " "" "${HEAD_DONE}"

assert_body "a done head line indented four spaces after a blank line -> pending" pending \
    "### Reviews" "" "    $(veria_line "${HEAD_SHA}" "No new issues")"
assert_body "a done head line indented one space -> pending" pending \
    "### Reviews" "" " ${HEAD_DONE}"
assert_body "a done head line indented by a tab -> pending" pending \
    "### Reviews" "" "$(printf '\t%s' "${HEAD_DONE}")"
assert_body "a done head line after a line indented four spaces -> pending" pending \
    "### Reviews" "" "${OLD_DONE}" "" "    example:" "${HEAD_DONE}"
assert_body "a done head line with a + list marker -> pending" pending \
    "### Reviews" "" "+ ${HEAD_DONE#- }"
assert_body "a done head line behind a quote marker -> pending" pending \
    "### Reviews" "" "> ${HEAD_DONE}"
assert_body "a done head line under an indented ### Reviews -> pending" pending \
    "  ### Reviews" "" "${HEAD_DONE}"
assert_body "a done head line under #### Reviews -> pending" pending \
    "#### Reviews" "" "${HEAD_DONE}"

assert_body "a head-commit bullet under a ### PR overview indented two spaces -> pending" pending \
    "### Reviews" "" "Earlier reviews are listed below." "  ### PR overview" "" \
    "- [Latest commit](${HEAD_LINK}) updates the default value"
assert_body "a done head line after a paragraph under ### Reviews -> pending" pending \
    "### Reviews" "" "Example:" "${HEAD_DONE}"
assert_body "a done head line inside an HTML comment under ### Reviews -> pending" pending \
    "### Reviews" "" "<!--" "${HEAD_DONE}" "-->"
assert_body "a done head line under a second ### Reviews -> pending" pending \
    "### Reviews" "" "${OLD_DONE}" "" "### Open issues (1)" "" "### Reviews" "" "${HEAD_DONE}"

assert_body "a fenced example holding ### Reviews and a done head line, the real section without one -> pending" pending \
    "### PR overview" "" '```markdown' "### Reviews" "" "${HEAD_DONE}" '```' "" "### Reviews" "" "${OLD_DONE}"
assert_body "the same example in a ~~~ fence -> pending" pending \
    "### PR overview" "" '~~~markdown' "### Reviews" "" "${HEAD_DONE}" '~~~' "" "### Reviews" "" "${OLD_DONE}"
assert_body "a done head line fenced under the real ### Reviews -> pending" pending \
    "### Reviews" "" "${OLD_DONE}" "" '```' "${HEAD_DONE}" '```'
assert_body "a done head line after a fence line with no closing line -> pending" pending \
    "### Reviews" "" '```' "${HEAD_DONE}"
assert_body "a done head line after a fence in a list item and a fence at column 0 -> pending" pending \
    "### Reviews" "" "${OLD_DONE}" "- example:" '  ```' "  text" '```' "${HEAD_DONE}" '```'
assert_body "a done head line after a fence line behind a list marker -> pending" pending \
    "### Reviews" "" "${OLD_DONE}" '- ```' '```' "${HEAD_DONE}"
assert_body "a done head line under ### Reviews inside a fence indented four spaces -> pending" pending \
    '    ```' "### Reviews" "" "${HEAD_DONE}" '    ```'
assert_body "a done head line under ### Reviews after a fenced block that closed -> pending" pending \
    "### PR overview" "" '```js' "const a = 1" '```' "" "### Reviews" "" "${HEAD_DONE}"
assert_body "a done head line followed by a fence line -> pending" pending \
    "### Reviews" "" "${HEAD_DONE}" "" '~~~' "text" '~~~'

# A comment that holds a code fence line, "<!--", or "<pre" can show Markdown that the line scan
# does not model, so Veria stays pending whatever the scan, the runs, and the grace window say.
assert_body "a <!-- block holding ### Reviews and a done head line above the real section in progress -> pending" pending \
    "<!--" "### Reviews" "" "${HEAD_DONE}" "-->" "" "### Reviews" "" "${HEAD_IN_PROGRESS}"
assert_body "a <!-- that opens on a line with other text, above the real section in progress -> pending" pending \
    "Overview <!-- ### Reviews" "" "### Reviews" "" "${HEAD_DONE}" "-->" "" "### Reviews" "" "${HEAD_IN_PROGRESS}"
assert_body "a <pre> block holding ### Reviews and a done head line above the real section in progress -> pending" pending \
    "<pre>" "### Reviews" "" "${HEAD_DONE}" "</pre>" "" "### Reviews" "" "${HEAD_IN_PROGRESS}"
assert_body "the same block in an uppercase <PRE> with an attribute -> pending" pending \
    '<PRE lang="markdown">' "### Reviews" "" "${HEAD_DONE}" "</PRE>" "" "### Reviews" "" "${HEAD_IN_PROGRESS}"

# assert_unreadable_without_run '<description>' '<body line>'... -> pending with no warning, 20 minutes after the anchor
assert_unreadable_without_run() {
    local description="$1"
    shift
    assert "${description}" \
        "$(with_veria "$(veria_suites)" "$(jq -c -n --argjson c "$(comments_json "$(veria_comment "$(printf '%s\n' "$@")")")" \
            '$c + {now: "2026-08-12T10:20:00Z"}')")" \
        "[.veria.state, (${VERIA_ENTRY} | .since), (.warnings | length)]" '["pending",null,0]'
}

assert_unreadable_without_run "no run, head line 'In progress' above a fenced block, 20 minutes after the anchor -> pending" \
    "### Reviews" "" "${HEAD_IN_PROGRESS}" "" '```' "example" '```'
assert_unreadable_without_run "no run, head line 'In progress' above a ~~~ fence indented two spaces, 20 minutes after the anchor -> pending" \
    "### Reviews" "" "${HEAD_IN_PROGRESS}" "" '  ~~~' "example" '  ~~~'
assert_unreadable_without_run "no run, a done head line above a fenced block, 20 minutes after the anchor -> pending" \
    "### Reviews" "" "${HEAD_DONE}" "" '```' "example" '```'
assert_unreadable_without_run "no run, only another commit's line and a <!-- marker, 20 minutes after the anchor -> pending" \
    "### Reviews" "" "${OLD_DONE}" "" "<!-- marker -->"
assert_unreadable_without_run "no run, only another commit's line and a <pre> block, 20 minutes after the anchor -> pending" \
    "### Reviews" "" "${OLD_DONE}" "" "<pre>text</pre>"

assert "a run with Veria's name in another app's suite is not Veria's run" \
    "$(with_veria "$(jq -c -n --argjson a "$(suite 15368 "${V_SUITE}" "${HEAD_RUN}")" '{suites: [$a]}')" '{"now": "2026-08-12T10:06:00Z"}')" \
    '.veria.state' "not_started"

# Grace window: no Veria run at the head yet

assert "no run, now two minutes after the Veria suite -> pending since the suite" \
    "$(with_veria "$(veria_suites)")" \
    "${VERIA_ENTRY}" "{\"reviewer\":\"veria-ai[bot]\",\"signal\":\"check_run\",\"since\":\"${V_SUITE}\"}"
assert "no run, now two minutes after the Veria suite -> veria.since is the suite" \
    "$(with_veria "$(veria_suites)")" '.veria | [.state, .since]' "[\"pending\",\"${V_SUITE}\"]"

assert "no run, an old suite but a ready event one minute ago -> pending since the ready event" \
    "$(with_veria "$(jq -c -n --argjson s "$(suite "${VERIA_APP}" "2026-08-12T09:00:00Z")" \
        '{suites: [$s], ready_at: "2026-08-12T10:01:00Z"}')")" \
    "${VERIA_ENTRY} | .since" "2026-08-12T10:01:00Z"

assert "no run, a ready event older than the suite -> since is the suite" \
    "$(with_veria "$(jq -c -n --argjson s "$(suite "${VERIA_APP}" "${V_SUITE}")" \
        '{suites: [$s], ready_at: "2026-08-12T09:00:00Z"}')")" \
    "${VERIA_ENTRY} | .since" "${V_SUITE}"

assert "no run, no Veria suite, another app's suite one minute ago -> pending since that suite" \
    "$(with_veria "$(jq -c -n --argjson s "$(suite 15368 "2026-08-12T10:01:00Z")" '{suites: [$s]}')")" \
    "${VERIA_ENTRY} | .since" "2026-08-12T10:01:00Z"

assert "no run, no Veria suite -> the anchor is the earliest suite of any app" \
    "$(with_veria "$(jq -c -n --argjson a "$(suite 15368 "2026-08-12T10:01:00Z")" \
        --argjson b "$(suite 8329 "2026-08-12T09:55:00Z")" '{suites: [$a, $b]}')")" \
    '[.veria.state, (.pending | length)]' '["not_started",0]'

assert "no run, a Veria suite six minutes old beside a newer suite of another app -> not started" \
    "$(with_veria "$(jq -c -n --argjson a "$(suite 15368 "2026-08-12T10:01:00Z")" \
        --argjson v "$(suite "${VERIA_APP}" "2026-08-12T09:56:00Z")" '{suites: [$a, $v]}')")" \
    '.veria.state' "not_started"

assert "no run, now 299 seconds after the anchor -> pending" \
    "$(with_veria "$(veria_suites)" '{"now": "2026-08-12T10:04:59Z"}')" '.veria.state' "pending"

assert "no run, now 301 seconds after the anchor -> not started" \
    "$(with_veria "$(veria_suites)" '{"now": "2026-08-12T10:05:01Z"}')" '.veria.state' "not_started"

assert "no run, now six minutes after the anchor -> no pending entry" \
    "$(with_veria "$(veria_suites)" '{"now": "2026-08-12T10:06:00Z"}')" \
    "[.veria.state, ${VERIA_ENTRY}]" '["not_started",null]'
assert "no run, now six minutes after the anchor -> the warning names the short head SHA" \
    "$(with_veria "$(veria_suites)" '{"now": "2026-08-12T10:06:00Z"}')" \
    '.warnings' "[\"${NOT_STARTED_WARNING}\"]"

assert "no run, an old suite, the PR opened one minute ago -> pending since the PR opened" \
    "$(with_veria "$(jq -c -n --argjson s "$(suite "${VERIA_APP}" "2026-08-12T09:00:00Z")" \
        '{suites: [$s], created_at: "2026-08-12T10:01:00Z"}')")" \
    "${VERIA_ENTRY} | .since" "2026-08-12T10:01:00Z"

# GitHub can show a new head before it registers any check suite for it.
assert "no suites at the head, a ready event two hours ago -> pending since null" \
    "$(with_veria '{"ready_at": "2026-08-12T08:00:00Z", "created_at": "2026-08-12T07:00:00Z"}')" \
    '.veria | [.state, .since]' '["pending",null]'

assert "no suites at the head, a ready event one minute ago -> pending since null" \
    "$(with_veria '{"ready_at": "2026-08-12T10:01:00Z"}')" \
    '.veria | [.state, .since]' '["pending",null]'

assert "no suites and no ready event -> pending since null" \
    "$(with_veria '{}')" \
    "[.veria.state, ${VERIA_ENTRY}]" '["pending",{"reviewer":"veria-ai[bot]","signal":"check_run","since":null}]'

assert "no suites and no ready event an hour later -> still pending" \
    "$(with_veria '{}' '{"now": "2026-08-12T11:02:00Z"}')" '.veria.state' "pending"

# Head mismatch: a push landed between the REST read of the head and the query.

assert "the query's head differs from head_sha -> pending since null" \
    "$(with_veria "$(jq -c -n --arg o "${OTHER_SHA}" --argjson s "$(veria_suites "$(run "${V_STARTED}")")" '$s + {oid: $o}')")" \
    "[.veria.state, (${VERIA_ENTRY} | .since)]" '["pending",null]'

# Ordering beside the other reviewers

assert "ReviewHog, then requested reviewers, then Veria" \
    "$(with_trigger "${T1}" "$(with_veria "${RUNNING_SPEC}" '{"requested_users": [{"login": "greptile-apps[bot]", "type": "Bot"}]}')")" \
    '[.pending[].reviewer]' '["reviewhog","greptile-apps[bot]","veria-ai[bot]"]'

echo ""
echo "Passed: ${passes}, Failed: ${failures}"
[[ "${failures}" -eq 0 ]]
