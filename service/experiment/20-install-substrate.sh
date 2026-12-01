#!/usr/bin/env bash
# Builds (ko) and installs the Substrate control plane onto the cluster with
# upstream's ate-setup (it replaced hack/install-ate.sh): CRDs and RBAC,
# podcertificate controller, PostgreSQL, ate-api-server, ate-idp-server,
# ate-controller, the atenet router and egress, the SandboxConfigs and the
# atelet DaemonSet. Idempotent.
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
require_kube
sync_substrate_env

cd "${SUBSTRATE_REPO}"

# Bare-metal machine types (C3/C4 *-metal) take Hyperdisk only; Substrate's
# bundled Postgres claims the cluster's default StorageClass, which GKE sets
# to pd-balanced. When Postgres would land on a metal node (no separate
# system pools), make Hyperdisk Balanced the default first.
postgres_nodes="$(kubectl get nodes -l ate.dev/workloadType=ate-postgres -o name)"
node_types="$(kubectl get nodes -o jsonpath='{.items[*].metadata.labels.node\.kubernetes\.io/instance-type}')"
if [[ -z "${postgres_nodes}" && "${node_types}" == *-metal* ]]; then
  kubectl apply -f - >/dev/null <<'SC'
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: hyperdisk-balanced
  annotations:
    storageclass.kubernetes.io/is-default-class: "true"
provisioner: pd.csi.storage.gke.io
parameters:
  type: hyperdisk-balanced
volumeBindingMode: WaitForFirstConsumer
allowVolumeExpansion: true
SC
  kubectl annotate storageclass standard-rwo storageclass.kubernetes.io/is-default-class=false --overwrite >/dev/null 2>&1 || true
  echo "bare-metal node(s): default StorageClass set to hyperdisk-balanced"
fi

# --- settings ate-setup takes from the environment ---
# NO_DEV_ENV: every value comes from lib.sh, not from a .ate-dev-env.sh.
export NO_DEV_ENV=1

# Egress credential provider (required). The benchmark actors call no
# external APIs, so injection stays off.
export ATE_CREDENTIAL_PROVIDER="${ATE_CREDENTIAL_PROVIDER:-{\"enabled\":false\}}"

# Substrate v1 authenticates and authorizes every caller, at two doors:
#   - the ingress router admits only the client SPIFFE IDs on its allowlist
#     (agentsim reaches every actor through the router);
#   - ate-api-server checks every call against its access policies (agentsim
#     and the autosuspender create, suspend, resume, list and delete actors).
# Both are install-time settings, and each deploy REPLACES them, so the
# harness's identity goes in next to the defaults: atenet-client (what
# `kubectl ate proxy actor` presents) and ate-client (what kubectl-ate and
# deploy.sh authenticate as). A bootstrap owner is a global owner — fine for
# a benchmark cluster, not for a shared one.
ATE_NS="${ATE_NAMESPACE:-ate-system}"
export ATE_INGRESS_ALLOWED_SPIFFE_IDS="${ATE_INGRESS_ALLOWED_SPIFFE_IDS:-spiffe://cluster.local/ns/${ATE_NS}/sa/atenet-client,${SIM_SPIFFE_ID}}"
export ATE_API_AUTHZ_BOOTSTRAP_OWNERS="${ATE_API_AUTHZ_BOOTSTRAP_OWNERS:-system:serviceaccount:${ATE_NS}:ate-client,${SIM_SPIFFE_ID}}"
for setting in ATE_INGRESS_ALLOWED_SPIFFE_IDS ATE_API_AUTHZ_BOOTSTRAP_OWNERS; do
  if [[ ",${!setting}," != *",${SIM_SPIFFE_ID},"* ]]; then
    echo "WARNING: ${setting} does not include ${SIM_SPIFFE_ID}; agentsim and the autosuspender will be refused" >&2
  fi
done

# SandboxConfigs to install. gvisor,microvm is upstream's default, but the
# microvm half downloads the Kata/Cloud Hypervisor assets and uploads them to
# gs://${BUCKET_NAME}-assets on every deploy — skip it on a gVisor-only run.
if [[ -z "${ATE_INSTALL_SANDBOX_CLASSES:-}" ]]; then
  if [[ "${SANDBOX_CLASS}" == "microvm" ]]; then
    export ATE_INSTALL_SANDBOX_CLASSES="gvisor,microvm"
  else
    export ATE_INSTALL_SANDBOX_CLASSES="gvisor"
  fi
fi

# System pools: when the cluster has nodes labelled for them (setup-gcp's
# SEPARATE_SYSTEM_NODES), pin the control plane and PostgreSQL there; without
# them ate-setup must NOT cordon, or the system components stay Pending.
if [[ -z "${ATE_INSTALL_CORDON_SYSTEM_INFRA_COMPONENTS:-}" ]]; then
  infra="$(kubectl get nodes -l ate.dev/workloadType=ate-system-infra -o name)"
  pg="$(kubectl get nodes -l ate.dev/workloadType=ate-postgres -o name)"
  if [[ -n "${infra}" && -n "${pg}" ]]; then
    export ATE_INSTALL_CORDON_SYSTEM_INFRA_COMPONENTS=true
    echo "system node pools present: control plane and PostgreSQL are kept off the worker nodes"
  else
    export ATE_INSTALL_CORDON_SYSTEM_INFRA_COMPONENTS=false
    echo "no system node pools: Substrate's system components share the worker nodes"
  fi
fi

# A first rollout pulls every image onto fresh nodes; upstream's 1m default
# is tight for that.
export ATE_INSTALL_ROLLOUT_TIMEOUT="${ATE_INSTALL_ROLLOUT_TIMEOUT:-5m}"

# A source build pushes the envoy dataplane image with `docker buildx build
# --push`, which authenticates through docker's credential helpers (ko uses
# gcloud/ADC on its own). Say so up front rather than fail mid-install.
registry_host="${KO_DOCKER_REPO%%/*}"
if [[ -z "${ATE_IMAGE_REPO:-}" ]] && ! grep -qs "\"${registry_host}\"" "${DOCKER_CONFIG:-$HOME/.docker}/config.json"; then
  echo "NOTE: docker has no credential helper for ${registry_host}; if the image push below is refused, run:" >&2
  echo "      gcloud auth configure-docker ${registry_host}" >&2
fi

# ATE_IMAGE_REPO + ATE_IMAGE_TAG (both read by ate-setup) install a published
# release instead of building, e.g. ghcr.io/agent-substrate/substrate + v1.0.0
# with SUBSTRATE_REPO checked out at that tag. Unset = build from source.
go run ./cmd/ate-setup deploy ate-system

# The API server's NetworkPolicy admits only Substrate's own components and
# namespaces carrying this label; without it every call from the harness
# times out with no error that says why.
kubectl create namespace "${SIM_NAMESPACE}" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
kubectl label namespace "${SIM_NAMESPACE}" ate.dev/api-access=true --overwrite >/dev/null
echo "namespace ${SIM_NAMESPACE}: labelled ate.dev/api-access=true"

kubectl -n "${ATE_NS}" get pods
