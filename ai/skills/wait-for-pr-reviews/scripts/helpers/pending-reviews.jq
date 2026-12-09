# pending-reviews.jq - Pure verdict for which reviewers are still mid-review on a PR.
#
# Three kinds of in-flight review are detected:
#
#   comment             ReviewHog: a person's `@posthog review` comment (optionally
#                       with `--deep`) starts a round. The comment stays on the PR
#                       after the round completes, so its presence alone is not
#                       "pending". The verdict pairs the latest one with the absence
#                       of a marked completion since it was posted.
#   requested_reviewer  Copilot, Greptile, and any other bot among the PR's
#                       requested reviewers. GitHub clears a user entry when its
#                       review is submitted, so presence alone IS "pending". Teams
#                       are excluded upstream: a team request lingers until a human
#                       member reviews, which a bot's review never satisfies.
#   check_run           Veria AI (GitHub App 1723776, REST login veria-ai[bot]). It
#                       reviews a ready PR on every push and is never a requested
#                       reviewer. See the Veria section below.
#
# ReviewHog posts as posthog[bot], not from a "reviewhog" login. Its reviews and
# comments carry HTML markers (`<!-- reviewhog:published:…:<mode> -->` on the review,
# `<!-- reviewhog:status:… -->` on a status comment posted as a placeholder and
# edited in place as the round progresses and when it finishes). A marked review
# submitted after the trigger comment completes the round. A marked status comment
# also completes the round when updated after the trigger and its own creation,
# unless it still contains the word "reviewing". Every progress edit has the
# heading "PostHog Review · Deep · reviewing", and the finished one says
# "reviewed". A comment whose updated_at equals its created_at is the fresh
# placeholder, i.e. the round just started.
#
# ReviewHog also runs a Standard round on its own when a PR opens. That round's
# review carries the `:flash` mode, and a Deep round's review carries `:full`. A
# Standard review can land after a `--deep` trigger, so a `--deep` trigger counts
# only a `:full` review as its completion.
#
# A trigger at a head that already has a published review in that mode starts no
# run, so no review lands after it. A `published` review whose commit is the
# current head therefore completes the round whenever it was submitted. A clean
# Standard round's `clean-reply` review does not count this way, because ReviewHog
# runs a requested round again at that head and can publish findings after it.
# A Deep review also completes a plain trigger, because ReviewHog refuses a Standard
# request once the PR has a Deep review.
#
# Only posthog[bot]'s markers count: a different bot quoting a ReviewHog report (or
# echoing injected text) must not read as a completion, or the wait would end
# while the real round is still running. The `review-?hog` login pattern is a
# forward hedge for ReviewHog ever gaining its own app identity. A bot's comment
# never counts as a trigger, so ReviewHog's own replies cannot start a wait.
#
# Veria keeps one issue comment and edits it in place. Its "### Reviews" list has
# one line per commit, `- [<short>](…/commits/<full sha>) — <status>`. The
# status reads "In progress" until Veria posts its review. Veria is done at the
# head when the newest-updated comment from veria-ai[bot] with type Bot has a head
# line whose status is anything else, or when Veria's newest run at the head is
# COMPLETED. The check run can stay IN_PROGRESS for an hour after the review
# posts, so the comment line, not the run, is the main completion signal. Any
# other status wording counts as done, so a wording change ends the wait instead
# of hanging it. The head's line is a list line whose first link is the head
# commit and that has status text after the link. A COMPLETED run does not count
# when the head's line reads "In progress" in a comment updated after the run
# completed, because a rerun at the same head started after that run.
#
# A check suite belongs to an app and a commit, not to a PR. The head can carry
# a run from another PR at the same SHA. A run counts only when it started
# at or after the later of this PR's creation and its latest ready-for-review
# event. A run that never started has no startedAt, so it counts by when it
# completed. The newest run is the one with the highest databaseId. A done
# head line counts only when the comment was updated at or after the newest run
# started, because a rerun at the same head starts before Veria edits the line
# back to "In progress". With no run that counts, the comment must be updated at
# or after that same PR time. Beside a run that has not started, a done head
# line does not count.
#
# Veria applies only when the repo uses it: a recent merged PR has a completed
# Veria run, or this PR's head has a Veria run, or Veria commented on this PR.
# Veria skips fork PRs and bot-authored PRs, and it reviews a draft only after
# the draft is marked ready. Its run starts about 15 seconds after a push or a
# ready flip. With no run at the head, Veria counts as pending for 300 seconds
# after the anchor: the latest of the head's Veria suite (or, without one, the
# head's earliest suite), the PR's creation, and the latest ready-for-review
# event. After that it is not_started, with a warning and no pending entry. With
# no suite at the head, GitHub has not registered the push yet, so Veria is
# pending, however old the ready event is. A query
# head that differs from head_sha means a push landed between reads, so Veria is
# pending until the next check.
#
# Timestamps are the API's UTC `Z` strings, so ordering is a string compare.
# The jq never reads the clock: `now` is an input.
#
# Input (stdin), one object gathered by check-pending-reviews.sh:
#   { head_sha: <the PR's head commit>,
#     timeline: [{event: "review_requested", reviewer, created_at}],
#     reviews: [{login, type, body, commit_id, submitted_at}],
#     comments: [{login, type, body, created_at, updated_at}],
#     requested_users: [{login, type}],   # type: GraphQL __typename
#     veria_repo: <veria.graphql's data.repository, or null for a repo without Veria>,
#     now: <the current time as an ISO UTC string> }
# Output: { pending: [{reviewer, signal: "comment"|"requested_reviewer"|"check_run", since}],
#           reviewhog: {requested_at, completed_at, triggers},
#           veria: {state, reason, head_sha, since},
#           warnings: [<string>] }
#   since: when the trigger comment was posted (comment), the review was
#   requested (requested_reviewer), or Veria's run started or its grace window
#   opened (check_run); null when nothing dates it.
#   reviewhog.requested_at: when the latest trigger comment was posted, or null.
#   reviewhog.completed_at: the earliest completion marker, or null when the round
#   has not finished. A published review of the head can predate requested_at. go's merge-gate.py compares it with the
#   time reviews were addressed.
#   reviewhog.triggers: the index in the input comments of every trigger comment.
#   go's merge-gate.py does not refuse a merge over these comments.
#   veria.state: "not_applicable", "pending", "done", or "not_started".
#   veria.reason: why Veria does not apply ("no_veria", "cross_repository",
#   "bot_author", or "draft"), else null.
#   veria.since: the pending entry's since, else null. go reads veria.state.

