#!/usr/bin/env bash
# setup-ant-worker.sh — deploy a Formicary ant worker and set up credentials
# and AI workflows.  Autodetects everything from env / ~/.zshrc — run with no
# arguments for a full setup.
#
# Can be run standalone (outside the repo): the script sparse-clones the
# required files from GitHub into /tmp/formicary-setup if it cannot find a
# local formicary checkout.
#
# USAGE
#   setup-ant-worker.sh [TRACKER...] [OPTIONS]
#
# DEFAULT (no args)
#   Deploys the ant worker, then autodetects which trackers to configure based
#   on which credentials are present in the environment:
#     GH_TOKEN set        → configure GitHub + deploy GitHub AI workflows
#     JIRA_API_TOKEN set  → configure Jira + deploy Jira AI workflows
#     BITBUCKET_TOKEN set → configure Bitbucket
#   Runs credential doctor and verifies ant connection.
#
# TRACKERS (optional — limit to specific trackers)
#   jira         Jira credentials + deploy Jira/BB AI workflows
#   bb           Bitbucket credentials + deploy Jira/BB AI workflows
#   bitbucket    Same as bb
#   github       GitHub credentials + deploy GitHub AI workflows
#   gh           Same as github
#   all          All trackers
#
# OPTIONS
#   -s, --server  URL    Queen URL          (env: FORMICARY_URL)
#   -t, --token   JWT    API token          (env: FORMICARY_TOKEN)
#       --namespace NS   k8s namespace      (default: default)
#   -c, --context CTX    kubectl context    (default: current-context)
#       --image   IMG    Ant image          (env: ANT_IMAGE)
#       --buffer-db P    SQLite path        (default: :memory:)
#       --repo-url URL   Formicary git URL  (env: FORMICARY_REPO_URL)
#       --skip-worker    Skip ant deploy, run creds/workflows only
#       --check-only     Run credential check and exit (no deploy)
#       --dry-run        Print what would happen without making changes
#   -h, --help
#
# ENVIRONMENT OVERRIDES (all optional; defaults match the bundled EC2 queen)
#   ANT_TLS_SKIP_VERIFY   true|false   Skip queen TLS verification
#                                      (default: true for https, false for http;
#                                       set false when the queen has a real cert)
#   QUEEN_PORT                         Queen port (default 443 https / 7777 http)
#   ANT_S3_ENDPOINT       host[:port]  Artifact store (default QUEEN_HOST:QUEEN_S3_PORT)
#   ANT_S3_USE_SSL        true|false   TLS to the artifact store (default false)
#   ANT_S3_REGION / ANT_S3_BUCKET      (default us-west-2 / formicary-artifacts)
#   ANT_S3_ACCESS_KEY_ID / ANT_S3_SECRET_ACCESS_KEY
#                                      (default localkey / localsecret)
#   ANT_HOST_ALIASES      name=ip[,name=ip]  Extra /etc/hosts entries for job pods. Job pods use public
#                                      DNS (8.8.8.8), so private names (e.g. a Tailscale `ai` gateway) must be
#                                      aliased. Default: the host of ANTHROPIC_BEDROCK_BASE_URL, resolved on
#                                      this machine, when it is a name rather than an IP.
#   Any of these may also be exported in ~/.zshrc or ~/.bashrc.
#
# EXAMPLES
#   setup-ant-worker.sh                     # full auto setup
#   setup-ant-worker.sh github              # GitHub only
#   setup-ant-worker.sh jira bb github      # all three
#   setup-ant-worker.sh --skip-worker       # creds + workflows only
#   setup-ant-worker.sh --check-only        # local credential check only

set -euo pipefail

# ── Helpers ───────────────────────────────────────────────────────────────────
log()   { printf "  ▶ %s\n" "$*"; }
ok()    { printf "  ✓ %s\n" "$*"; }
warn()  { printf "  ⚠ %s\n" "$*" >&2; }
fail()  { printf "  ✗ ERROR: %s\n" "$*" >&2; exit 1; }
sep()   { printf -- "──────────────────────────────────────────────────────────\n"; }
hdr()   { printf "\n"; sep; printf "  %s\n" "$*"; sep; }

# Clean up temp files on any exit
_TMPFILES=()
_cleanup() { for f in "${_TMPFILES[@]+"${_TMPFILES[@]}"}"; do rm -f "$f"; done; }
trap _cleanup EXIT

