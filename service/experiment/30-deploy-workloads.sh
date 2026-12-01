#!/usr/bin/env bash
# Deploys the glutton ActorTemplate (atespace benchmark-workloads) and the
# benchmark-worker WorkerPool with $WORKER_COUNT workers of $SANDBOX_CLASS,
# via substrate's benchmarking/workloads/deploy.sh.
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
require_kube
sync_substrate_env
command -v jq >/dev/null || { echo "jq is required (deploy.sh waits for the golden snapshot with it)" >&2; exit 1; }

cd "${SUBSTRATE_REPO}"
# Shape the workers BEFORE deploy.sh scales the pool: a previous run's
# (larger) requests persist through `apply`, and deploy.sh waits for the
# rollout — with 60 workers at 512Mi requests that wait times out.
if [[ "${WORKER_BURSTABLE:-false}" == "true" ]]; then
  kubectl -n benchmark-workloads patch workerpool "${WORKER_POOL}" --type merge \
    -p "$(worker_resources_patch)" 2>/dev/null || true
fi
# deploy.sh waits for the pool rollout and the golden snapshot; a 60-worker
# rollout needs more than its 300s default (--wait-timeout; it no longer
# reads WAIT_TIMEOUT_SECS from the environment).
# WORKLOAD_TEMPLATES: deploy.sh's default set is four templates (sleep,
# glutton and two durable-dir variants), each waiting on its own golden
# snapshot; this harness only ever creates actors from glutton.
# --actor-cpu: deploy.sh defaults the per-actor CPU limit to 1 core, and the
# scheduler books it against each worker's CPU capacity; ACTOR_CPU overrides.
# WORKER_MEMORY sizes each worker pod (request = limit); empty leaves the
# pool unsized, so the scheduler packs actors per worker without a memory
# bound — the same shape the archived runs used.
# (The --worker-node-selector / --worker-toleration flags of the old pinned
# worktree are not upstream; pin workers through the WorkerPool instead.)
if [[ -n "${WORKER_NODE_SELECTOR:-}${WORKER_TOLERATION:-}" ]]; then
  echo "WORKER_NODE_SELECTOR / WORKER_TOLERATION are no longer supported by upstream's deploy.sh; patch the ${WORKER_POOL} WorkerPool's spec.template instead" >&2
  exit 1
fi
export WORKLOAD_TEMPLATES="${WORKLOAD_TEMPLATES:-glutton}"
./benchmarking/workloads/deploy.sh --deploy \
  --worker-count "${WORKER_COUNT}" --sandbox-class "${SANDBOX_CLASS:-gvisor}" \
  --actor-memory "${ACTOR_MEMORY}" ${ACTOR_CPU:+--actor-cpu "${ACTOR_CPU}"} \
  ${WORKER_MEMORY:+--worker-memory "${WORKER_MEMORY}"} \
  --wait-timeout "${DEPLOY_WAIT_SECS:-900}"

# Swap applies only to Burstable pods: give workers requests<limits so the
# kernel may actually swap their cold pages.
if [[ "${WORKER_BURSTABLE:-false}" == "true" ]]; then
  kubectl -n benchmark-workloads patch workerpool "${WORKER_POOL}" --type merge -p "$(worker_resources_patch)"
  echo "workerpool patched Burstable (${WORKER_REQ_CPU}/${WORKER_REQ_MEM} req, ${WORKER_LIM_CPU}/${WORKER_LIM_MEM} lim)"
fi

kubectl get workerpools -A