# lib/copilot-logins.json is a copy of bin/lib/copilot-logins.json, which
# sync-portable-skills.sh writes. A data import binds the file's JSON texts as an
# array, so the login list is its first element.
import "copilot-logins" as $copilot_logins {search: "../lib"};

def REVIEWHOG_MARKER: "<!-- reviewhog:";
def REVIEWHOG_POSTING_LOGIN: "posthog[bot]";

# The match is exact, not a substring match, so a human handle that merely
# contains "copilot" stays a human.
def is_copilot_login:
  ascii_downcase as $login | any($copilot_logins::copilot_logins[0][]; . == $login);

# GitHub records Copilot's `review_requested` timeline event under the login
# "Copilot" while the reviewRequests node carries "copilot-pull-request-reviewer",
# so dating the request needs an alias-aware match, not string equality.
def same_reviewer($a; $b):
  ((($a // "") | ascii_downcase) == (($b // "") | ascii_downcase))
  or ((($a // "") | is_copilot_login) and (($b // "") | is_copilot_login));

def is_reviewhog_login: ascii_downcase | test("review-?hog");
def is_reviewhog_actor:
  (.type == "Bot")
  and (((.login // "") | is_reviewhog_login)
       or ((((.login // "") | ascii_downcase) == REVIEWHOG_POSTING_LOGIN)
           and ((.body // "") | contains(REVIEWHOG_MARKER))));
def is_reviewhog_in_progress:
  (.body // "") | ascii_downcase | test("\\breviewing\\b");
def is_reviewhog_trigger:
  (.type != "Bot") and ((.body // "") | ascii_downcase | test("^\\s*@posthog\\s+review(\\s|$)"));
def is_deep_trigger: (.body // "") | ascii_downcase | test("\\s--deep(\\s|$)");
def is_deep_review: (.body // "") | test("<!-- reviewhog:published:[^>]*:full -->");
def is_published_review: (.body // "") | contains("<!-- reviewhog:published:");

def VERIA_LOGIN: "veria-ai[bot]";
def VERIA_CHECK: "Veria AI - PR Review";
def VERIA_GRACE_SECONDS: 300;

def is_veria_comment: .login == VERIA_LOGIN and .type == "Bot";

# Whether the comment's line for the full head SHA shows a finished review, or
# null when the comment has no line for it.
def veria_line_done($head):
  [ (.body // "") | splits("\n")
    | capture("^\\s*[-*] \\[[^\\]]*\\]\\((?<url>[^)]*)\\)(?<status>.*)$")
    | select(.url | endswith("/commits/\($head)"))
    | .status | select(test("[[:alnum:]]"))
    | test("in progress"; "i") | not ]
  | if length == 0 then null else all end;

def veria($in; $head):
  ($in.veria_repo // null) as $repo
  | ($repo.pullRequest // {}) as $pr
  | ($pr.commits.nodes[0].commit // {}) as $commit
  | [ $commit.veriaSuites.nodes[]? ] as $veria_suites
  | [ $veria_suites[] | .checkRuns.nodes[]? | select(.name == VERIA_CHECK) ] as $runs
  | ([ $pr.createdAt, $pr.timelineItems.nodes[0].createdAt? ] | map(select(. != null)) | max) as $pr_at
  | ($runs | map(select((.startedAt // .completedAt) as $at | $pr_at == null or $at == null or $at >= $pr_at))
     | max_by(.databaseId)) as $run
  | ([ $in.comments[]? | select(is_veria_comment) ] | max_by(.updated_at)) as $comment
  | ($comment | veria_line_done($head)) as $line
  | ($line == true
     and (if $run == null then $pr_at == null or $comment.updated_at >= $pr_at
          else $run.startedAt != null and $comment.updated_at >= $run.startedAt end)) as $line_done
  | ($line == false and $run.completedAt != null and $comment.updated_at > $run.completedAt) as $restarted
  | (any($repo.pullRequests.nodes[]?.commits.nodes[]?.commit.checkSuites.nodes[]?;
         (.checkRuns.totalCount // 0) > 0)
     or ($runs | length) > 0 or $comment != null) as $uses_veria
  | (if $repo == null or ($uses_veria | not) then "no_veria"
     elif $pr.isCrossRepository then "cross_repository"
     elif $pr.author.__typename == "Bot" then "bot_author"
     elif $pr.isDraft then "draft"
     else null end) as $reason
  | ([ $veria_suites[].createdAt ] | max // ([ $commit.checkSuites.nodes[]?.createdAt ] | min)) as $suite_at
  | ([ $suite_at, $pr_at ] | map(select(. != null)) | max) as $anchor
  | if $reason != null then {state: "not_applicable", since: null}
    elif $commit.oid != $head then {state: "pending", since: null}
    elif $line_done or ($run.status == "COMPLETED" and ($restarted | not)) then
      {state: "done", since: null}
    elif $run != null then {state: "pending", since: $run.startedAt}
    elif $suite_at == null then {state: "pending", since: null}
    elif ($in.now | fromdateiso8601) - ($anchor | fromdateiso8601) <= VERIA_GRACE_SECONDS then
      {state: "pending", since: $anchor}
    else {state: "not_started", since: null} end
  | {state, reason: $reason, head_sha: $head, since};

. as $in
| ($in.head_sha // "") as $head
| ([ $in.comments[]? | select(is_reviewhog_trigger and .created_at != null) ]
   | max_by(.created_at)) as $trigger
| (if $trigger != null then
     $trigger.created_at as $since
     | ($trigger | is_deep_trigger) as $deep
     | ( [ $in.reviews[]?
           | select(is_reviewhog_actor and .submitted_at != null
                    and (($deep | not) or is_deep_review)
                    and (.submitted_at > $since
                         or ($head != "" and .commit_id == $head and is_published_review)))
           | .submitted_at ]
         + [ $in.comments[]?
             | select(is_reviewhog_actor and .updated_at != null
                      and .updated_at > $since and .updated_at > .created_at
                      and (is_reviewhog_in_progress | not))
             | .updated_at ] )
     | min
   else null end) as $completed_at
| (if $trigger != null and $completed_at == null then
     [{reviewer: "reviewhog", signal: "comment", since: $trigger.created_at}]
   else [] end) as $reviewhog_pending
# .type carries GraphQL's __typename ("Bot"/"User"), matching copilot.sh's is_bot
# check for the same "Bot, or Copilot's odd login" test.
| (($in.requested_users // [])
   | map(select(.type == "Bot" or ((.login // "") | is_copilot_login)))
   | map(. as $bot
     | { reviewer: $bot.login,
         signal: "requested_reviewer",
         since: ([ $in.timeline[]?
                   | select(.event == "review_requested"
                            and same_reviewer(.reviewer; $bot.login))
                   | .created_at ] | max) })) as $requested_pending
| veria($in; $head) as $veria
| (if $veria.state == "pending" then
     [{reviewer: VERIA_LOGIN, signal: "check_run", since: $veria.since}]
   else [] end) as $veria_pending
| {pending: ($reviewhog_pending + $requested_pending + $veria_pending),
   reviewhog: {
     requested_at: $trigger.created_at,
     completed_at: $completed_at,
     triggers: [ $in.comments // [] | to_entries[] | select(.value | is_reviewhog_trigger) | .key ]
   },
   veria: $veria,
   warnings: [
     if $veria.reason == "draft" then
       "Veria AI reviews this PR only after it is marked ready for review."
     elif $veria.state == "not_started" then
       "Veria AI did not start a review of \($head[:7])."
     else empty end ]}