# ── Defaults ──────────────────────────────────────────────────────────────────
FORMICARY_URL="${FORMICARY_URL:-}"
FORMICARY_TOKEN="${FORMICARY_TOKEN:-}"
FORMICARY_REPO_URL="${FORMICARY_REPO_URL:-https://github.com/bhatti/formicary}"
QUEEN_PORT="${QUEEN_PORT:-}"
QUEEN_S3_PORT="${QUEEN_S3_PORT:-}"
BUFFER_DB_PATH="${BUFFER_DB_PATH:-:memory:}"
ANT_IMAGE="${ANT_IMAGE:-}"
AI_DEV_TOOLS_IMAGE="${AI_DEV_TOOLS_IMAGE:-plexobject/ai-dev-tools:latest}"
ANT_IMAGE_PULL_POLICY="Always"
NAMESPACE="default"
KUBE_CONTEXT="${KUBE_CONTEXT:-}"
ANT_TLS_SKIP_VERIFY="${ANT_TLS_SKIP_VERIFY:-}"
# Artifact storage (S3). Left empty here and defaulted after autodetect (see
# "Derived settings") so values exported in ~/.zshrc are still picked up.
ANT_S3_ENDPOINT="${ANT_S3_ENDPOINT:-}"
ANT_S3_USE_SSL="${ANT_S3_USE_SSL:-}"
ANT_S3_REGION="${ANT_S3_REGION:-}"
ANT_S3_BUCKET="${ANT_S3_BUCKET:-}"
ANT_S3_ACCESS_KEY_ID="${ANT_S3_ACCESS_KEY_ID:-}"
ANT_S3_SECRET_ACCESS_KEY="${ANT_S3_SECRET_ACCESS_KEY:-}"
ANT_HOST_ALIASES="${ANT_HOST_ALIASES:-}"
SKIP_WORKER=false
DRY_RUN=false
CHECK_ONLY=false

# Trackers requested — will accumulate from positional args.
# _EXPLICIT_TRACKER stays false when no tracker arg was given; smart defaulting
# then activates all trackers for which credentials are available.
_DO_JIRA=false
_DO_BB=false
_DO_GH=false
_EXPLICIT_TRACKER=false

# ── Argument parsing ──────────────────────────────────────────────────────────
while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help)       sed -n '/^# USAGE/,/^set -/p' "$0" | grep '^#' | sed 's/^# \?//'; exit 0 ;;
    -s|--server)     FORMICARY_URL="$2";      shift 2 ;;
    -t|--token)      FORMICARY_TOKEN="$2";    shift 2 ;;
    --port)          QUEEN_PORT="$2";         shift 2 ;;
    --s3-port)       QUEEN_S3_PORT="$2";      shift 2 ;;
    --namespace)     NAMESPACE="$2";          shift 2 ;;
    -c|--context)    KUBE_CONTEXT="$2";       shift 2 ;;
    --image)         ANT_IMAGE="$2"; ANT_IMAGE_PULL_POLICY="Never"; shift 2 ;;
    --buffer-db)     BUFFER_DB_PATH="$2";     shift 2 ;;
    --repo-url)      FORMICARY_REPO_URL="$2"; shift 2 ;;
    --skip-worker)   SKIP_WORKER=true;        shift ;;
    --dry-run)       DRY_RUN=true;            shift ;;
    --check-only)    CHECK_ONLY=true;         shift ;;
    --queen)         FORMICARY_URL="https://$2"; shift 2 ;;  # legacy alias
    --user)          shift 2 ;;                              # legacy, ignored
    --tracker|-T)    # legacy: single tracker flag
      _EXPLICIT_TRACKER=true
      case "$2" in
        jira)              _DO_JIRA=true ;;
        bb|bitbucket)      _DO_BB=true ;;
        github|gh)         _DO_GH=true ;;
        all)               _DO_JIRA=true; _DO_BB=true; _DO_GH=true ;;
        *) fail "Unknown tracker '$2'. Valid: jira bb bitbucket github gh all" ;;
      esac
      shift 2 ;;
    jira)        _DO_JIRA=true; _EXPLICIT_TRACKER=true; shift ;;
    bb|bitbucket) _DO_BB=true; _EXPLICIT_TRACKER=true; shift ;;
    github|gh)   _DO_GH=true;  _EXPLICIT_TRACKER=true; shift ;;
    all)         _DO_JIRA=true; _DO_BB=true; _DO_GH=true; _EXPLICIT_TRACKER=true; shift ;;
    *) fail "Unknown option: $1  (try --help)" ;;
  esac
done

# ── Autodetect credentials from shell RC files ────────────────────────────────
# For any credential variable not already in the environment, attempt to read it
# from ~/.zshrc or ~/.bashrc. This lets the script work without "source ~/.zshrc"
# in a fresh terminal session.
_autodetect_var() {
  local _var="$1"
  if [[ -z "${!_var:-}" ]]; then
    for _rc in "$HOME/.zshrc" "$HOME/.bashrc"; do
      [[ -f "$_rc" ]] || continue
      local _line _val
      _line="$(grep -E "^export ${_var}=" "$_rc" | tail -1)" || true
      if [[ -n "$_line" ]]; then
        _val="$(echo "$_line" | sed "s/^export ${_var}=//;s/^['\"]//;s/['\"]$//")"
        # Expand $VAR/${VAR} references and $(...) command substitutions
        _val="$(eval echo "\"${_val}\"" 2>/dev/null || echo "${_val}")"
        if [[ -n "$_val" ]]; then
          export "${_var}=${_val}"
          break
        fi
      fi
    done
  fi
}

