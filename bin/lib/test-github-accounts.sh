#!/bin/bash
# Tests for github-accounts.sh: classifying and recording GitHub accounts.
#
# Usage: test-github-accounts.sh
#
# The gh shim answers the team query with a count of 1 for each login in
# STUB_TEAM_MEMBERS and 0 for any other login. It exits non-zero when
# STUB_FAIL is set, and it logs each call to $TESTTMP/gh.log.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=bin/lib/test-helpers.sh
source "$SCRIPT_DIR/test-helpers.sh"
# shellcheck source=bin/lib/github-accounts.sh
source "$SCRIPT_DIR/github-accounts.sh"

TESTTMP="$(mktemp -d)"
trap 'rm -rf "$TESTTMP"' EXIT

mkdir -p "$TESTTMP/bin"
cat >"$TESTTMP/bin/gh" <<'SHIM'
#!/bin/bash
echo "$*" >>"$TESTTMP/gh.log"
[[ -n "${STUB_FAIL:-}" ]] && exit 1
login=""
for arg in "$@"; do
    [[ "$arg" == login=* ]] && login="${arg#login=}"
done
count=0
for member in ${STUB_TEAM_MEMBERS:-}; do
    [[ "$member" == "$login" ]] && count=1
done
echo "{\"data\":{\"organization\":{\"teams\":{\"totalCount\":$count}}}}"
SHIM
chmod +x "$TESTTMP/bin/gh"
export PATH="$TESTTMP/bin:$PATH" TESTTMP
export GITHUB_ACCOUNTS_FILE="$TESTTMP/accounts.tsv"
export STUB_TEAM_MEMBERS="alice machine"

reset_file() {
    printf '# header comment\nacme\tmachine\tbot\nAcme\tBob@Example.com\thuman\nother\tcarol\tbot\n' >"$GITHUB_ACCOUNTS_FILE"
    : >"$TESTTMP/gh.log"
}

reset_file
check_eq "a [bot] login is a bot" "$(github_account_kind acme 'stamphog[bot]')" bot
check_eq "a [bot] email is a bot" "$(github_account_kind acme '41898282+github-actions[bot]@users.noreply.github.com')" bot
check_eq "a recorded bot is a bot even on a team" "$(github_account_kind acme machine)" bot
check_eq "a recorded human email matches case-insensitively" "$(github_account_kind ACME bob@example.com)" human
check_eq "an entry for another org does not apply" "$(github_account_kind acme carol)" unknown
check_eq "a team member is human" "$(github_account_kind acme alice)" human
check_eq "a login on any team matches case-insensitively" "$(github_account_kind acme Alice)" human
check_eq "a login on no team is unknown" "$(github_account_kind acme dave)" unknown
check_eq "a noreply email with an id is checked by its login" "$(github_account_kind acme '123+alice@users.noreply.github.com')" human
check_eq "a noreply email without an id is checked by its login" "$(github_account_kind acme 'alice@users.noreply.github.com')" human
check_eq "a plain email that is not recorded is unknown" "$(github_account_kind acme dave@example.com)" unknown
check_eq "an empty org is unknown" "$(github_account_kind '' alice)" unknown
check_eq "a missing accounts file falls through to the team check" \
    "$(GITHUB_ACCOUNTS_FILE="$TESTTMP/missing.tsv" github_account_kind acme alice)" human

: >"$TESTTMP/gh.log"
github_account_kind acme dave@example.com >/dev/null
check_eq "a plain email makes no GitHub call" "$(cat "$TESTTMP/gh.log")" ""
github_account_kind acme machine >/dev/null
check_eq "a recorded account makes no GitHub call" "$(cat "$TESTTMP/gh.log")" ""

printf 'acme\tcrlf\tBot\r\nacme\ttypo\trobot\nacme\tdeploy-bot\tbot\n' >>"$GITHUB_ACCOUNTS_FILE"
check_eq "a hand-edited kind with a CRLF ending still matches" "$(github_account_kind acme crlf)" bot
check_eq "an invalid recorded kind counts as no entry" "$(github_account_kind acme typo)" unknown
check_eq "a login recorded as a bot covers its noreply email" \
    "$(github_account_kind acme '99+deploy-bot@users.noreply.github.com')" bot
STUB_TEAM_MEMBERS="alice machine deploy-bot"
check_eq "a recorded login beats the team check for its noreply email" \
    "$(github_account_kind acme 'deploy-bot@users.noreply.github.com')" bot
STUB_TEAM_MEMBERS="alice machine"

check_eq "a failed team lookup is unknown" "$(STUB_FAIL=1 github_account_kind acme alice)" unknown

reset_file
github_account_record Acme Dave bot
check_eq "record adds a lowercased entry" "$(github_account_kind acme dave)" bot
github_account_record acme dave human
check_eq "record replaces an earlier entry" "$(github_account_kind acme dave)" human
check_eq "record keeps one line per account" "$(grep -c $'^acme\tdave\t' "$GITHUB_ACCOUNTS_FILE")" 1
check_eq "record keeps comments first" "$(head -1 "$GITHUB_ACCOUNTS_FILE")" "# header comment"
check_eq "record keeps other entries" "$(github_account_kind other carol)" bot
chmod 644 "$GITHUB_ACCOUNTS_FILE"
github_account_record acme gina human
check_eq "record keeps the file's mode" "$(find "$GITHUB_ACCOUNTS_FILE" -perm 644 | wc -l | tr -d ' ')" 1

rc=0
github_account_record acme dave robot 2>/dev/null || rc=$?
check_eq "record rejects a kind other than bot or human" "$rc" 2
rc=0
github_account_record acme 'two words' bot 2>/dev/null || rc=$?
check_eq "record rejects whitespace in an account" "$rc" 2

new_file="$TESTTMP/new/accounts.tsv"
GITHUB_ACCOUNTS_FILE="$new_file" github_account_record acme erin human
check_eq "record creates a missing file" "$(cat "$new_file")" "$(printf 'acme\terin\thuman')"

reset_file
check_eq "the kind command prints the kind" "$("$SCRIPT_DIR/github-accounts.sh" kind acme alice)" human
"$SCRIPT_DIR/github-accounts.sh" record acme frank bot
check_eq "the record command writes the entry" "$(github_account_kind acme frank)" bot
rc=0
"$SCRIPT_DIR/github-accounts.sh" bogus 2>/dev/null || rc=$?
check_eq "an unknown command exits 2" "$rc" 2

print_results
