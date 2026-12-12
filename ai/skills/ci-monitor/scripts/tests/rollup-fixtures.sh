#!/usr/bin/env bash
# Builders for raw statusCheckRollup nodes, sourced by the ci-monitor test suites.

# shellcheck disable=SC2034  # VERIA is read by the suites that source this file
VERIA="Veria AI - PR Review"

# check_run <name> <workflow> <status> <conclusion> [<startedAt>] [<detailsUrl>]
check_run() {
    jq -c -n --arg name "$1" --arg wf "$2" --arg status "$3" --arg concl "$4" \
        --arg started "${5:-2026-09-01T00:00:00Z}" \
        --arg url "${6:-https://github.com/o/r/actions/runs/1/job/2}" '
        {__typename: "CheckRun", name: $name, workflowName: $wf, status: $status,
         conclusion: $concl, startedAt: $started, completedAt: $started, detailsUrl: $url}'
}

# status_context <context> <state> [<startedAt>] [<targetUrl>]
status_context() {
    jq -c -n --arg ctx "$1" --arg state "$2" \
        --arg started "${3:-2026-09-01T00:00:00Z}" \
        --arg url "${4:-https://ci.example.com/build/1}" '
        {__typename: "StatusContext", context: $ctx, state: $state,
         startedAt: $started, targetUrl: $url}'
}