# QUEEN_IP must come first so FORMICARY_URL="https://${QUEEN_IP}.nip.io" expands correctly
for _cred_var in QUEEN_IP FORMICARY_TOKEN FORMICARY_URL \
                 QUEEN_PORT ANT_TLS_SKIP_VERIFY \
                 ANT_S3_ENDPOINT ANT_S3_USE_SSL ANT_S3_REGION ANT_S3_BUCKET \
                 ANT_S3_ACCESS_KEY_ID ANT_S3_SECRET_ACCESS_KEY \
                 ANT_HOST_ALIASES ANTHROPIC_BEDROCK_BASE_URL \
                 GH_TOKEN GH_ORG GH_REPO SSH_PRIVATE_KEY \
                 JIRA_API_TOKEN JIRA_EMAIL JIRA_BASE_URL JIRA_HOST \
                 BITBUCKET_TOKEN BITBUCKET_USERNAME BITBUCKET_WORKSPACE \
                 SLACK_BOT_TOKEN DEFAULT_TRACKER KUBE_CONTEXT; do
  _autodetect_var "$_cred_var"
done

# ── Smart tracker defaults ────────────────────────────────────────────────────
# When no tracker was explicitly requested, activate all trackers for which
# credentials are present.  "No args" means "do everything you can".
if [[ "$_EXPLICIT_TRACKER" == "false" ]]; then
  [[ -n "${GH_TOKEN:-}"         ]] && _DO_GH=true
  [[ -n "${JIRA_API_TOKEN:-}"   ]] && _DO_JIRA=true
  [[ -n "${BITBUCKET_TOKEN:-}"  ]] && _DO_BB=true
  if [[ "$_DO_GH" == "false" && "$_DO_JIRA" == "false" && "$_DO_BB" == "false" ]]; then
    warn "No tracker credentials found in env or ~/.zshrc"
    warn "Set GH_TOKEN, JIRA_API_TOKEN, or BITBUCKET_TOKEN to auto-configure workflows"
    warn "Or pass a tracker explicitly: $(basename "$0") github|jira|bb"
  fi
fi

# ── Validation ────────────────────────────────────────────────────────────────
_errors=0
[[ -z "${FORMICARY_URL}"   ]] && { warn "--server / FORMICARY_URL is required";   (( _errors++ )) || true; }
[[ -z "${FORMICARY_TOKEN}" ]] && { warn "--token / FORMICARY_TOKEN is required";   (( _errors++ )) || true; }
[[ "${_errors}" -gt 0 ]] && { echo ""; echo "Run '$(basename "$0") --help' for usage." >&2; exit 1; }

command -v kubectl &>/dev/null || fail "'kubectl' not found in PATH"

# ── Derived settings ──────────────────────────────────────────────────────────
QUEEN_HOST="$(printf '%s' "${FORMICARY_URL}" | sed 's|^[^/]*//||' | sed 's|/.*||')"
_SCHEME="$(printf '%s' "${FORMICARY_URL}" | sed 's|://.*||')"

if [[ "${_SCHEME}" == "https" ]]; then
  ANT_WS_SCHEME="${ANT_WS_SCHEME:-wss}"
  [[ -z "${QUEEN_PORT}"    ]] && QUEEN_PORT="443"
  [[ -z "${QUEEN_S3_PORT}" ]] && QUEEN_S3_PORT="4443"
else
  ANT_WS_SCHEME="${ANT_WS_SCHEME:-ws}"
  [[ -z "${QUEEN_PORT}"    ]] && QUEEN_PORT="7777"
  [[ -z "${QUEEN_S3_PORT}" ]] && QUEEN_S3_PORT="19000"
fi

[[ -z "${ANT_TLS_SKIP_VERIFY}" ]] && {
  [[ "${ANT_WS_SCHEME}" == "wss" ]] && ANT_TLS_SKIP_VERIFY="true" || ANT_TLS_SKIP_VERIFY="false"
}

# Artifact storage defaults: the queen's embedded SeaweedFS, exactly as before.
# Override ANT_S3_* to point the ant at any S3-compatible service (e.g. AWS S3).
[[ -z "${ANT_S3_ENDPOINT}"          ]] && ANT_S3_ENDPOINT="${QUEEN_HOST}:${QUEEN_S3_PORT}"
[[ -z "${ANT_S3_USE_SSL}"           ]] && ANT_S3_USE_SSL="false"
[[ -z "${ANT_S3_REGION}"            ]] && ANT_S3_REGION="us-west-2"
[[ -z "${ANT_S3_BUCKET}"            ]] && ANT_S3_BUCKET="formicary-artifacts"
[[ -z "${ANT_S3_ACCESS_KEY_ID}"     ]] && ANT_S3_ACCESS_KEY_ID="localkey"
[[ -z "${ANT_S3_SECRET_ACCESS_KEY}" ]] && ANT_S3_SECRET_ACCESS_KEY="localsecret"

