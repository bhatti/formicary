# Formicary Development Guide

## ⚠️ CRITICAL: Skills live in /Users/sbhatti/workplace/you-got-skills — NEVER ~/.claude/skills

All skill files (`SKILL.md`, specialists, etc.) for the pr-audit and other you-got-skills workflows
**MUST** be edited in `/Users/sbhatti/workplace/you-got-skills/`.

```
✅ CORRECT:  /Users/sbhatti/workplace/you-got-skills/skills/ygs-pr-audit/SKILL.md
❌ FORBIDDEN: ~/.claude/skills/you-got-skills/skills/ygs-pr-audit/SKILL.md
```

`~/.claude/skills/` is a **read-only symlink cache** — edits there are lost on the next sync.
Always edit the source repo at `/Users/sbhatti/workplace/you-got-skills/`.

---

## MANDATORY TESTING PYRAMID — unit → pod → e2e

**Every change to ai-dev-tools scripts MUST follow this order:**

```
1. Unit tests (fast, no network)
   cd /Users/sbhatti/workplace/ai-dev-tools
   python3 -m pytest tests/test_<module>.py -v

2. Pod functional tests (real k8s pod, local scripts injected)
   source ~/.zshrc
   cd /Users/sbhatti/workplace/ai-dev-tools
   python3 tests/test_pod_functional.py --tests <test-name>

3. E2E job (full formicary job)
   source ~/.zshrc
   bash /Users/sbhatti/workplace/formicary/docs/examples/deploy-ai-workflows.sh --set-configs
   # then submit job via API
```

**NEVER jump to e2e without pod tests.** Pod tests catch 90% of failures in 30-60s.
For every new workflow task script: write unit test + pod test before any e2e submission.

---

## ⚠️ NEVER HIDE ERRORS

- If a test fails, say so explicitly with the error message. Never claim something works without running it.
- Always show actual error output, not a summary.
- If you're waiting for a build, say you're waiting — don't claim completion prematurely.

---

## Artifact Transfer — Helper Container Architecture

### Container Roles (Kubernetes executor)

When a job uses `ArtifactTransferHelperContainer` (the default for k8s jobs), two containers
share the artifacts/workspace volumes:

| Container | Image | Python | sha256sum | Memory limit | Used for |
|-----------|-------|--------|-----------|--------------|----------|
| Main      | `plexobject/ai-dev-tools:latest` | ✅ yes | ✅ yes | ~4–8G (task setting) | zip, sha, work |
| Helper    | `amazon/aws-cli:latest` | ✅ **YES** | ❌ no | **256Mi hard cap** | aws s3 cp only |

**Critical facts:**
- `amazon/aws-cli` is based on **Amazon Linux**, which ships with python3. It CAN run `python3 -m zipfile`.
- The helper container has a **256Mi hard memory cap** set in `createStructuredHelperResources`. If a process exceeds this, the container is OOM-killed (exit 137). With `RestartPolicy: Never`, the dead container cannot be exec'd → "container not found" error.
- `sha256sum` is NOT available in the helper container.

### Upload flow (`UploadArtifacts`)
1. Copy artifact paths into `ArtifactsDirectory` → **main container** (`helper=false`)
2. Zip into a single archive → **main container** (`helper=false`) — avoids 256Mi OOM
3. Compute sha256 → **main container** (`helper=false`) — sha256sum not in aws-cli image
4. `aws s3 cp` upload → **helper container** (`helper=true`)

### Download flow (`DownloadArtifact`)
1. `aws s3 cp` download → **helper container** (`helper=true`)
2. `python3 -m zipfile -e` extract → **helper container** (`helper=true`) — amazon/aws-cli has python3
3. Cleanup + verify → **helper container** (`helper=true`)

**All three download steps run in the helper** because amazon/aws-cli provides both `aws` and `python3`.
Using explicit absolute paths (e.g. `filepath.Join(extractedDir, "all_artifacts.zip")`) avoids CWD
ambiguity between kubectl exec invocations.

