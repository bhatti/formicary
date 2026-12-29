# Formicary / ai-dev-tools / you-got-skills — PR Review Checklist

Review as a principal engineer who must approve for production. Every item is a MUST.
Reviews serve responsibility, teamwork, rigor and empathy: the goal is a better artifact, not a gate.

## 0. Plan Completion

- Plan is fully implemented to prod grade: code, tests, docs, READMEs (you-got-skills, ai-dev-tools, `docs/examples`), Slack route help/docs, and configs for any new prompt
- No TODOs without a tracked ticket, no unused flags
- Goal-fit: the change serves a top goal in `.ygs/goals.md` (or the status file), does not conflict with in-flight work or a blocker, and meets that goal's verification bar; a missing goals file is stated, never invented

## 1. Design & Cross-Repo Alignment

- Edit order: `you-got-skills → ai-dev-tools → formicary` (skill protocol, then scripts, then job YAMLs)
- Read existing code first; follow existing conventions; reuse existing abstractions — no duplicates
- Ask: why is this change needed? Is there a simpler way? Are we patching someone else's code to hide a problem higher in the stack?
- Deep modules (ref: softengbook.org/articles/deep-modules): small interfaces, encapsulated internals, least surprise
- No circular imports
- DRY, concise, modular across all three repos; no brittle, hacky, verbose or duplicated code
- No dead code, unused variables, or backward-compat shims
- No unrelated edits (code, comments, formatting)

## 2. Complexity & Comprehensibility

- Separate essential from accidental complexity: reduce or remove the latter (extra layers, speculative options, unused config knobs)
- Code must be understandable from the code and its comments alone, without the author or an LLM
- Non-obvious mechanisms (artifact transfer, tracker resolution, executor quirks) need a concise "why" comment; a subsystem change needs a short theory-of-operation header
- Comments are concise and explain why, not what
- Watch for accidentally quadratic behavior and designs that break on aberrant input

## 3. Tracker & Routing

- Tracker priority: `--tracker` flag > PR URL domain > `DEFAULT_TRACKER` from YAML
- Call `_resolve_effective_tracker()` / `resolve_tracker()` BEFORE any code that branches on tracker; pass `repo_url` when `--repo` is present
- NEVER use `{{.DefaultTracker}}` in tracker-specific YAMLs: hardcode `DEFAULT_TRACKER: "github"` or `"jira"`
- NEVER mix Jira env vars into GH YAMLs or vice versa
- `pass_through_args: true` on routes whose script owns its flag parser (e.g., `ai-skill`)
- Slack routing is consistent for GitHub and Bitbucket/Jira paths

## 4. YAML Job Definitions & Artifact Flow

- List every output in `artifacts.paths:`; formicary collects only what is listed
- Declare all data-producing tasks in `dependencies:` (artifacts are NOT transitive)
- Report tasks set `FORMICARY_PUBLIC_URL` and `JOB_ID`; `post_report()` `filename` matches the basename written to `reports/`
- `{{default ...}}` fallbacks and `job_variables` defaults stay in sync
- Add `touch /tmp/.adt_bootstrap_done` AFTER the bootstrap line in every task `script:` (os.execv kills inline code)
- Services that share the filesystem need their own `volumes:` (not inherited); `args:`/`env:` on services are silently ignored: only `Command` is passed

## 5. Code Quality

**Python (ai-dev-tools)**
- `sys.exit(1)` on meaningful failures; silent exit 0 hides failures from formicary
- Load skills only through `scripts.common.skills.load_skill_md` (it inlines shared refs and the project-goals block); no private loaders; never invoke the Skill tool in scripts
- Gate debug logs; no eager string interpolation in log calls
- Do not change log/error messages consumers may depend on

**Go (formicary)**
- `make build && make test` pass before any deploy
- Verify PUT API responses with GET (PUT may return 200 without persisting)
- Do not break Slack route parsing or `extractFlags`
- `Service` struct changes stay backward-compatible (`ToContainer` passes only `Command`)

**Skills (you-got-skills)**
- NEVER edit `~/.claude/skills/`; edit `/Users/sbhatti/workplace/you-got-skills/`
- Keep `shared/*.md` refs resolvable (`_inline_shared_refs()` needs exact paths)
- Infra skills (e.g., `integ-tests`) live in `ai-dev-tools/.claude/skills/`
- Skill changes work for both GH and Jira/BB variants

