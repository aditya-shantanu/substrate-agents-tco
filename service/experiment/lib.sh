# Shared prelude for the experiment scripts. Not executable on its own.
#
# Configuration model (mirrors substrate-gke): there is no env file. The tco
# TUI pre-fills every value on its config screen and passes the result via
# process environment; script users override the same way
# (`AGENTS=100 ./run.sh`). Everything below is a fallback default.
set -euo pipefail

EXP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SERVICE_DIR="$(dirname "${EXP_DIR}")"

# Two sibling checkouts drive the install (the split substrate-gke documents
# in docs/manual-gke-setup.md):
#   SUBSTRATE_GKE_REPO  ai-on-gke/substrate-gke — tools/setup-gcp (cluster,
#                       buckets, service accounts, IAM) and its teardown.sh.
#                       setup-gcp left the Substrate repo in 2026-10
#                       (agent-substrate/substrate#2304).
#   SUBSTRATE_REPO      agent-substrate/substrate at the revision under test —
#                       cmd/ate-setup (control plane; replaced
#                       hack/install-ate.sh) and benchmarking/workloads.
#                       v0.6.0 or later; the v1 API (api/ateapi/v1) is what
#                       agentsim and the autosuspender are built against.
export SUBSTRATE_REPO="${SUBSTRATE_REPO:-$HOME/repos/substrate}"
export SUBSTRATE_GKE_REPO="${SUBSTRATE_GKE_REPO:-$HOME/repos/substrate-gke}"

export PROJECT_ID="${PROJECT_ID:-$(gcloud config get-value project 2>/dev/null)}"
export PROJECT_NUMBER="${PROJECT_NUMBER:-$(gcloud projects describe ${PROJECT_ID} --format='value(projectNumber)')}"
export CLUSTER_LOCATION="${CLUSTER_LOCATION:-us-central1-c}"
export GCE_REGION="${GCE_REGION:-${CLUSTER_LOCATION%-*}}"
export NETWORK="${NETWORK:-default}"
export SUBNETWORK="${SUBNETWORK:-default}"

export CLUSTER_NAME="${CLUSTER_NAME:-agents-tco}"
# Substrate needs GKE 1.37 or later on the control plane AND every node pool
# (PodCertificate APIs under v1); setup-gcp rejects anything older. GKE serves
# a version only in the release channels that carry it, so the two travel
# together. List what a channel has:
#   gcloud container get-server-config --location $CLUSTER_LOCATION --format=json
export CLUSTER_VERSION="${CLUSTER_VERSION:-1.37}"
export RELEASE_CHANNEL="${RELEASE_CHANNEL:-rapid}"
# setup-gcp names the pool it creates; only its teardown.sh reads this.
export NODE_POOL_NAME="${NODE_POOL_NAME:-substrate-node-pool}"
# Machine type for the substrate node pool. microVM needs a nested-virt
# capable type: n1/n2/n4/c2/c3/c4 (Intel) or n4d. GVISOR_NODE_MACHINE_TYPE is
# the old name (setup-gcp still reads it, with a deprecation warning).
export NODE_MACHINE_TYPE="${NODE_MACHINE_TYPE:-${GVISOR_NODE_MACHINE_TYPE:-c3-standard-4}}"
unset GVISOR_NODE_MACHINE_TYPE
# Nested virtualization (/dev/kvm for microVM workers) is fixed when the pool
# is created, and setup-gcp turns it on by default — which GKE refuses on a
# machine family without it, and on bare metal (which has KVM natively). So
# default it from the machine type; override to force either way.
nested_virt_default() {
  case "${NODE_MACHINE_TYPE}" in
    *-metal) echo false ;;
    n1-*|n2-*|n4-*|n4d-*|c2-*|c3-*|c4-*) echo true ;;
    *) echo false ;;
  esac
}
export ENABLE_NESTED_VIRTUALIZATION="${ENABLE_NESTED_VIRTUALIZATION:-$(nested_virt_default)}"
# A new cluster gets two one-node system pools (ate-system-infra, ate-postgres;
# e2-standard-4) that keep Substrate's control plane and PostgreSQL off the
# worker nodes — so the nodes we price run workers only. false = one shared
# pool, as before 2026-11. Read only when the cluster is created.
export SEPARATE_SYSTEM_NODES="${SEPARATE_SYSTEM_NODES:-true}"
# Resize the pool to this many nodes after bootstrap (empty = leave as-is).
export NODE_COUNT="${NODE_COUNT:-}"