# Host aliases for job pods (flow-style YAML list for the ConfigMap). Explicit ANT_HOST_ALIASES wins; otherwise
# alias the LLM gateway host from ANTHROPIC_BEDROCK_BASE_URL using this machine's resolver, so no IP is hardcoded.
_resolve_host_ip() {
  python3 -c 'import socket,sys; print(socket.gethostbyname(sys.argv[1]))' "$1" 2>/dev/null || true
}
if [[ -z "${ANT_HOST_ALIASES}" ]]; then
  # Same default gateway URL as deploy-ai-workflows.sh, so both agree when the env var is not exported.
  _gw_url="${ANTHROPIC_BEDROCK_BASE_URL:-${BEDROCK_URL:-http://ai/bedrock}}"
  _gw_host="$(printf '%s' "${_gw_url}" | sed -E 's|^[a-z]+://||; s|[/:].*||')"
  if [[ -n "${_gw_host}" && ! "${_gw_host}" =~ ^[0-9.]+$ ]]; then
    _gw_ip="$(_resolve_host_ip "${_gw_host}")"
    if [[ -n "${_gw_ip}" ]]; then
      ANT_HOST_ALIASES="${_gw_host}=${_gw_ip}"
    else
      warn "Cannot resolve ${_gw_host} (from ${_gw_url}); job pods will not resolve it either. Set ANT_HOST_ALIASES=${_gw_host}=<ip>"
    fi
  fi
fi
# Built-in dns1/dns2 alias is kept: setting any host_aliases replaces the ant's default list.
_aliases_yaml="{ip: 8.8.8.8, hostnames: [dns1, dns2]}"
IFS=',' read -ra _alias_pairs <<<"${ANT_HOST_ALIASES}"
for _pair in "${_alias_pairs[@]:-}"; do
  [[ "${_pair}" == *=* ]] || continue
  _aliases_yaml="${_aliases_yaml}, {ip: ${_pair#*=}, hostnames: [${_pair%%=*}]}"
done
ANT_HOST_ALIASES_YAML="[${_aliases_yaml}]"

# kubectl wrapper for consistent context targeting
KUBECTL_CONTEXT_FLAG=""
[[ -n "${KUBE_CONTEXT}" ]] && KUBECTL_CONTEXT_FLAG="--context=${KUBE_CONTEXT}"
kubectl() { command kubectl ${KUBECTL_CONTEXT_FLAG} "$@"; }

# ── Resolve WORK_DIR (local checkout or sparse clone) ─────────────────────────
_SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
_CANDIDATE_ROOT="$(cd "${_SCRIPT_DIR}/.." && pwd)"

_CLONED=false
if [[ -f "${_CANDIDATE_ROOT}/k8s/formicary-ant.yaml" \
   && -f "${_CANDIDATE_ROOT}/scripts/setup-user-creds.sh" ]]; then
  WORK_DIR="${_CANDIDATE_ROOT}"
else
  # Sparse-clone just the files we need into a fixed temp location.
  # Reuse the existing clone if it looks valid to avoid redundant network calls.
  WORK_DIR="/tmp/formicary-setup"
  if [[ ! -f "${WORK_DIR}/k8s/formicary-ant.yaml" ]]; then
    log "Cloning formicary scripts from ${FORMICARY_REPO_URL}..."
    command -v git &>/dev/null || fail "'git' not found — required to clone formicary scripts"
    rm -rf "${WORK_DIR}"
    git clone \
      --filter=blob:none \
      --no-checkout \
      --depth=1 \
      --quiet \
      "${FORMICARY_REPO_URL}" "${WORK_DIR}" 2>&1 || fail "git clone failed"
    (
      cd "${WORK_DIR}"
      git sparse-checkout init --cone --quiet
      git sparse-checkout set scripts docs/examples k8s
      git checkout --quiet
    ) || fail "sparse-checkout failed"
    _CLONED=true
    ok "scripts cloned to ${WORK_DIR}"
  else
    ok "using cached clone at ${WORK_DIR}"
  fi
fi

SCRIPTS_DIR="${WORK_DIR}/scripts"
EXAMPLES_DIR="${WORK_DIR}/docs/examples"
ANT_TEMPLATE="${WORK_DIR}/k8s/formicary-ant.yaml"

[[ -f "${ANT_TEMPLATE}" ]]                   || fail "k8s/formicary-ant.yaml not found in ${WORK_DIR}"
[[ -f "${SCRIPTS_DIR}/setup-user-creds.sh" ]] || fail "scripts/setup-user-creds.sh not found"

# ── Image detection ───────────────────────────────────────────────────────────
# Detect the current k8s context to decide on pull policy.
_CUR_CTX="${KUBE_CONTEXT:-$(command kubectl config current-context 2>/dev/null || echo "")}"

if [[ -z "${ANT_IMAGE}" ]]; then
  ANT_IMAGE="plexobject/formicary:latest"
fi


