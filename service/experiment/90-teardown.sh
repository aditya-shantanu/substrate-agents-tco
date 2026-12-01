#!/usr/bin/env bash
# Deletes the experiment cluster — the cost driver — via substrate-gke's
# teardown.sh (the other half of setup-gcp).
#   90-teardown.sh            the cluster only; the buckets stay (pennies)
#   90-teardown.sh --bucket   also the snapshot and micro-VM asset buckets and
#                             the IAM bindings on them (teardown --cluster-scoped)
# Never touched: what every Substrate cluster in the project shares — the
# ate-snapshot-transfer and ate-gke-node service accounts, the monitoring
# dashboards, the Artifact Registry repository. To remove those too, once no
# other Substrate cluster uses the project:
#   (cd service/experiment && source lib.sh && NO_DEV_ENV=1 \
#      "$SUBSTRATE_GKE_REPO/tools/setup-gcp/teardown.sh" --all --delete-repository)
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

mode="--delete-cluster"
case "${1:-}" in
  "") ;;
  --bucket) mode="--cluster-scoped" ;;
  *) echo "usage: $0 [--bucket]" >&2; exit 2 ;;
esac

TEARDOWN="${SUBSTRATE_GKE_REPO}/tools/setup-gcp/teardown.sh"
if [[ -x "${TEARDOWN}" ]]; then
  # NO_DEV_ENV: our exported values, not a .ate-dev-env.sh in the working
  # directory. NODE_POOL_NAME unset: deleting the cluster removes its pools,
  # so skip the separate (slow) pool deletion.
  env -u NODE_POOL_NAME NO_DEV_ENV=1 "${TEARDOWN}" "${mode}"
else
  echo "SUBSTRATE_GKE_REPO=${SUBSTRATE_GKE_REPO} has no tools/setup-gcp/teardown.sh; deleting with gcloud directly" >&2
  gcloud container clusters delete "${CLUSTER_NAME}" \
    --location "${CLUSTER_LOCATION}" --project "${PROJECT_ID}" --quiet
  if [[ "${mode}" == "--cluster-scoped" ]]; then
    gcloud storage rm -r "gs://${BUCKET_NAME}" --project "${PROJECT_ID}" || true
    gcloud storage rm -r "gs://${BUCKET_NAME}-assets" --project "${PROJECT_ID}" || true
  fi
fi

# The cluster is gone; so are the credentials this harness kept for it. Only
# its own file is removed — a KUBECONFIG the caller exported is left alone.
if [[ "${KUBECONFIG}" == "${TCO_CACHE_DIR}/kubeconfig/"* ]]; then
  rm -f "${KUBECONFIG}"
fi
