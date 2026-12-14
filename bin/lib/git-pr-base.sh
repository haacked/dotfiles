#!/usr/bin/env bash
# git-pr-base.sh - Resolve the base branch a PR from a branch targets (stack-aware)
#
# Source this file to get the resolution function:
#   source "${SCRIPT_DIR}/lib/git-pr-base.sh"
#   eval "$(get_pr_base)"
#
# Or run directly:
#   eval "$(path/to/git-pr-base.sh [--branch <name>] [--parent <ref>])"
#
# --branch names the local branch to resolve. It defaults to the checked-out
# branch. A caller that acts on a branch it read earlier passes that branch.
# The answer then belongs to that branch even when a checkout changes HEAD
# while the helper runs.
# The helper fails and prints nothing when refs/heads/<name> does not exist.
#
# Prints eval-safe KEY=VALUE assignments on stdout, and nothing on failure, so
# an eval of the output is a no-op and the caller's empty-var check fires:
#   BASE      bare base branch name (for `gh pr create --base`, `git ls-remote`)
#   REF       diffable ref for the base, preferring origin/<BASE>
#   SOURCE    override | pr | config | default
#   PR        open PR number when SOURCE=pr, else empty
#   PR_HEAD   the PR's head branch on origin when SOURCE=pr, else empty. It
#             differs from the local branch name when the upstream name found
#             the PR. A push to the PR must then target PR_HEAD.
#   DEFAULT   repo default branch (bare name)
#   NOTES     empty when resolution was clean; otherwise '; '-joined notes on
#             everything that degraded it (GitHub unreachable, a recorded
#             parent ignored, a stacked base no longer an ancestor of the branch).
#             History-rewriting callers should treat non-empty NOTES as a
#             prompt to confirm the range. Notes are mirrored on stderr.
#
# Resolution order: --parent override, the open PR's base branch (gh),
# `git config branch.<name>.parent`, then the default branch.
# The PR lookup tries the local branch name first. When that finds no PR, it
# tries the name of the branch's upstream on origin, as origin_branch_name in
# git-origin-branch.sh reads it. The upstream lookup skips an upstream that is
# the default branch or the recorded parent. It takes only a PR whose head
# repository is the one origin's push URL names. A branch created with --track
# from a stacked parent has the parent as its upstream. A PR found through the
# upstream name therefore adds a note. The local name's lookup prefers a PR
# from that repository. When only another repository has a PR under the local
# name, the upstream lookup still runs. The other repository's PR is the
# answer only when the upstream name has no PR from origin's push repository.
# /ran and sync-branch-facts.sh look up the upstream name first, so they can
# pick another PR when both names have one.
# An open PR's base is what GitHub actually diffs and merges against, so it
# only has to resolve to a local ref. A config candidate must also strictly
# narrow `git merge-base <branch> <ref>` beyond the default branch, which rejects
# rewritten or stale parents; rejected candidates fall through to the next
# source. An explicit --parent is honored as given but must resolve to a ref.
#
# Everything that can touch the network (gh, default-branch detection) is
# bounded by ${GIT_PR_BASE_TIMEOUT:-5} seconds.

_pr_base_lib_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/lib/git-default-branch.sh
source "$_pr_base_lib_dir/git-default-branch.sh"
# shellcheck source=bin/lib/bounded.sh
source "$_pr_base_lib_dir/bounded.sh"
# shellcheck source=bin/lib/git-origin-branch.sh
source "$_pr_base_lib_dir/git-origin-branch.sh"