# At most 56 characters: setup-gcp creates "${BUCKET_NAME}-assets" beside it.
export BUCKET_NAME="${BUCKET_NAME:-snapshot-${CLUSTER_NAME}-${PROJECT_ID}}"
# Cluster-wide location ate-api-server stores snapshots under, and the service
# account snapshot transfers run as. ate-setup refuses to deploy on GKE
# without both; setup-gcp grants the account access to this bucket only, so
# the location is always the bucket root.
export SNAPSHOT_LOCATION="gs://${BUCKET_NAME}/"
export SNAPSHOT_TRANSFER_GSA_NAME="${SNAPSHOT_TRANSFER_GSA_NAME:-ate-snapshot-transfer}"
export NODE_GSA_NAME="${NODE_GSA_NAME:-ate-gke-node}"
# Images built from source (ko) are pushed here. The nodes run as a
# least-privilege service account and can pull only from repositories
# setup-gcp grants them, so the default is an Artifact Registry repository
# that bootstrap creates (--create-repository) and grants in one step. Point
# KO_DOCKER_REPO elsewhere and bootstrap grants that repository instead (or
# prints the grant command when it cannot).
export ARTIFACT_REGISTRY_REPOSITORY="${ARTIFACT_REGISTRY_REPOSITORY:-ate-images}"
DEFAULT_KO_DOCKER_REPO="${GCE_REGION}-docker.pkg.dev/${PROJECT_ID}/${ARTIFACT_REGISTRY_REPOSITORY}"
export KO_DOCKER_REPO="${KO_DOCKER_REPO:-${DEFAULT_KO_DOCKER_REPO}}"
export CREATE_ARTIFACT_REPOSITORY="${CREATE_ARTIFACT_REPOSITORY:-$([[ "${KO_DOCKER_REPO}" == "${DEFAULT_KO_DOCKER_REPO}" ]] && echo true || echo false)}"
export KO_DEFAULTPLATFORMS="${KO_DEFAULTPLATFORMS:-linux/amd64}"
export PATH="$HOME/go/bin:$PATH"   # ko lives here if installed via `go install`

# --- kubectl credentials: a kubeconfig of our own, never the user's ---
# Every stage (and ate-setup, deploy.sh, ko, kubectl-ate under them) talks to
# the cluster through this file, so nothing here reads or switches the
# current context of ~/.kube/config — which other work on the same machine
# may be using. An exported KUBECONFIG is respected as-is. The context name
# is the one gcloud writes for the cluster.
export KUBE_CONTEXT="gke_${PROJECT_ID}_${CLUSTER_LOCATION}_${CLUSTER_NAME}"
TCO_CACHE_DIR="${TCO_CACHE_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/substrate-agents-tco}"
if [[ -z "${KUBECONFIG:-}" ]]; then
  export KUBECONFIG="${TCO_CACHE_DIR}/kubeconfig/${KUBE_CONTEXT}.yaml"
  mkdir -p "$(dirname "${KUBECONFIG}")"
fi
# ate-setup treats a non-empty context as "credentials already configured"
# and skips its own get-credentials; kubectl/ko use the file's current
# context, which fetch_credentials sets to the same name.
export KUBECTL_CONTEXT="${KUBECTL_CONTEXT:-${KUBE_CONTEXT}}"

# The pods of this harness (autosuspender, agentsim) run as agent-sim/default
# and authenticate to Substrate with their pod certificate, whose SPIFFE ID
# is this. It must be on the router's allowlist and hold an API role — both
# are install-time settings (20-install-substrate.sh).
export SIM_NAMESPACE="agent-sim"
export SIM_SPIFFE_ID="spiffe://cluster.local/ns/${SIM_NAMESPACE}/sa/default"
# The benchmark WorkerPool (and its Deployment) in benchmark-workloads;
# upstream renamed it from benchmark-ateom in 2026-10.
export WORKER_POOL="${WORKER_POOL:-benchmark-worker}"