# ── Summary ───────────────────────────────────────────────────────────────────
_trackers=""
${_DO_JIRA} && _trackers="${_trackers} jira"
${_DO_BB}   && _trackers="${_trackers} bitbucket"
${_DO_GH}   && _trackers="${_trackers} github"
_trackers="${_trackers# }"

hdr "Formicary Ant Worker Setup"
printf "  Queen:      %s:%s  (S3: %s)\n"  "${QUEEN_HOST}" "${QUEEN_PORT}" "${QUEEN_S3_PORT}"
printf "  WS:         %s  TLS-skip: %s\n" "${ANT_WS_SCHEME}" "${ANT_TLS_SKIP_VERIFY}"
printf "  S3:         %s  bucket: %s  ssl: %s\n" "${ANT_S3_ENDPOINT}" "${ANT_S3_BUCKET}" "${ANT_S3_USE_SSL}"
printf "  Image:      %s  (pull: %s)\n"   "${ANT_IMAGE}" "${ANT_IMAGE_PULL_POLICY}"
printf "  Namespace:  %s  Context: %s\n"  "${NAMESPACE}" \
  "${KUBE_CONTEXT:-$(command kubectl config current-context 2>/dev/null || echo default)}"
printf "  Trackers:   %s\n"               "${_trackers:-none}"
printf "  Host alias: %s\n"               "${ANT_HOST_ALIASES_YAML}"
${SKIP_WORKER} && printf "  Worker:     skip (--skip-worker)\n"
${DRY_RUN}     && printf "  Mode:       DRY RUN\n"
sep

# ── Credential check (early, before any deployment) ──────────────────────────
if [[ -f "${SCRIPTS_DIR}/check-credentials.sh" ]]; then
  bash "${SCRIPTS_DIR}/check-credentials.sh" || true
fi

# If --check-only was passed, skip all deployment steps.
${CHECK_ONLY} && { printf "\nCredential check complete.\n"; exit 0; }

# ── K8s API preflight ─────────────────────────────────────────────────────────
# After a cluster reset the API server takes time to become ready.
# Fail fast with a clear message rather than confusing "server rejected" errors.
_wait_for_k8s_api() {
  local _deadline=$(( $(date +%s) + 90 ))
  local _attempt=0
  log "Checking Kubernetes API server reachability..."
  while [[ $(date +%s) -lt $_deadline ]]; do
    (( _attempt++ )) || true
    if kubectl get --raw /livez --request-timeout=5s &>/dev/null; then
      ok "Kubernetes API server is ready (attempt ${_attempt})"
      return 0
    fi
    if [[ $_attempt -eq 1 ]]; then
      warn "  API server not responding yet — retrying for up to 90s..."
      warn "  (If you just reset the cluster, wait ~30s and re-run)"
    fi
    sleep 5
  done
  fail "Kubernetes API server did not become ready after 90s.
       Run: kubectl get nodes --context=${KUBE_CONTEXT:-$(command kubectl config current-context 2>/dev/null || echo default)}
       to diagnose."
}

if ! ${SKIP_WORKER} && ! ${DRY_RUN}; then
  printf "\n"
  _wait_for_k8s_api
fi

