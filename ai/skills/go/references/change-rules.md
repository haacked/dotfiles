# Change rules

These rules belong to the Implement step of the `go` skill. Correctness review and Correctness fix review follow them too, and other steps name them.

**Judgment calls.** The single pass and the stage loop both meet decisions the plan doesn't settle. Sort each one with this rule:

- **Easy to reverse:** a choice local to this change, such as a helper's name, internal structure, which existing utility to reuse, or a default nothing outside the change depends on. Make the conservative call that matches existing patterns, and flag it with one line of reasoning.
- **Hard to reverse:** a schema or migration, a public API or SDK surface, a wire format, deleting or rewriting data, an interface a later stage builds on, or anything that contradicts the plan's `## Decisions`. Do not decide. Stop and return the question with the options.
- **Dramatic change:** a finding that would reshape the plan, such as an existing library or internal code that does the job far more simply or better than the planned approach, or a premise of the plan that turns out false. Do not switch approaches and do not quietly continue with the worse one. Stop and return what you found, the plan's approach, the alternative, and what each costs. When the run is unattended, continue with the plan's approach instead, and flag the finding as a `[review]` call with the alternative and what each costs, tagged `merge-blocker`. The Merge step refuses while a flagged call carries that tag, so the user sees the finding before the PR lands. Only the user clears the tag, by answering the call.
- **Internal but lasting:** a choice inside this change that other code may come to depend on, such as an internal default. Pick the most conservative option that fits the plan and existing patterns, name the options you passed over, and tag the call `[review]`.

Save flagged calls under `## Flagged calls` at the end of the state file as they arrive, one line each with the stage (when there is one), the reasoning, and for `[review]` calls the tag and the options passed over, so the Report step can present them.

The Test plan step's `Test plan:` flagged line is the one exception to the rule that only the user clears a `merge-blocker` tag, as the Test plan step describes.

The parent never answers a stopped question itself. It stops the run and returns the question with its options to the user, as Run to the end describes. Append every answer to a stopped question, and each `[review]` call with the options passed over, to the plan's `## Decisions` section (create it at the end of the plan when it is missing, or for `plan: brief` as a section after `## Brief` in the state file) before the work continues, so later stages and later runs follow it too. A `[review]` call is provisional, and the user can overturn it at Report.

The review steps pass the plan's decisions to their runners as `--intent`. The *intent path* is the plan path. For `plan: brief`, it is `.notes/go-brief.md`, which the parent rewrites from the state file's `## Brief` and `## Decisions` sections just before each runner launches, so the file carries every decision recorded so far.

**Smallest complete change.** Before writing code, list every place the change must reach: callers, tests, fixtures, config, and exports. For each piece the plan does not spell out, take the first option on this list that fully works:

1. Leave it out. A feature, option, or extension point that neither the plan nor the task asks for does not get built. Flag each one left out as an easy-to-reverse call.
2. Reuse what the codebase already has, such as a helper, service, or pattern, the way the surrounding code uses it.
3. Use the standard library or a platform feature, unless the project has its own version.
4. Use a dependency the project already installs. Do not add a dependency to save a few lines.
5. Write the least code that works and that a reader understands on one read.

- The rule shrinks the solution, never the scope. Finish every part the change needs, including the callers, tests, and fixtures it breaks.
- Add no wrapper, abstraction, option, config, or type conversion that nothing in this change uses.
- Keep the codebase's existing layers, interfaces, and conventions.
- For a bug fix, find every caller of the function first, then fix the root cause once in the shared code.
- Code that moves or merges keeps its validation and error handling.
- Between two options of the same size, take the one that handles edge cases correctly.
- Never cut validation at trust boundaries, error handling that prevents data loss, security checks, or accessibility.