# --- experiment knobs ---
export SANDBOX_CLASS="${SANDBOX_CLASS:-gvisor}"   # gvisor | microvm
export WORKER_COUNT="${WORKER_COUNT:-10}"
export AGENTS="${AGENTS:-120}"
export COMPRESS="${COMPRESS:-6}"                  # time compression; switch overhead does NOT compress
export DURATION="${DURATION:-30m}"
export IDLE_TIMEOUT="${IDLE_TIMEOUT:-2s}"
# Medic threshold: an actor in SUSPENDING longer than this is treated as
# wedged (#1914) and recreated. A delete that lands mid-checkpoint hangs in
# DELETING with its worker pinned, so keep this well above the slowest real
# checkpoint (≈3 s at 128Mi agents; ≈90 s+ at 512Mi on a boot-disk-swap node).
export UNWEDGE_AFTER="${UNWEDGE_AFTER:-3m}"
export MAX_RUNNING="${MAX_RUNNING:-10m}"         # autosuspender: force-suspend actors running longer than this
# Resident-parking design: SETUP_SUSPEND=false keeps every agent on its
# worker (WORKER_COUNT >= AGENTS, IDLE_TIMEOUT/MAX_RUNNING longer than the
# window). Density then comes from RAM + swap, and a wake is a page-in.
export SETUP_SUSPEND="${SETUP_SUSPEND:-true}"
export PRICE_MODEL="${PRICE_MODEL:-cud3}"         # od | cud1 | cud3
export PEAK_MODEL="${PEAK_MODEL:-mult}"          # mult | herd — peak lens for the report
export PEAK_VALUE="${PEAK_VALUE:-2}"             # multiplier (mult) or fraction 0-1 (herd)
# Per-agent memory footprint (glutton WriteRAM). 128Mi is a small tool
# agent; an OpenClaw gateway sits at 512Mi requested / 1.5-2Gi limit, so
# use MEM_TARGET=1Gi to put memory (not worker slots) on the critical path.
export MEM_TARGET="${MEM_TARGET:-128Mi}"         # resident working set filled at boot
export MEM_CHURN="${MEM_CHURN:-16Mi}"            # dirtied every turn (snapshots change like a live app)
# --- workload ---
# WORKLOAD selects what a simulated agent does when it is awake:
#   personal        agentsim's personal-agent turns: SESSIONS_PER_DAY chats
#                   of 8 min + WAKES_PER_DAY 15 s check-ins, RAM walk/churn
#                   and a file write per turn (MEM_TARGET/MEM_CHURN apply).
#   coding-session  the agent-session script from substrate's benchmarking
#                   suite (agent-substrate/substrate#1934): every session is
#                   one 20-step coding task (clone, build, fix a test,
#                   refactor, package) with an LLM think gap before each
#                   step. SESSIONS_PER_DAY is then tasks per agent-day.
#   <path>.yaml     a script of your own in the same format (validated
#                   locally, shipped to the Job as a ConfigMap).
# THINK_SCALE multiplies every think gap (the script's 2–8 s are optimistic
# for a real model; ×4 ≈ 8–32 s). Think gaps are not time-compressed.
# SCRIPT_SUSPEND: driver = agentsim suspends the actor right after each
# step (the upstream benchmark's behavior; think gaps are free); idle = the
# autosuspender's IDLE_TIMEOUT decides (production-like; gaps shorter than
# the wait keep the worker).
export WORKLOAD="${WORKLOAD:-coding-session}"   # the default workload since 2026-10-05
# remember what the caller set before defaults apply (workload branches below pick their own)
USER_THINK_SCALE="${THINK_SCALE-}"
USER_SCRIPT_LOOP="${SCRIPT_LOOP-}"
USER_RAMP_SECONDS="${RAMP_SECONDS-}"
export RAMP_SECONDS="${RAMP_SECONDS:-60}"   # agent start offsets are spread over this many seconds
export THINK_SCALE="${THINK_SCALE:-4}"
export SCRIPT_SUSPEND="${SCRIPT_SUSPEND:-driver}"
export SCRIPT_LOOP="${SCRIPT_LOOP:-false}"
# WORKLOAD=ping: the one-ping GluttonUser loop of substrate's benchmarking
# suite (the Prow 200K run): PING_ACTORS_PER_USER actors per virtual user,
# served one at a time — wake by ping, PING_LIVE awake, suspend, PING_WAIT —
# no memory fill, no other work. Overcommit is N:1 by construction.
# LIFECYCLE_MODE: how agentsim parks an actor it has finished with (script
# driver mode, one-ping, the first park after setup). The PauseActor RPC is
# gone (substrate#2813); both are SuspendActor with a durability mode:
# suspend = synchronous, returns once the checkpoint is in the bucket;
# pause = asynchronous, returns once the checkpoint is captured on the node
# (the actor resumes there; the upload continues in the background).
# SUSPEND_MODE is the same choice for the autosuspender's idle suspends
# (sync | async); sync is what every archived run measured.
export LIFECYCLE_MODE="${LIFECYCLE_MODE:-suspend}"
export SUSPEND_MODE="${SUSPEND_MODE:-sync}"
export PING_ACTORS_PER_USER="${PING_ACTORS_PER_USER:-0}"
export PING_WAIT="${PING_WAIT:-10s}"
export PING_LIVE="${PING_LIVE:-0s}"
# PING_INDEPENDENT=true drops the user loop: every agent wakes on its own
# Poisson schedule (mean gap PING_WAIT), so the pool can saturate; with
# LOAD_TEST=true the waves find the host's real ceiling. SETUP_CONCURRENCY
# bounds concurrent boots during setup (raise for fleets of thousands).
export PING_INDEPENDENT="${PING_INDEPENDENT:-false}"
export SETUP_CONCURRENCY="${SETUP_CONCURRENCY:-8}"
# COLD_START_ONLY=true: agentsim creates the fleet, times every actor's first
# life (CreateActor → golden-snapshot restore → first answered ping), prints
# P50/P90/P99 + per-actor CSV, and exits without running a workload.
export COLD_START_ONLY="${COLD_START_ONLY:-false}"
# ACTOR_PREFIX names this run's actors (<prefix>-NNNN). Give each run a fresh
# one (e.g. cold-$(date +%s)) when a previous fleet may still be deleting:
# CreateActor on an existing name returns AlreadyExists and the boot — and
# any cold-start measurement — is silently skipped for that actor.
export ACTOR_PREFIX="${ACTOR_PREFIX:-sim}"
if [[ "${WORKLOAD}" == "personal" ]]; then
  export SESSIONS_PER_DAY="${SESSIONS_PER_DAY:-3}"
  export WAKES_PER_DAY="${WAKES_PER_DAY:-40}"
  export SCRIPT_ARG=""