# ── Worker deploy ─────────────────────────────────────────────────────────────
if ! ${SKIP_WORKER}; then

  printf "\n"
  log "Step 1: Updating formicary-ant-credentials secret..."
  _secret_cmd=(
    kubectl create secret generic formicary-ant-credentials
    --namespace "${NAMESPACE}"
    "--from-literal=queen-host=${QUEEN_HOST}"
    "--from-literal=queue-token=${FORMICARY_TOKEN}"
    "--from-literal=buffer-db-path=${BUFFER_DB_PATH}"
    "--from-literal=s3-access-key-id=${ANT_S3_ACCESS_KEY_ID}"
    "--from-literal=s3-secret-access-key=${ANT_S3_SECRET_ACCESS_KEY}"
    --save-config --dry-run=client -o yaml
  )
  if ${DRY_RUN}; then
    log "[dry-run] would apply formicary-ant-credentials secret"
  else
    "${_secret_cmd[@]}" | kubectl apply -f -
    ok "secret updated"
  fi

  printf "\n"
  log "Step 2: Rendering k8s/formicary-ant.yaml..."
  _rendered="$(mktemp /tmp/formicary-ant-XXXXXX)" || fail "mktemp failed"
  _TMPFILES+=("${_rendered}")
  sed \
    -e "s|QUEEN_HOST|${QUEEN_HOST}|g" \
    -e "s|QUEEN_PORT|${QUEEN_PORT}|g" \
    -e "s|QUEEN_S3_PORT|${QUEEN_S3_PORT}|g" \
    -e "s|ANT_S3_ENDPOINT|${ANT_S3_ENDPOINT}|g" \
    -e "s|ANT_S3_USE_SSL|${ANT_S3_USE_SSL}|g" \
    -e "s|ANT_S3_REGION|${ANT_S3_REGION}|g" \
    -e "s|ANT_S3_BUCKET|${ANT_S3_BUCKET}|g" \
    -e "s|ANT_WS_SCHEME|${ANT_WS_SCHEME}|g" \
    -e "s|ANT_TLS_SKIP_VERIFY|${ANT_TLS_SKIP_VERIFY}|g" \
    -e "s|ANT_HOST_ALIASES|${ANT_HOST_ALIASES_YAML}|g" \
    -e "s|ANT_IMAGE_PULL_POLICY|${ANT_IMAGE_PULL_POLICY}|g" \
    -e "s|ANT_IMAGE|${ANT_IMAGE}|g" \
    "${ANT_TEMPLATE}" > "${_rendered}"

  if ${DRY_RUN}; then
    log "[dry-run] rendered manifest:"
    cat "${_rendered}"
    exit 0
  fi
  ok "manifest rendered"

  printf "\n"
  log "Step 3: Applying manifest..."
  kubectl apply -f "${_rendered}" --namespace "${NAMESPACE}" --validate=false
  ok "manifest applied"

  printf "\n"
  log "Step 4: Rolling restart..."
  kubectl rollout restart deployment/formicary-ant --namespace "${NAMESPACE}"

  # kubectl rollout status uses an http2 watch that drops on API server pod churn,
  # causing spurious timeouts even when the rollout succeeds. Poll pod readiness directly.
  #
  # With strategy: Recreate, the old pod is killed before the new one starts.
  # Wait up to 20s for the old pod to terminate before polling readiness — otherwise
  # kubectl wait matches the old pod (still Ready for a brief window) and returns immediately.
  log "Waiting for old pod to terminate..."
  kubectl wait pod \
    --for=delete \
    --selector=app=formicary-ant \
    --namespace="${NAMESPACE}" \
    --timeout=20s 2>/dev/null || true

  log "Waiting for ant pod to become ready (up to 120s)..."
  _DEADLINE=$(( $(date +%s) + 120 ))
  _ANT_READY=false
  while [[ $(date +%s) -lt $_DEADLINE ]]; do
    if kubectl wait pod \
        --for=condition=Ready \
        --selector=app=formicary-ant \
        --namespace="${NAMESPACE}" \
        --timeout=10s \
        2>/dev/null; then
      _ANT_READY=true
      break
    fi
    sleep 3
  done

  if ${_ANT_READY}; then
    ok "ant worker is running"
  else
    warn "pod not ready after 120s — pod may still be starting; run: kubectl get pods -n ${NAMESPACE}"
  fi

  # Flush stale plexobject images from the k8s node's container image cache.
  #
  # Strategy:
  #   1. Ant is already scaled to 0 above (image lock released)
  #   2. Remove ALL plexobject/* images (not just one tag — stale layers included)
  #   3. Verify removal
  #   4. Scale ant back to 1 — imagePullPolicy=Always forces a fresh registry pull
  #
  # For docker-desktop: `docker rmi` targets the shared image store k8s uses.
  # For k3s/containerd: a privileged pod runs crictl on the node to remove plexobject images.
  if ! ${DRY_RUN}; then
    printf "\n"
    log "Step 5: Pruning plexobject images from k8s node..."

    # Scale ant to 0 so the image is not held in-use (required for rmi to succeed)
    log "  Scaling ant to 0 replicas to release image lock..."
    kubectl scale deployment/formicary-ant --replicas=0 --namespace "${NAMESPACE}"
    kubectl wait pod --for=delete --selector=app=formicary-ant --namespace="${NAMESPACE}" \
      --timeout=30s 2>/dev/null || true

    _K8S_CONTEXT="${KUBE_CONTEXT:-$(command kubectl config current-context 2>/dev/null || echo "")}"
    if [[ "${_K8S_CONTEXT}" == *"docker-desktop"* ]]; then
      log "  docker-desktop: removing all plexobject/* images from Docker daemon..."
      _PO_IMAGES=$(docker images --format '{{.Repository}}:{{.Tag}}' 2>/dev/null \
        | grep '^plexobject/' || true)
      if [[ -n "${_PO_IMAGES}" ]]; then
        while IFS= read -r _img; do
          log "    removing ${_img}..."
          docker rmi -f "${_img}" 2>/dev/null && ok "    removed ${_img}" \
            || warn "    could not remove ${_img} (may be in use)"
        done <<< "${_PO_IMAGES}"
      else
        ok "  No plexobject images found in docker-desktop store"
      fi
      # Verify
      _REMAINING=$(docker images --format '{{.Repository}}:{{.Tag}}' 2>/dev/null \
        | grep '^plexobject/' || true)
      if [[ -n "${_REMAINING}" ]]; then
        warn "  Still present after prune: ${_REMAINING}"
      else
        ok "  All plexobject images removed from docker-desktop"
      fi
    else
      # k3s/containerd: privileged pod removes all plexobject images via crictl
      log "  k3s/containerd: removing all plexobject images on node via crictl..."
      kubectl delete pod formicary-img-prune --namespace "${NAMESPACE}" --ignore-not-found=true 2>/dev/null || true
      # Script: list plexobject image IDs and remove each; print before/after for verification
      _PRUNE_SCRIPT='
