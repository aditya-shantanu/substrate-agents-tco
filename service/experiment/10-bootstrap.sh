#!/usr/bin/env bash
# Creates the GKE cluster (1.37+, worker pool + two small system pools), the
# snapshot and micro-VM asset buckets, the node and snapshot-transfer service
# accounts, the Artifact Registry repository images are pushed to, and the
# IAM bindings — all via substrate-gke's setup-gcp (idempotent; it moved there
# from the Substrate repo). Then fetches kubectl credentials into this
# harness's own kubeconfig and holds node upgrades off for the run (an
# upgrade mid-run CRASHes every awake actor).
# Takes ~10-15 min on first run.
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
require_substrate_gke
sync_substrate_env

# setup-gcp reads everything from the environment lib.sh exported (PROJECT_ID,
# CLUSTER_*, RELEASE_CHANNEL, NODE_MACHINE_TYPE, ENABLE_NESTED_VIRTUALIZATION,
# SEPARATE_SYSTEM_NODES, BUCKET_NAME, SNAPSHOT_TRANSFER_GSA_NAME,
# CREATE_ARTIFACT_REPOSITORY, KO_DOCKER_REPO). It is its own Go module.
echo "setup-gcp bootstrap: cluster ${CLUSTER_NAME} (${CLUSTER_LOCATION}, GKE ${CLUSTER_VERSION}/${RELEASE_CHANNEL}, ${NODE_MACHINE_TYPE}, nested virt ${ENABLE_NESTED_VIRTUALIZATION}, system pools ${SEPARATE_SYSTEM_NODES}), images → ${KO_DOCKER_REPO}"
go -C "${SUBSTRATE_GKE_REPO}/tools/setup-gcp" run . bootstrap

if ! fetch_credentials; then
  echo "could not fetch working kubectl credentials for ${CLUSTER_NAME} into ${KUBECONFIG}" >&2
  exit 1
fi
echo "kubectl credentials: ${KUBECONFIG} (context ${KUBE_CONTEXT}); your own kubeconfig is untouched"

# Keep node upgrades from landing mid-run. A cluster on a release channel
# (ours: 1.37 is channel-only) cannot turn node auto-upgrade off, so the
# per-pool switch is tried first and a maintenance exclusion is the fallback:
# 30 days without minor or node upgrades, renewed on every bootstrap.
upgrades_held=true
for pool in $(gcloud container node-pools list --cluster "${CLUSTER_NAME}" \
    --location "${CLUSTER_LOCATION}" --project "${PROJECT_ID}" --format="value(name)"); do
  gcloud container node-pools update "${pool}" \
    --cluster "${CLUSTER_NAME}" --location "${CLUSTER_LOCATION}" \
    --project "${PROJECT_ID}" --no-enable-autoupgrade --quiet >/dev/null 2>&1 || upgrades_held=false
done
if [[ "${upgrades_held}" != true ]]; then
  excl_start="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  excl_end="$(python3 -c 'import datetime; print((datetime.datetime.now(datetime.timezone.utc)+datetime.timedelta(days=30)).strftime("%Y-%m-%dT%H:%M:%SZ"))')"
  gcloud container clusters update "${CLUSTER_NAME}" \
    --location "${CLUSTER_LOCATION}" --project "${PROJECT_ID}" \
    --remove-maintenance-exclusion tco-no-upgrades --quiet >/dev/null 2>&1 || true
  if gcloud container clusters update "${CLUSTER_NAME}" \
      --location "${CLUSTER_LOCATION}" --project "${PROJECT_ID}" \
      --add-maintenance-exclusion-name tco-no-upgrades \
      --add-maintenance-exclusion-start "${excl_start}" \
      --add-maintenance-exclusion-end "${excl_end}" \
      --add-maintenance-exclusion-scope no_minor_or_node_upgrades --quiet >/dev/null; then
    echo "node upgrades held off until ${excl_end} (maintenance exclusion tco-no-upgrades)"
  else
    echo "WARNING: could not turn node auto-upgrade off or add a maintenance exclusion; an upgrade during a run crashes every awake actor" >&2
  fi
else
  echo "node auto-upgrade off on every pool"
fi

# Optional: size the substrate node pool (empty NODE_COUNT leaves it alone).
if [[ -n "${NODE_COUNT:-}" ]]; then
  gcloud container clusters resize "${CLUSTER_NAME}" \
    --node-pool substrate-node-pool --num-nodes "${NODE_COUNT}" \
    --location "${CLUSTER_LOCATION}" --project "${PROJECT_ID}" --quiet
fi

# Optional: GKE-native node swap (boot-disk profile; Burstable pods only).
# Applying/changing it RECREATES the pool's nodes (~5-10 min).
if [[ -n "${SWAP_GIB:-}" ]]; then
  CUR=$(gcloud beta container node-pools describe substrate-node-pool \
    --cluster "${CLUSTER_NAME}" --location "${CLUSTER_LOCATION}" --project "${PROJECT_ID}" \
    --format='value(config.linuxNodeConfig.swapConfig.bootDiskProfile.swapSizeGib)' 2>/dev/null || true)
  if [[ "${CUR}" != "${SWAP_GIB}" ]]; then
    echo "enabling node swap: ${SWAP_GIB} GiB boot-disk-backed (node pool recreates)..."
    SWAP_CFG="$(mktemp)"
    cat > "${SWAP_CFG}" <<SWAPCFG
linuxConfig:
  swapConfig:
    enabled: true
    bootDiskProfile:
      swapSizeGib: ${SWAP_GIB}
SWAPCFG
    gcloud beta container node-pools update substrate-node-pool \
      --cluster "${CLUSTER_NAME}" --location "${CLUSTER_LOCATION}" --project "${PROJECT_ID}" \
      --system-config-from-file="${SWAP_CFG}" --quiet
    rm -f "${SWAP_CFG}"
  else
    echo "node swap already at ${SWAP_GIB} GiB"
  fi
fi

kubectl get nodes
