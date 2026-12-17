#!/usr/bin/env bash
# logs-sql.sh - Run the HogQL query on stdin through `posthog-cli api call execute-sql`.
#
# The shell does not expand a quoted heredoc. The query's quotes and regex
# backslashes therefore reach the server unchanged. The CLI runs the query
# against the project that `posthog-cli login` selected.
#
# Usage: logs-sql.sh <<'SQL'
#        SELECT … FROM logs WHERE …
#        SQL

set -euo pipefail

exec posthog-cli api call execute-sql "$(jq -Rs '{query: .}')"