elif [[ "${WORKLOAD}" == "ping" ]]; then
  export SESSIONS_PER_DAY="${SESSIONS_PER_DAY:-0}"   # unused: the loop is continuous
  export WAKES_PER_DAY="${WAKES_PER_DAY:-0}"
  export SCRIPT_ARG=""
  [[ "${PING_ACTORS_PER_USER}" -gt 0 || "${PING_INDEPENDENT}" == "true" ]] || export PING_ACTORS_PER_USER=20
elif [[ "${WORKLOAD}" == "nano-personal-agent" ]]; then
  # The smallest always-on agent that still has a day: same event structure as
  # personal-assistant, every action mocked (dwell = model call, ping = API
  # call, KiB-sized file reads/writes = file open), no synthetic heap.
  export SESSIONS_PER_DAY="${SESSIONS_PER_DAY:-1}"
  export WAKES_PER_DAY="${WAKES_PER_DAY:-0}"
  export THINK_SCALE="${USER_THINK_SCALE:-0.02}"
  export SCRIPT_LOOP="${USER_SCRIPT_LOOP:-true}"
  export RAMP_SECONDS="${USER_RAMP_SECONDS:-1200}"
  export SCRIPT_ARG="nano-personal-agent"
elif [[ "${WORKLOAD}" == "personal-assistant" ]]; then
  # substrate#2230: one lap = one day of an always-on assistant (61 steps,
  # 24 h of think gaps, 440 s of resident dwell, 640→960 MiB resident).
  # Played back-to-back at THINK_SCALE 0.02 (a day in ~30 min); tasks/day = 1.
  export SESSIONS_PER_DAY="${SESSIONS_PER_DAY:-1}"
  export WAKES_PER_DAY="${WAKES_PER_DAY:-0}"
  export THINK_SCALE="${USER_THINK_SCALE:-0.02}"
  export SCRIPT_LOOP="${USER_SCRIPT_LOOP:-true}"
  # Stagger each agent's start of day over most of a lap (24 h × 0.02 =
  # 1,728 s): assistants' days are not aligned, and aligned ones herd every
  # agent into the same 07:30 message cluster at once.
  export RAMP_SECONDS="${USER_RAMP_SECONDS:-1200}"
  export SCRIPT_ARG="personal-assistant"