set -euo pipefail
echo "--- plexobject images before prune ---"
crictl images 2>/dev/null | grep plexobject || echo "(none)"
echo "--- removing ---"
crictl images 2>/dev/null | grep plexobject | awk '"'"'{print $3}'"'"' | sort -u \
  | xargs -r -I{} sh -c '"'"'echo "removing {}..."; crictl rmi {} 2>&1 || true'"'"'
echo "--- plexobject images after prune ---"
crictl images 2>/dev/null | grep plexobject || echo "(none — all removed)"
'
      kubectl run formicary-img-prune \
        --image=ubuntu:22.04 \
        --restart=Never \
        --privileged \
        --overrides="{\"spec\":{\"hostPID\":true,\"containers\":[{\"name\":\"formicary-img-prune\",\"image\":\"ubuntu:22.04\",\"command\":[\"nsenter\",\"--target\",\"1\",\"--mount\",\"--\",\"sh\",\"-c\",\"${_PRUNE_SCRIPT}\"],\"securityContext\":{\"privileged\":true}}]}}" \
        --namespace="${NAMESPACE}" 2>/dev/null || true
      _PRUNE_DEADLINE=$(( $(date +%s) + 90 ))
      while [[ $(date +%s) -lt $_PRUNE_DEADLINE ]]; do
        _PRUNE_PHASE=$(kubectl get pod formicary-img-prune --namespace="${NAMESPACE}" \
          -o jsonpath='{.status.phase}' 2>/dev/null || echo "")
        [[ "${_PRUNE_PHASE}" == "Succeeded" || "${_PRUNE_PHASE}" == "Failed" ]] && break
        sleep 3
      done
      # Print the pod log for verification
      kubectl logs formicary-img-prune --namespace="${NAMESPACE}" 2>/dev/null \
        | while IFS= read -r _l; do printf "    %s\n" "${_l}"; done || true
      kubectl delete pod formicary-img-prune --namespace "${NAMESPACE}" --ignore-not-found=true 2>/dev/null || true
      ok "  plexobject image prune complete"
    fi

    # Scale ant back up — imagePullPolicy=Always forces fresh pull from registry
    log "  Scaling ant back to 1 replica (fresh image pull)..."
    if ! kubectl scale deployment/formicary-ant --replicas=1 --namespace "${NAMESPACE}"; then
      warn "  Deployment gone after prune (cluster may have been reset) — re-applying manifest..."
      kubectl apply -f "${_rendered}" --namespace "${NAMESPACE}" --validate=false
    fi

    log "  Waiting for ant pod to become ready after image refresh (up to 120s)..."
    _FLUSH_DEADLINE=$(( $(date +%s) + 120 ))
    _ANT_READY=false
    while [[ $(date +%s) -lt $_FLUSH_DEADLINE ]]; do
      if kubectl wait pod \
          --for=condition=Ready \
          --selector=app=formicary-ant \
          --namespace="${NAMESPACE}" \
          --timeout=10s \
          2>/dev/null; then
        _ANT_READY=true
        break
      fi
      sleep 3
    done
    if ${_ANT_READY}; then
      ok "Ant worker is running with fresh image"
    else
      warn "ant pod not ready after 120s — check: kubectl get pods -n ${NAMESPACE}"
    fi

    # Verify: show the image digest the running ant pod pulled
    _RUNNING_IMAGE=$(kubectl get pods --selector=app=formicary-ant --namespace="${NAMESPACE}" \
      -o jsonpath='{.items[0].spec.containers[0].image}' 2>/dev/null || echo "unknown")
    _RUNNING_SHA=$(kubectl get pods --selector=app=formicary-ant --namespace="${NAMESPACE}" \
      -o jsonpath='{.items[0].status.containerStatuses[0].imageID}' 2>/dev/null || echo "unknown")
    ok "Active ant image: ${_RUNNING_IMAGE}"
    ok "Image digest:     ${_RUNNING_SHA}"
  fi

fi  # SKIP_WORKER

# ── Credentials setup ─────────────────────────────────────────────────────────
_any_tracker=false
${_DO_JIRA} && _any_tracker=true
${_DO_BB}   && _any_tracker=true
${_DO_GH}   && _any_tracker=true

if ${_any_tracker}; then
  printf "\n"
  log "Setting up credentials..."
  export FORMICARY_URL FORMICARY_TOKEN

  if ${_DO_JIRA}; then
    log "  jira credentials..."
    bash "${SCRIPTS_DIR}/setup-user-creds.sh" jira \
      --server "${FORMICARY_URL}" || warn "jira credential setup failed"
  fi

  if ${_DO_BB}; then
    log "  bitbucket credentials..."
    bash "${SCRIPTS_DIR}/setup-user-creds.sh" bitbucket \
      --server "${FORMICARY_URL}" || warn "bitbucket credential setup failed"
  fi

  if ${_DO_GH}; then
    log "  github credentials..."
    bash "${SCRIPTS_DIR}/setup-user-creds.sh" github \
      --server "${FORMICARY_URL}" || warn "github credential setup failed"
  fi