# Prints "<baseRefName>\t<number>\t<other>" for the open PR whose head is
# <head>. Fails when gh fails or times out.
# `gh pr list --head` also returns a fork's PR from a branch of the same name.
# A PR whose head repository is <repo> comes first. <other> is "other" when
# no PR is from that repository, and empty otherwise. The first two fields are
# empty when the head has no open PR.
# Args: $1 = head branch name, $2 = timeout in seconds,
#       $3 = lowercased "<owner>/<name>" of the head repository, or empty when
#            it is unknown
_pr_base_open_pr() {
  # shellcheck disable=SC2016 # $ENV is jq's, not the shell's.
  run_bounded "$2" env GH_PROMPT_DISABLED=1 GH_NO_UPDATE_NOTIFIER=1 PR_BASE_PUSH_REPO="$3" \
    gh pr list --head "$1" --state open --json number,baseRefName,headRepositoryOwner,headRepository \
    --jq 'map(select(((.headRepositoryOwner.login // "") + "/" + (.headRepository.name // "") | ascii_downcase) == $ENV.PR_BASE_PUSH_REPO))[0] as $own
      | ($own // .[0] // {})
      | [(.baseRefName // ""), (.number // "" | tostring), (if $own then "" else "other" end)] | @tsv'
}

# True when an _pr_base_open_pr line names a PR from origin's push repository.
_pr_base_has_owned_pr() {
  [ -n "${1%%$'\t'*}" ] && [ "${1##*$'\t'}" != other ]
}

# git fetch matches a refspec source such as refs/heads/<name> against other
# refs on origin when origin has no branch <name>. A glob refspec maps each
# refs/heads/<name> on origin to origin/<name> by its exact name. The hint
# passes the glob on the command line. A clone whose remote.origin.fetch names
# only some branches then still gets the tracking ref.
_pr_base_fetch_hint='git fetch origin "+refs/heads/*:refs/remotes/origin/*"'

# Prints the lowercased "<owner>/<name>" of the repository that a push to
# origin reaches, read from origin's push URL. A PR's head branch is in that
# repository. Prints nothing when the URL does not end in an owner and a name
# made of letters, digits, '.', '_', and '-'.
_pr_base_push_repo() {
  local url="" name="" owner=""
  url=$(git remote get-url --push origin 2>/dev/null) || return 0
  url="${url%/}"
  url="${url%.git}"
  name="${url##*[:/]}"
  url="${url%/*}"
  owner="${url##*[:/]}"
  if [[ "$owner" =~ ^[A-Za-z0-9._-]+$ && "$name" =~ ^[A-Za-z0-9._-]+$ ]]; then
    printf '%s/%s\n' "$owner" "$name" | tr '[:upper:]' '[:lower:]'
  fi
}

_pr_base_ref_exists() {
  git rev-parse --verify --quiet "$1" >/dev/null 2>&1
}

# Echoes origin/<name> if that remote-tracking ref exists, else <name> if it
# resolves (branch, tag, SHA, or an explicit origin/... spelling), else nothing.
_pr_base_resolve_ref() {
  if _pr_base_ref_exists "refs/remotes/origin/$1"; then
    echo "origin/$1"
  elif _pr_base_ref_exists "$1"; then
    echo "$1"
  fi
}

# Records a degradation note: mirrored to stderr now, accumulated into the
# caller's `notes` for the NOTES output key.
_pr_base_note() {
  echo "git-pr-base: $1" >&2
  notes="${notes:+$notes; }$1"
}

# True when <ref> strictly narrows history beyond <default ref>: its
# merge-base with <tip> must be a strict descendant of the default's. Equal
# merge-bases mean a rewritten or stale parent; an older one means a parent
# forked from older trunk, which would widen the range past trunk itself.
# Treats an undeterminable merge-base as narrowing (nothing to compare).
_pr_base_narrows() {
  local ref="$1" default_ref="$2" tip="$3" mb_c="" mb_d=""
  mb_c=$(git merge-base "$tip" "$ref" 2>/dev/null) || mb_c=""
  mb_d=$(git merge-base "$tip" "$default_ref" 2>/dev/null) || mb_d=""
  if [ -z "$mb_c" ] || [ -z "$mb_d" ]; then
    return 0
  fi
  [ "$mb_c" != "$mb_d" ] && git merge-base --is-ancestor "$mb_d" "$mb_c" 2>/dev/null
}

# Vets a recorded-parent candidate (config tier): sets `vet_ref` to the
# diffable ref and returns 0 on acceptance; records a note and returns 1 on
# rejection. Candidates may be spelled with an origin/ prefix; comparison and
# resolution use the bare name. Runs unsubshelled so its notes reach NOTES.
# Args: $1 = candidate, $2 = current branch, $3 = default name, $4 = default ref,
#       $5 = the branch's full ref
_pr_base_vet() {
  local candidate="${1#origin/}" branch="$2" default="$3" default_ref="$4" tip="$5"
  if [ "$candidate" = "$branch" ]; then
    _pr_base_note "ignoring recorded parent '$candidate' (it is the current branch)"
    return 1
  fi
  if [ "$candidate" = "$default" ]; then
    vet_ref="$default_ref"
    return 0
  fi
  vet_ref=$(_pr_base_resolve_ref "$candidate")
  if [ -z "$vet_ref" ]; then
    _pr_base_note "ignoring recorded parent '$candidate' (no such ref; try '$_pr_base_fetch_hint')"
    return 1
  fi
  if ! _pr_base_narrows "$vet_ref" "$default_ref" "$tip"; then
    _pr_base_note "ignoring recorded parent '$candidate' (does not narrow history beyond '$default'; rewritten or stale?)"
    return 1
  fi
}

get_pr_base() {
  local override="" branch="" opt="" val="" deadline="${GIT_PR_BASE_TIMEOUT:-5}"
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --branch | --branch=* | --parent | --parent=*)
        opt="${1%%=*}"
        if [ "$1" = "$opt" ]; then
          val="${2:-}"
          shift
        else
          val="${1#*=}"
        fi
        if [ -z "$val" ]; then
          echo "git-pr-base: $opt requires a value" >&2
          return 2
        fi
        if [ "$opt" = --branch ]; then
          branch="$val"
        else
          override="$val"
        fi
        shift
        ;;
      *)
        echo "git-pr-base: unknown argument '$1'" >&2
        return 2
        ;;
    esac
  done

  if [ -n "$branch" ]; then
    # rev-parse would also accept a revision expression such as <name>~1.
    if ! git show-ref --verify --quiet "refs/heads/$branch"; then
      echo "git-pr-base: --branch '$branch' is not a local branch" >&2
      return 1
    fi
  else
    # `git symbolic-ref --short HEAD` prints heads/<name> when a tag has the
    # branch's name.
    branch=$(git branch --show-current 2>/dev/null) || branch=""
  fi

  local default="" default_ref="" tip="HEAD" base="" ref="" source="" pr="" pr_head="" notes="" vet_ref="" cfg_parent=""
  default=$(run_bounded "$deadline" get_default_branch) || default=""
  [ -z "$default" ] && default="main"
  default_ref=$(_pr_base_resolve_ref "$default")
  default_ref="${default_ref:-$default}"
  if [ -n "$branch" ]; then
    tip="refs/heads/$branch"
    cfg_parent=$(git config --get "branch.$branch.parent" 2>/dev/null) || cfg_parent=""
  fi

  # 1. Explicit override: honored as given, preferring the ref exactly as
  #    spelled (a local branch stays local); falls back to the origin/ form
  #    only when the spelling doesn't resolve. Report facts, don't
  #    second-guess the human.
  if [ -n "$override" ]; then
    if _pr_base_ref_exists "$override"; then
      ref="$override"
    else
      ref=$(_pr_base_resolve_ref "$override")
    fi
    if [ -z "$ref" ]; then
      echo "git-pr-base: --parent '$override' does not resolve to a ref" >&2
      return 1
    fi
    base="$override"
    source="override"
    if [ "${override#origin/}" != "$default" ] && ! _pr_base_narrows "$ref" "$default_ref" "$tip"; then
      echo "git-pr-base: note: '$override' does not narrow history beyond '$default'; proceeding as instructed" >&2
    fi
  fi

  # 2. The open PR's base: what GitHub actually diffs and merges against. It
  #    auto-retargets when a parent PR merges, and it is the only signal for
  #    hand-created stacked PRs. `gh pr list --head` queries the API by branch
  #    name, so it works in worktrees and after re-clones.
  if [ -z "$base" ] && [ -n "$branch" ] && command -v gh >/dev/null 2>&1; then
    local pr_line="" pr_rc=0 pr_base="" lookup_head="$branch" push_repo="" upstream_line="" default_head=""
    push_repo=$(_pr_base_push_repo)
    pr_line=$(_pr_base_open_pr "$branch" "$deadline" "$push_repo") || pr_rc=$?
    # The upstream lookup runs when the local name has no PR, and when only
    # another repository has a PR from a branch with the local name.
    if [ "$pr_rc" -eq 0 ] && [ -n "$push_repo" ] && ! _pr_base_has_owned_pr "$pr_line"; then
      # The recorded parent is a bare branch name, or a name spelled with an
      # origin/ prefix. A bare name can itself start with origin/, so both
      # readings are excluded. The full target of origin/HEAD names the
      # default branch. $default is remotes/origin/<name> when a local branch
      # is named origin/<name>.
      default_head=$(git symbolic-ref --quiet refs/remotes/origin/HEAD 2>/dev/null) || default_head=""
      case "$default_head" in
        refs/remotes/origin/?*) default_head="${default_head#refs/remotes/origin/}" ;;
        *) default_head="$default" ;;
      esac
      lookup_head=$(origin_branch_name "$branch" "$default_head" "$cfg_parent" "${cfg_parent#origin/}")
      if [ "$lookup_head" != "$branch" ]; then
        upstream_line=$(_pr_base_open_pr "$lookup_head" "$deadline" "$push_repo") || pr_rc=$?
        if _pr_base_has_owned_pr "$upstream_line"; then
          pr_line="$upstream_line"
        else
          lookup_head="$branch"
        fi
      fi
    fi
    if [ "$pr_rc" -ne 0 ]; then
      _pr_base_note "warning: could not check GitHub for an open PR (gh failed or timed out); falling back to local signals"
    else
      pr_base="${pr_line%%$'\t'*}"
      if [ -n "$pr_base" ]; then
        ref=$(_pr_base_resolve_ref "$pr_base")
        if [ -z "$ref" ] && [ "$pr_base" = "$default" ]; then
          ref="$default_ref"
        fi
        if [ -n "$ref" ]; then
          base="$pr_base"
          source="pr"
          pr="${pr_line#*$'\t'}"
          pr="${pr%%$'\t'*}"
          pr_head="$lookup_head"
          if [ "$pr_head" != "$branch" ]; then
            _pr_base_note "found open PR #$pr through the upstream branch '$pr_head', not '$branch'; confirm origin/$pr_head is this branch's PR branch and not a branch it was created from"
          fi
        else
          _pr_base_note "open PR targets '$pr_base' but no local ref matches; run '$_pr_base_fetch_hint' and retry"
        fi
      fi
    fi
  fi

  # 3. branch.<name>.parent, set by hand or left by older gt versions.
  if [ -z "$base" ] && [ -n "$cfg_parent" ]; then
    if _pr_base_vet "$cfg_parent" "$branch" "$default" "$default_ref" "$tip"; then
      base="$cfg_parent"
      ref="$vet_ref"
      source="config"
    fi
  fi

  # 4. The repo default branch.
  if [ -z "$base" ]; then
    base="$default"
    ref="$default_ref"
    source="default"
  fi

  # BASE is always the bare branch name; candidates may arrive origin/-prefixed.
  base="${base#origin/}"

  if [ "$base" != "$default" ] && ! git merge-base --is-ancestor "$ref" "$tip" 2>/dev/null; then
    _pr_base_note "note: '$ref' is not an ancestor of '${branch:-HEAD}'; the base may have been rewritten or advanced since this branch was cut (rebase needed?)"
  fi

  if [ "$source" != "default" ]; then
    local via="$source"
    [ "$source" = "pr" ] && via="open PR #$pr"
    [ "$source" = "override" ] && via="--parent"
    echo "git-pr-base: using '$ref' as the PR base (via $via)" >&2
  fi

  printf 'BASE=%q\n' "$base"
  printf 'REF=%q\n' "$ref"
  printf 'SOURCE=%q\n' "$source"
  printf 'PR=%q\n' "$pr"
  printf 'PR_HEAD=%q\n' "$pr_head"
  printf 'DEFAULT=%q\n' "$default"
  printf 'NOTES=%q\n' "$notes"
}

# Run directly if not being sourced
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  get_pr_base "$@"
fi