else
  export SESSIONS_PER_DAY="${SESSIONS_PER_DAY:-8}"   # tasks per agent-day
  export WAKES_PER_DAY="${WAKES_PER_DAY:-0}"
  if [[ "${WORKLOAD}" == */* || "${WORKLOAD}" == *.yaml || "${WORKLOAD}" == *.yml ]]; then
    [[ -f "${WORKLOAD}" ]] || { echo "WORKLOAD=${WORKLOAD}: no such script file" >&2; exit 1; }
    WORKLOAD="$(cd "$(dirname "${WORKLOAD}")" && pwd)/$(basename "${WORKLOAD}")"  # stages cd elsewhere
    export SCRIPT_ARG="/etc/agentscript/script.yaml"   # ConfigMap mount (40-deploy)
  else
    export SCRIPT_ARG="${WORKLOAD}"                     # built-in name
  fi
fi
# Per-ACTOR memory limit (ActorTemplate spec.resources.limits.memory, a
# cgroup on the sandbox — separate from the worker pod's limit). Must exceed
# MEM_TARGET + churn + ~100Mi sentry overhead, or the sandbox is OOM-killed
# (silently, mid-checkpoint → stuck SUSPENDING). With node swap the sandbox's
# shmem pages can page out and mask an undersized limit — badly. The
# coding-session script declares a 1Gi floor (agentsim refuses a smaller
# template), so script workloads default to 1Gi.
actor_mem_default() { case "${WORKLOAD}" in personal|ping|nano-personal-agent) echo 256Mi ;; personal-assistant) echo 1536Mi ;; *) echo 1Gi ;; esac; }
export ACTOR_MEMORY="${ACTOR_MEMORY:-$(actor_mem_default)}"
export ACTOR_CPU="${ACTOR_CPU:-}"   # optional per-actor CPU limit (gVisor: cgroup quota + sentry vCPUs; microVM: guest vCPUs)

# --- worker pod shape (used by the Burstable patch; requests<limits) ---
# Under kubelet LimitedSwap a pod may swap at most request/nodeRAM × swap,
# so the memory REQUEST is also the per-worker swap allowance.
export WORKER_REQ_CPU="${WORKER_REQ_CPU:-200m}"
export WORKER_REQ_MEM="${WORKER_REQ_MEM:-512Mi}"
export WORKER_LIM_CPU="${WORKER_LIM_CPU:-1}"
export WORKER_LIM_MEM="${WORKER_LIM_MEM:-1Gi}"
worker_resources_patch() {
  # The patch replaces the whole resources block: microVM workers must keep
  # their ate.dev/kvm device request or they never get /dev/kvm.
  local kvm=""
  [[ "${SANDBOX_CLASS:-gvisor}" == "microvm" ]] && kvm=',"ate.dev/kvm":"1"'
  printf '{"spec":{"template":{"resources":{"requests":{"cpu":"%s","memory":"%s"%s},"limits":{"cpu":"%s","memory":"%s"%s}}}}}' \
    "${WORKER_REQ_CPU}" "${WORKER_REQ_MEM}" "${kvm}" "${WORKER_LIM_CPU}" "${WORKER_LIM_MEM}" "${kvm}"
}

# --- node swap: RESEARCH-ONLY, not exposed in the TUI and not part of the
# cost model. The 2026-09-28/29 A/B (research/research.md, "Swap on GKE")
# found swap parks more idle agents but yields no sustainable density.
# SWAP_GIB: "" = leave the pool as-is (default); a number = enable
# boot-disk-backed swap of that many GiB on the substrate node pool (NODE
# POOL IS RECREATED). Swap applies to Burstable pods only, so
# WORKER_BURSTABLE=true (the default when swap is on) patches the benchmark
# WorkerPool with requests<limits.
export SWAP_GIB="${SWAP_GIB:-}"
export WORKER_BURSTABLE="${WORKER_BURSTABLE:-$([[ -n "${SWAP_GIB}" ]] && echo true || echo false)}"

# --- load-test mode (./run.sh --load-test) ---
export LOAD_TEST="${LOAD_TEST:-false}"
export WAVE_START="${WAVE_START:-10}"
export WAVE_STEP="${WAVE_STEP:-10}"
export WAVE_INTERVAL="${WAVE_INTERVAL:-3m}"
# Resident-fill gates (all 0/empty = off): relative-to-first-wave P90 bound on
# the CPU probe and turn latency, absolute probe p99, node MemAvailable %,
# node PSI, crashed actors; HOLD_AFTER_FAIL keeps the last clean level
# running after a failed wave and scores it.
export FAIL_REL_P90="${FAIL_REL_P90:-0}"
export FAIL_PROBE_P99_MS="${FAIL_PROBE_P99_MS:-0}"
export FAIL_MEM_AVAIL_PCT="${FAIL_MEM_AVAIL_PCT:-0}"
export FAIL_PSI_MEM_FULL="${FAIL_PSI_MEM_FULL:-0}"
export FAIL_PSI_CPU_SOME="${FAIL_PSI_CPU_SOME:-0}"
export FAIL_CRASHED="${FAIL_CRASHED:-0}"
export HOLD_AFTER_FAIL="${HOLD_AFTER_FAIL:-0s}"
export FAIL_REFUSAL_PCT="${FAIL_REFUSAL_PCT:-5}"
export FAIL_ERROR_PCT="${FAIL_ERROR_PCT:-2}"
export FAIL_WAKE_P99_MS="${FAIL_WAKE_P99_MS:-10000}"
export FAIL_TURN_P99_MS="${FAIL_TURN_P99_MS:-2000}"
# swap mode: SWAP_FILL resident idle actors, park N + wake N every SWAP_EVERY, N × SWAP_MULT per level
export SWAP_FILL="${SWAP_FILL:-0}"
export SCRIPT_SNAPSHOT_STEPS="${SCRIPT_SNAPSHOT_STEPS:-}"   # script mode: park+log a snapshot point after these step counts
export SWAP_START="${SWAP_START:-5}"
export SWAP_MULT="${SWAP_MULT:-2}"
export SWAP_EVERY="${SWAP_EVERY:-10s}"
export SWAP_CYCLE_ALL="${SWAP_CYCLE_ALL:-false}"
export SETUP_PARK_EXISTING="${SETUP_PARK_EXISTING:-false}"   # reuse an existing fleet: skip boots, park whatever is awake
export SCRIPT_CATCHUP="${SCRIPT_CATCHUP:-true}"   # swap mode: replay skipped steps' ops on first wake (false = no first-wake request burst)

if [[ ! -d "${SUBSTRATE_REPO}" ]]; then
  echo "SUBSTRATE_REPO=${SUBSTRATE_REPO} does not exist." >&2
  exit 1
fi
if [[ ! -f "${SUBSTRATE_REPO}/cmd/ate-setup/main.go" ]]; then
  echo "SUBSTRATE_REPO=${SUBSTRATE_REPO} has no cmd/ate-setup: this harness needs Substrate v0.6.0 or later (hack/install-ate.sh is gone)." >&2
  exit 1
fi
if (( ${#BUCKET_NAME} > 56 )); then
  echo "BUCKET_NAME=${BUCKET_NAME} is ${#BUCKET_NAME} characters; at most 56 (setup-gcp creates \"\${BUCKET_NAME}-assets\" beside it). Set BUCKET_NAME." >&2
  exit 1
fi

# require_substrate_gke: stages that provision or delete GCP resources need
# the substrate-gke checkout (setup-gcp and teardown.sh live there now).
require_substrate_gke() {
  if [[ ! -f "${SUBSTRATE_GKE_REPO}/tools/setup-gcp/main.go" ]]; then
    echo "SUBSTRATE_GKE_REPO=${SUBSTRATE_GKE_REPO} has no tools/setup-gcp." >&2
    echo "Clone https://github.com/ai-on-gke/substrate-gke there, or point SUBSTRATE_GKE_REPO at a checkout." >&2
    exit 1
  fi
}

# fetch_credentials writes the cluster's credentials into $KUBECONFIG (ours,
# see above) and verifies them. On corp-managed gcloud installs the CLI's own
# tokens are bound to Certificate Based Access and the GKE endpoint rejects
# them ("the server has asked for the client to provide credentials"); ADC
# tokens are not CBA-bound, so retry with an ADC-using kubeconfig entry. The
# switch is an environment variable for this process tree — the user's
# gcloud configuration is left alone.
fetch_credentials() {
  gcloud container clusters get-credentials "${CLUSTER_NAME}" \
    --location "${CLUSTER_LOCATION}" --project "${PROJECT_ID}" >/dev/null || return 1
  kubectl get ns >/dev/null 2>&1 && return 0
  echo "kubectl auth failed; retrying with Application Default Credentials..." >&2
  export CLOUDSDK_CONTAINER_USE_APPLICATION_DEFAULT_CREDENTIALS=true
  gcloud container clusters get-credentials "${CLUSTER_NAME}" \
    --location "${CLUSTER_LOCATION}" --project "${PROJECT_ID}" >/dev/null || return 1
  kubectl get ns >/dev/null 2>&1
}

# kube_ready: the kubeconfig reaches the cluster, fetching credentials first
# when it does not yet (a fresh kubeconfig, or expired exec credentials).
kube_ready() {
  kubectl get ns >/dev/null 2>&1 && return 0
  fetch_credentials
}

# require_kube: for stages that only make sense on a reachable cluster.
require_kube() {
  kube_ready && return 0
  echo "cannot reach cluster ${CLUSTER_NAME} (${CLUSTER_LOCATION}, project ${PROJECT_ID}) through ${KUBECONFIG}" >&2
  exit 1
}

# kubectl_ate prints the path of a kubectl-ate built from SUBSTRATE_REPO's
# current commit, building it once per commit. A binary from another commit
# is not safe to reuse: the API moved to v1 in 2026-10, and a pre-v1 client
# (an old bin/kubectl-ate, or one on PATH) cannot talk to a v1 server.
kubectl_ate() {
  local rev bin
  rev="$(git -C "${SUBSTRATE_REPO}" rev-parse --short=12 HEAD 2>/dev/null || echo unknown)"
  bin="${TCO_CACHE_DIR}/bin/kubectl-ate-${rev}"
  if [[ ! -x "${bin}" ]]; then
    mkdir -p "$(dirname "${bin}")"
    echo "building kubectl-ate at substrate@${rev} (once per commit)..." >&2
    (cd "${SUBSTRATE_REPO}" && go build -o "${bin}" ./cmd/kubectl-ate) >&2 || return 1
  fi
  echo "${bin}"
}

# deploy_args prints the container args of a Deployment in the Substrate
# namespace (empty when it does not exist).
deploy_args() {
  kubectl -n "${ATE_NAMESPACE:-ate-system}" get deploy "$1" \
    -o jsonpath='{.spec.template.spec.containers[*].args}' 2>/dev/null || true
}
# router_admits_sim / api_admits_sim: this harness's identity is on the
# ingress router's allowlist / among ate-api-server's bootstrap owners. Both
# are flags ate-setup writes onto the Deployments at install time.
# (Output is captured, not piped into grep -q: under pipefail an early-exiting
# grep can fail the pipeline.)
router_admits_sim() { [[ "$(deploy_args atenet-router)" == *"${SIM_SPIFFE_ID}"* ]]; }
api_admits_sim()    { [[ "$(deploy_args ate-api-server)" == *"${SIM_SPIFFE_ID}"* ]]; }
sim_admitted()      { router_admits_sim && api_admits_sim; }

# --- "already in place?" checks, shared by run.sh and the tco TUI ---
# Each returns 0 when its stage can be skipped. They only read.
cluster_ready() {
  [[ "$(gcloud container clusters describe "${CLUSTER_NAME}" --location "${CLUSTER_LOCATION}" \
        --project "${PROJECT_ID}" --format='value(status)' 2>/dev/null)" == "RUNNING" ]] || return 1
  # Credentials go into this harness's own kubeconfig (lib.sh), fetched here
  # when the file does not have them yet.
  kube_ready 2>/dev/null || return 1
  # Substrate needs 1.37+ on the control plane and every node pool; an older
  # cluster must go through stage 1, where setup-gcp says how to upgrade it.
  local versions v minor
  versions=$(gcloud container clusters describe "${CLUSTER_NAME}" --location "${CLUSTER_LOCATION}" \
    --project "${PROJECT_ID}" --format='value(currentMasterVersion,nodePools[].version)' 2>/dev/null | tr ';\t' '  ')
  for v in ${versions}; do
    minor="${v#1.}"; minor="${minor%%.*}"
    [[ "${minor}" =~ ^[0-9]+$ ]] && (( minor < 37 )) && return 1
  done
  # A requested swap change means stage 1 must run (it applies swapConfig).
  if [[ -n "${SWAP_GIB:-}" ]]; then
    local cur
    cur=$(gcloud beta container node-pools describe substrate-node-pool \
      --cluster "${CLUSTER_NAME}" --location "${CLUSTER_LOCATION}" --project "${PROJECT_ID}" \
      --format='value(config.linuxNodeConfig.swapConfig.bootDiskProfile.swapSizeGib)' 2>/dev/null)
    [[ "${cur}" == "${SWAP_GIB}" ]] || return 1
  fi
  return 0
}
substrate_ready() {
  local ns="${ATE_NAMESPACE:-ate-system}"
  [[ "$(kubectl -n "${ns}" get deploy ate-api-server -o jsonpath='{.status.readyReplicas}' 2>/dev/null)" -ge 1 ]] 2>/dev/null || return 1
  # Only a scheduled-and-ready atelet counts: without it workers have no
  # credential broker and can never report capacity.
  local ready
  ready=$(kubectl -n "${ns}" get ds -l app=atelet -o jsonpath='{.items[0].status.numberReady}' 2>/dev/null)
  [[ "${ready:-0}" -ge 1 ]] || return 1
  # An install that does not admit this harness (one made by hand, by
  # substrate-gke's installer, or before v1) is not ready for it: the router
  # allowlist and the API's bootstrap owners are install-time settings, so
  # stage 2 has to run and set them.
  sim_admitted || return 1
  # microVM runs need the microvm SandboxConfig, which a gVisor-only install skips.
  if [[ "${SANDBOX_CLASS}" == "microvm" ]]; then
    local sc
    sc=$(kubectl get sandboxconfigs -o name 2>/dev/null) || return 1
    [[ "${sc}" == *microvm* ]] || return 1
  fi
}
workloads_ready() {
  local ready
  ready=$(kubectl -n benchmark-workloads get workerpool "${WORKER_POOL}" \
          -o jsonpath='{.status.readyReplicas}' 2>/dev/null) || return 1
  [[ "${ready:-0}" -eq "${WORKER_COUNT}" ]] || return 1
  # The pool must run the sandbox class this run asks for.
  local cls
  cls=$(kubectl -n benchmark-workloads get workerpool "${WORKER_POOL}" \
        -o jsonpath='{.spec.sandboxClasses[*].name}' 2>/dev/null)
  [[ " ${cls} " == *" ${SANDBOX_CLASS} "* ]] || return 1
  # kubectl-ate from SUBSTRATE_REPO's current commit (lib.sh builds it once):
  # an older binary cannot talk to the v1 API.
  local ate
  ate=$(kubectl_ate 2>/dev/null) || return 0   # CLI unavailable; trust the pool
  # A transient CLI failure (port-forward flake, API timeout) must never trigger a
  # redeploy: deploy.sh recreates the actor template and rolls the worker pool, which
  # crashes every awake actor. Retry, and treat a CLI that cannot answer as "ready".
  local tmpl rc=1
  for attempt in 1 2 3; do
    tmpl=$("$ate" get actor-template glutton -a benchmark-workloads -o json 2>&1) && rc=0 && break
    # A template that does not exist is an answer, not a flake: deploy it.
    shopt -s nocasematch
    if [[ "$tmpl" == *notfound* || "$tmpl" == *"not found"* ]]; then shopt -u nocasematch; return 1; fi
    shopt -u nocasematch
    sleep 5
  done
  [[ $rc -eq 0 ]] || { echo "workloads_ready: template lookup unavailable; assuming deployed" >&2; return 0; }
  # Deployed means the golden snapshot exists; the per-actor memory limit
  # lives in the template too (bytes in the v1 API): redeploy if it changed.
  python3 -c '
import json, sys
t = json.loads(sys.argv[1])
t = t["actorTemplates"][0] if "actorTemplates" in t else t
golden = (((t.get("status") or {}).get("goldenSnapshotStatus") or {}).get("goldenTag") or {}).get("name")
if not golden:
    sys.exit(1)
units = {"Ki": 1 << 10, "Mi": 1 << 20, "Gi": 1 << 30, "Ti": 1 << 40}
want = sys.argv[2]
want_bytes = int(want[:-2]) * units[want[-2:]] if want[-2:] in units else int(want)
have = ((t.get("resources") or {}).get("limits") or {}).get("memoryBytes")
sys.exit(0 if have is None or int(have) == want_bytes else 1)' "$tmpl" "${ACTOR_MEMORY}" 2>/dev/null
}

# The substrate scripts we still call (benchmarking/workloads/deploy.sh)
# source .ate-dev-env.sh at their repo root when it exists, and its exports
# would override ours; write the RESOLVED values there so they see the same
# world we do. A file we did not generate is backed up first, once.
sync_substrate_env() {
  local f="${SUBSTRATE_REPO}/.ate-dev-env.sh"
  if [[ -f "${f}" ]] && ! grep -q '^# generated by substrate-agents-tco' "${f}"; then
    cp "${f}" "${f}.before-agents-tco-$(date +%Y%m%d-%H%M%S)"
  fi
  {
    echo "# generated by substrate-agents-tco/service/experiment — do not edit"
    for v in PROJECT_ID PROJECT_NUMBER GCE_REGION CLUSTER_LOCATION NETWORK \
             SUBNETWORK CLUSTER_NAME CLUSTER_VERSION RELEASE_CHANNEL NODE_POOL_NAME \
             NODE_MACHINE_TYPE ENABLE_NESTED_VIRTUALIZATION SEPARATE_SYSTEM_NODES \
             KUBECONFIG KUBECTL_CONTEXT BUCKET_NAME SNAPSHOT_LOCATION \
             SNAPSHOT_TRANSFER_GSA_NAME NODE_GSA_NAME ARTIFACT_REGISTRY_REPOSITORY \
             KO_DOCKER_REPO KO_DEFAULTPLATFORMS; do
      printf 'export %s=%q\n' "$v" "${!v}"
    done
    printf 'export PATH="$HOME/go/bin:$PATH"\n'
  } > "${f}"
}