### Shared volumes
Both containers mount the same emptyDir volumes for `ArtifactsDirectory` and all workspace volumes.
Files written by either container are immediately visible to the other.

---

## Tracker Resolution Rule (MANDATORY)

**Prompt/Slack message always overrides `DEFAULT_TRACKER` from the YAML config.**
Priority order (highest → lowest):

```
1. --tracker <value> flag in message    (explicit, always wins)
2. PR URL in message                    (github.com/... → github; atlassian.net/... → jira)
3. DEFAULT_TRACKER from job config/env  (YAML default, lowest priority)
```

**How to implement this in any script:**
1. Parse `--tracker` flag in the Slack message parser (e.g. `_parse_slack_flags`)
2. Call the tracker-resolution helper (`_resolve_effective_tracker`) BEFORE any code that
   branches on tracker, including branch selection and filter guards
3. Write the resolved tracker back to `config["DEFAULT_TRACKER"]` so all downstream code
   (PR fetch, board filter, branch logic) uses the same value
4. NEVER read `config.get("DEFAULT_TRACKER")` before resolving effective tracker from prompt

See `scripts/analyze/run_pr_audit.py`:
- `_resolve_effective_tracker(config, slack_flags)` — resolution helper
- `_resolve_branch(config, effective_tracker)` — branch helper
- `_parse_slack_flags` returns `tracker` key

---

## Known Bugs

### `max_limits` config section is always ignored (formicary)

`internal/ant_config/kubernetes_config.go` — `MaxLimits` field is `api.ResourceList` which uses
`resource.Quantity` values. Viper (config loader) uses mapstructure which cannot convert YAML string
values like "8G" to `resource.Quantity`. The field is always nil after config load.

**Workaround**: The default in `Validate()` was changed from "4G" to "8G" to allow AI workloads
(synthesize, review) that need up to 6G. The `max_limits` section in the config YAML is silently
ignored.

**Proper fix needed**: Replace `api.ResourceList` with a `ResourceConfig` struct (string fields)
for `MaxLimits`/`MinLimits`/`DefaultLimits`, convert to `api.ResourceList` in `Validate()`.

---

## Testing

```bash
# Before any deploy:
make build && make test

# Functional tests (requires k8s ant deployed):
source ~/.zshrc
PYTHONPATH=/Users/sbhatti/workplace/ai-dev-tools \
  python3 /Users/sbhatti/workplace/ai-dev-tools/tests/test_functional_workflows.py \
  --tests standup --timeout 900
```

## Deploy sequence

```bash
# 1. Build and push formicary image
cd /Users/sbhatti/workplace/formicary
make docker-build          # builds arm64 + amd64
make docker-manifest       # pushes :latest multi-arch manifest

# 2. Build and push ai-dev-tools image
cd /Users/sbhatti/workplace/ai-dev-tools
make docker-build

# 3. Restart ant (picks up new image — Always pull policy)
kubectl rollout restart deployment/formicary-ant -n default
kubectl rollout status deployment/formicary-ant -n default --timeout=120s

# 4. Redeploy workflows
source ~/.zshrc
bash /Users/sbhatti/workplace/formicary/docs/examples/deploy-ai-workflows.sh \
  --create-k8s-secret --set-configs

# 5. Run functional tests to verify
source ~/.zshrc
PYTHONPATH=/Users/sbhatti/workplace/ai-dev-tools \
  python3 /Users/sbhatti/workplace/ai-dev-tools/tests/test_functional_workflows.py \
  --tests standup --timeout 900
```

---

## Working with the user

- **Ask decisions with the AskUserQuestion tool, never as a question in plain text.** Give the context and a recommendation (first option, marked Recommended). Plain-text closing questions are not allowed.
- A job request stuck `PENDING` with no error: check `disabled` on its job definition (`GET /api/jobs/definitions/<id>`); the request page and API now show `pending_reason`. Do not enable or disable definitions without asking.