fi

# ── Workflow deploy ───────────────────────────────────────────────────────────
_deploy_jira_workflows=false
_deploy_gh_workflows=false
${_DO_JIRA} && _deploy_jira_workflows=true
${_DO_BB}   && _deploy_jira_workflows=true
${_DO_GH}   && _deploy_gh_workflows=true

if ${_deploy_jira_workflows}; then
  printf "\n"
  log "Deploying Jira/BB AI workflows..."
  bash "${EXAMPLES_DIR}/deploy-ai-jira-workflows.sh" \
    --server "${FORMICARY_URL}" \
    --set-configs \
    --create-k8s-secret \
    || warn "Jira workflow deploy failed — check credentials and re-run"
  ok "Jira/BB workflows deployed"
fi

if ${_deploy_gh_workflows}; then
  printf "\n"
  log "Deploying GitHub AI workflows..."
  bash "${EXAMPLES_DIR}/deploy-ai-workflows.sh" \
    --server "${FORMICARY_URL}" \
    --set-configs \
    --set-slack-routes \
    --create-k8s-secret \
    || warn "GitHub workflow deploy failed — check credentials and re-run"
  ok "GitHub workflows deployed"
fi

# ── Slack admin setup (tokens + routes) ─────────────────────────────────────
if [[ -n "${SLACK_BOT_TOKEN:-}" || -n "${SLACK_APP_TOKEN:-}" ]]; then
  printf "\n"
  log "Applying Slack admin config (tokens + routes)..."
  bash "${EXAMPLES_DIR}/setup-slack-admin.sh" \
    --server "${FORMICARY_URL}" \
    || warn "Slack admin setup failed — check SLACK_BOT_TOKEN / SLACK_APP_TOKEN and re-run"
  ok "Slack admin config applied"
fi

# ── Doctor ────────────────────────────────────────────────────────────────────
doctor() {
  printf "\n"
  hdr "Doctor"

  # API reachability
  local _code
  _code="$(curl -sk -o /dev/null -w "%{http_code}" \
    -H "Authorization: Bearer ${FORMICARY_TOKEN}" \
    "${FORMICARY_URL}/api/v1/ants" 2>/dev/null)" || _code="000"

  if [[ "${_code}" != "200" ]]; then
    warn "Cannot reach ${FORMICARY_URL}/api/v1/ants (HTTP ${_code})"
    warn "Check FORMICARY_URL and FORMICARY_TOKEN"
    return
  fi
  ok "Queen API reachable (${FORMICARY_URL})"

  # Ant workers
  local _ants _total
  _ants="$(curl -sk -H "Authorization: Bearer ${FORMICARY_TOKEN}" \
    "${FORMICARY_URL}/api/v1/ants" 2>/dev/null)" || _ants="{}"
  _total="$(printf '%s' "${_ants}" | grep -o '"total_records":[0-9]*' | cut -d: -f2)"
  if [[ "${_total:-0}" -gt 0 ]]; then
    ok "Ant workers: ${_total} registered"
    printf '%s' "${_ants}" | grep -o '"allocation_id":"[^"]*"' \
      | sed 's/"allocation_id":"//;s/"//' \
      | while IFS= read -r _id; do printf "    • %s\n" "${_id}"; done || true
  else
    warn "No ant workers registered yet (pod may still be starting)"
    warn "  Check: kubectl get pods -n ${NAMESPACE}"
    warn "  Logs:  kubectl logs -n ${NAMESPACE} deployment/formicary-ant --tail=30"
  fi

  # Job definitions
  local _jobs _jtotal
  _jobs="$(curl -sk -H "Authorization: Bearer ${FORMICARY_TOKEN}" \
    "${FORMICARY_URL}/api/v1/jobs/definitions?page_size=5" 2>/dev/null)" || _jobs="{}"
  _jtotal="$(printf '%s' "${_jobs}" | grep -o '"total_records":[0-9]*' | cut -d: -f2)"
  if [[ "${_jtotal:-0}" -gt 0 ]]; then
    ok "Job definitions: ${_jtotal} found (${FORMICARY_URL}/dashboard/jobs/definitions)"
  else
    warn "No job definitions found"
    warn "  Deploy workflows: $(basename "$0") jira  OR  $(basename "$0") github"
  fi
}

doctor

# ── Done ──────────────────────────────────────────────────────────────────────
printf "\n"
sep
printf "  Dashboard:  %s/dashboard/ants\n" "${FORMICARY_URL}"
if ! ${_any_tracker}; then
  printf "\n  No tracker credentials detected. To set up AI workflows:\n"
  printf "    1. Export credentials in ~/.zshrc (GH_TOKEN, JIRA_API_TOKEN, etc.)\n"
  printf "    2. Re-run: $(basename "$0")\n"
  printf "    Or specify explicitly: $(basename "$0") github|jira|bb\n"
fi
sep
printf "\n"