## 6. Reliability & Robustness

- Every error is handled or propagated with context; none swallowed; failure messages say what failed and why
- External calls (API, git, S3, LLM) have timeouts and bounded retries with backoff; retried operations are idempotent
- Partial failure: if one task in a pipeline fails, is cleanup done and are artifacts left consistent? Is a rerun safe?
- Inputs from Slack, PRs and tickets are validated; untrusted text never reaches a shell or prompt unescaped
- Failures are diagnosable: logs carry job/task IDs and enough context to debug without reproducing
- No resource leaks (processes, files, containers, goroutines)

## 7. Risk & Reversibility

- Assess risk by domain, not just the diff: failure modes, blast radius, debuggability
- State how to roll back (revert, config change, data migration) and what mitigates risk (flag, dry-run, canary job, alert), or that nothing does
- Backward compatibility of configs, flags, routes, YAML and artifact formats is preserved or the break is called out
- Review depth scales with risk: high-risk or unfamiliar areas get a deeper pass, a pair review, or a walkthrough

## 8. Security & Privacy

- NO secrets, tokens, PII, internal project names, private repos or IPs in code, docs, skills, reports, Slack posts, logs, error messages or artifacts (especially for public repos)
- Multi-tenant isolation changes are reviewed for correctness
- New dependencies, images, and downloaded scripts are justified, pinned, and from trusted sources
- Least privilege for tokens, RBAC and k8s secrets

## 9. Testing & Verifiability

- Pyramid in order, never skipping a level: unit → pod functional → e2e
- Run the full regression; assertions are data-driven, no hunches; existing tests stay green (use stash to validate assumptions)
- Test real behavior through public interfaces and the production code path; minimize mocks; no test-only flags, params or DI
- No sleeps, timing assertions or concurrency races; do not use grep to validate test correctness
- Pod test manifests mirror formicary YAML volumes/env exactly (divergent specs give false greens)
- Guard against tautological tests: expected values come from the spec, not a restatement of the implementation; a shared misunderstanding between generated code and generated tests is only performative rigor
- Prefer stronger verification where cheap (property-based, golden-file, table-driven edge cases) and review whether the verification is adequate, not only green
- Every bug fix has a regression test that fails without the fix; look for the same bug elsewhere
- Findings cite the engineering principle by id (`you-got-skills/skills/shared/engineering-principles.md`); a defect class caught in review gets a pre-merge gate (type, lint, test), not only a fix

## 10. Performance & Resource Budgets

- Evaluate at scale (many requests, large data); no memory bloat or CPU waste
- Right-size container limits: main vs sidecar, startup peaks vs steady state (e.g., helper container 256Mi hard cap; do not give 2G where 512Mi suffices)
- Check `max_concurrency` defaults will not serialize jobs
- Consider cost of change and whether a simpler implementation scales better

## 11. Documentation

- Update docs, READMEs and examples in every affected repo, and keep them consistent: a new env var appears in the YAML, the script that reads it, and the skill that depends on it
- New scripts include usage examples
- Update `PROJECT_CONTEXT.md` for new workflows, bug fixes and discovered gotchas

## 12. Author Obligations (Before Requesting Review)

Self-review is the most important review; reviewers do not replace it.

- A human reads every line of the diff before review, including LLM-generated code
- Explicitly ask the LLM to simplify, then re-read the result yourself
- Write comments, PR descriptions and review replies yourself; do not paste LLM output
- PR description orients the reviewer: what and why, riskiest vs mechanical parts, open questions, review already done (self, LLM-assisted, pair), how it was verified
- Keep PRs to one coherent concern; split refactors from behavior changes and explain the refactor's motivation
- Mark WIP or rough work as such before soliciting review

## 13. Reviewer Discipline

- Give specific feedback with file paths and line numbers, and explain why each fix is needed
- Verify every finding against both the diff AND the existing implementation: no hallucinations, no false positives
- Use review skills (`/ygs-code-review`) for structured coverage, then verify, prioritize (blocker / should-fix / nit) and rephrase findings in your own words; never forward raw LLM output
- Ask whether a comment is truly helpful or merely "not how I'd write it", and whether the change is in scope; the author decides what to change
- Look beyond defects: accidental complexity, doppelgängers of a fixed bug, pre-existing defects (file separately, don't expand scope)
- Say what you did not review
