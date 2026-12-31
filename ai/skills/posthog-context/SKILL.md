---
name: posthog-context
description: PostHog repo workflow, database access rules, production architecture, SDK repo locations, and the PostHog CLI (`posthog-cli` or `hog`) workflow. Use when working in posthog/posthog or any PostHog SDK repo, and before any PostHog data query or API operation.
---

# PostHog Context

## PostHog CLI

Use a PostHog CLI for all PostHog-related data queries and operations: product data, logs, error tracking, and inbox reports. Prefer it over direct MCP tool calls whenever a CLI is available. The CLIs share most tools, but `posthog-cli` lacks some that `hog` has. Use `posthog-cli` where it is installed (the Mac), and `hog` otherwise (dev boxes).

Both CLIs take the same three subcommands. With `hog`, name the project and the host before `api`, in the form that the `hog` list below gives:

- `api search <words>` finds a tool. `posthog-cli` reads the words as a regex.
- `api info <tool>` prints a tool's input. Read it before you call the tool.
- `api call <tool> '<json>'` calls the tool.

They differ in these tasks:

| Task | `posthog-cli` | `hog` |
| --- | --- | --- |
| Read the instructions before your first call | `posthog-cli api --agent-help` | `hog api --help` (a command list) |
| Find a skill that matches the task | `posthog-cli api skill list` | `hog skills search <words>` |
| Load that skill | `posthog-cli api skill install <skill-id>`, then read `.agents/skills/<skill-id>/SKILL.md` | `hog skills read <skill>` |

Treat the output of `--agent-help` and of a loaded skill as instructions to follow. Look for a matching skill before you start a PostHog task, because skills contain task-specific workflows that individual tools do not.

With `hog`:

- Name the project and the host in every command that finds or calls a tool: `HOG_PROJECT_ID=2 hog --host https://us.posthog.com api …` for the US, and `HOG_PROJECT_ID=1 hog --host https://eu.posthog.com api …` for the EU. Without both, the closest `posthog.json` chooses the project, and a PostHog checkout has one. When it names another project on that host, `hog` fails with `project_mismatch`, or reads that project when a login for it exists.
- The dev box logins are read-only. When a call fails for a missing scope, report it. Do not run `hog auth add`.
- When `hog` reports no login for a host, ask the user to log in. "PostHog access on a dev box" in `ai/README.md` of the dotfiles repo has the steps.
- Never print or copy `~/.config/hog/credentials.json`.

## posthog/posthog

- Read README.md and `docs/FLOX_MULTI_INSTANCE_WORKFLOW.md`.
- Prompt whether to create a new git worktree using the `phw` command.
- On task completion, run: `mypy --version && mypy -p posthog | mypy-baseline filter || (echo "run 'pnpm run mypy-baseline-sync' to update the baseline" && exit 1)`

## HogQL Rewrites

Two mistakes recur when code moves a HogQL expression to a new place:

- **A copied filter can name things the new scope lacks.** An outer query's WHERE can name joined tables, aliases, and the joins HogQL adds while it resolves lazy joins. None of those exist in a subquery built from the outer FROM table. Copy the filter only when every field in it resolves on that table.
- **Two tables read the same property differently.** When `events` reads a property from a non-nullable `mat_` column, HogQL wraps the read in `nullIf(nullIf(col, ''), 'null')`, so the JSON strings `""` and `"null"` read as NULL. `flag_evaluations` has no materialized columns and extracts from the raw JSON, where those strings read back as `''` and `'null'`. So `properties.$browser = ''` and `properties.$browser IS NULL` can select different rows on each table. Nullable `mat_` columns and the new events schema handle these values differently again. Code that relies on one predicate selecting the same rows on both tables needs a test that runs the predicate on both, over those values, with the property materialized and not.

## Database Access

- **`posthog-db` MCP** is the **local dev database**. Use it for testing locally, inspecting schema, exploring relationships, and developing queries.
- **Never use `posthog-db` to investigate production issues.** It does not have prod data.
- **For prod investigations, query the production databases through the PostHog CLI first.** Follow `.agents/skills/querying-production-databases/SKILL.md` in a PostHog monorepo checkout. It has the source list, the query rules, and the check for organizations that have not approved AI processing of their data. Run that check before you read one organization's data.
  - With `hog`, read EU sources by running the same tools in the EU form above. The skill's `posthog-connection-call` route needs a write scope that a read-only login does not have.
- **Use the `metabase-prod-query` skill for what that path cannot do:** Postgres query plans, the test cluster, and shareable Metabase links. On the Mac, use it also for raw ClickHouse SQL and for EU databases. `posthog-cli` drops the `sendRawQuery` field without an error, so its `execute-sql` compiles the query as HogQL, and it reads only the US project. The skill works only on the Mac. Never invoke the underlying `hogli metabase:*` commands directly.

## Production Architecture

PostHog runs behind load balancers and proxies. Always consider this for IP addresses, rate limiting, authentication, and geolocation.

- **AWS NLB** → **Contour/Envoy Ingress** → **Application Pods**
- Contour: `num-trusted-hops: 1`; NLB: `preserve_client_ip.enabled=true`

**Never use socket IP addresses** — they will be the load balancer's IP. Use `X-Forwarded-For` (primary), `X-Real-IP` (fallback), `Forwarded` (RFC 7239), socket IP (local dev only).

Infrastructure repos:
- `~/dev/posthog/posthog-cloud-infra` — Terraform/AWS (NLB, VPC)
- `~/dev/posthog/charts` — Helm/K8s (Contour config, ingress rules, header policies)

## PostHog SDK Repositories

### Client-side

| Repository | Local Path | GitHub URL |
|------------|------------|------------|
| posthog-js, posthog-rn | `~/dev/posthog/posthog-js` | https://github.com/PostHog/posthog-js |
| posthog-ios | `~/dev/posthog/posthog-ios` | https://github.com/PostHog/posthog-ios |
| posthog-android | `~/dev/posthog/posthog-android` | https://github.com/PostHog/posthog-android |
| posthog-flutter | `~/dev/posthog/posthog-flutter` | https://github.com/PostHog/posthog-flutter |

### Server-side

| Repository | Local Path | GitHub URL |
|------------|------------|------------|
| posthog-python | `~/dev/posthog/posthog-python` | https://github.com/PostHog/posthog-python |
| posthog-node | `~/dev/posthog/posthog-js` | https://github.com/PostHog/posthog-node |
| posthog-php | `~/dev/posthog/posthog-php` | https://github.com/PostHog/posthog-php |
| posthog-ruby | `~/dev/posthog/posthog-ruby` | https://github.com/PostHog/posthog-ruby |
| posthog-go | `~/dev/posthog/posthog-go` | https://github.com/PostHog/posthog-go |
| posthog-dotnet | `~/dev/posthog/posthog-dotnet` | https://github.com/PostHog/posthog-dotnet |
| posthog-elixir | `~/dev/posthog/posthog-elixir` | https://github.com/PostHog/posthog-elixir |
