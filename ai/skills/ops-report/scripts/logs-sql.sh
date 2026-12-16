#!/usr/bin/env bash
# logs-sql.sh - Run the HogQL query on stdin through `posthog-cli api call execute-sql`.
#
# Reading the query from a quoted heredoc keeps its quotes and regex backslashes
# away from the shell. The CLI runs it against the project that `posthog-cli login`
# selected.
#
# Usage: logs-sql.sh <<'SQL'
#        SELECT … FROM logs WHERE …
#        SQL

set -euo pipefail

query=$(cat)
exec posthog-cli api call execute-sql "$(jq -n --arg q "$query" '{query: $q}')"
