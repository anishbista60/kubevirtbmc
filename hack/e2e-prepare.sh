#!/usr/bin/env bash
# Prepare the e2e Kind cluster for the Chainsaw suite: load the built images,
# install KubeVirt, cert-manager and Multus, then deploy the controller.
# Components that are already installed are left alone, so it is safe to re-run.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT_DIR}"

KIND_CLUSTER="${KIND_CLUSTER:-kvbmc-e2e}"
KIND="${KIND:-kind}"
KUBECTL="${KUBECTL:-kubectl}"
: "${MGR_IMG:?run this through 'make e2e-prepare'}"
: "${AGT_IMG:?run this through 'make e2e-prepare'}"
# Version pins live in the Makefile, which exports them.
: "${KUBEVIRT_VERSION:?}" "${CERT_MANAGER_VERSION:?}" "${MULTUS_VERSION:?}" "${CNI_PLUGINS_VERSION:?}"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "${TMP_DIR}"' EXIT

log() { echo "==> $*"; }

# Everything below changes the cluster in the current context, so make sure it
# is the e2e one and not whatever the developer happened to be using.
require_kind_context() {
  local context
  context="$("${KUBECTL}" config current-context 2>/dev/null || true)"
  if [[ "${context}" != "kind-${KIND_CLUSTER}" ]]; then
    echo "error: current kube context is '${context}', expected 'kind-${KIND_CLUSTER}'" >&2
    echo "       run 'make e2e-setup', then 'kubectl config use-context kind-${KIND_CLUSTER}'" >&2
    exit 1
  fi
}

kubevirt_phase() {
  "${KUBECTL}" get kubevirt kubevirt -n kubevirt -o jsonpath='{.status.phase}' --ignore-not-found 2>/dev/null || true
}

apply_kubevirt() {
  local base="https://github.com/kubevirt/kubevirt/releases/download/${KUBEVIRT_VERSION}"
  local emulation=false
  [[ -e /dev/kvm ]] || emulation=true

  log "installing KubeVirt ${KUBEVIRT_VERSION} (useEmulation=${emulation})"
  "${KUBECTL}" apply -f "${base}/kubevirt-operator.yaml"
  "${KUBECTL}" apply -f "${base}/kubevirt-cr.yaml"
  # The agent suite reuses this install and needs the RebootPolicy gate.
  "${KUBECTL}" patch kubevirt kubevirt -n kubevirt --type=merge -p \
    "{\"spec\":{\"configuration\":{\"developerConfiguration\":{\"useEmulation\":${emulation},\"featureGates\":[\"RebootPolicy\"]}}}}"
}

apply_cert_manager() {
  log "installing cert-manager ${CERT_MANAGER_VERSION}"
  "${KUBECTL}" apply -f "https://github.com/cert-manager/cert-manager/releases/download/${CERT_MANAGER_VERSION}/cert-manager.yaml"
}

# Kind node images may not ship the bridge plugin the test networks need.
install_bridge_plugin() {
  local node arch dir
  for node in $("${KIND}" get nodes --name "${KIND_CLUSTER}"); do
    if docker exec "${node}" test -x /opt/cni/bin/bridge; then
      continue
    fi
    arch="$(docker exec "${node}" uname -m)"
    case "${arch}" in
      x86_64) arch=amd64 ;;
      aarch64 | arm64) arch=arm64 ;;
      *) echo "error: unsupported architecture '${arch}' on ${node}" >&2; exit 1 ;;
    esac
    dir="${TMP_DIR}/${arch}"
    if [[ ! -f "${dir}/bridge" ]]; then
      mkdir -p "${dir}"
      curl -fsSL -o "${dir}/cni-plugins.tgz" \
        "https://github.com/containernetworking/plugins/releases/download/${CNI_PLUGINS_VERSION}/cni-plugins-linux-${arch}-${CNI_PLUGINS_VERSION}.tgz"
      tar -xzf "${dir}/cni-plugins.tgz" -C "${dir}" ./bridge
    fi
    log "installing the bridge CNI plugin on ${node}"
    docker cp "${dir}/bridge" "${node}:/opt/cni/bin/bridge"
    docker exec "${node}" chmod +x /opt/cni/bin/bridge
  done
}

install_multus() {
  if "${KUBECTL}" get daemonset kube-multus-ds -n kube-system >/dev/null 2>&1; then
    log "Multus is already installed"
  else
    install_bridge_plugin
    log "installing Multus ${MULTUS_VERSION}"
    "${KUBECTL}" apply -f "https://raw.githubusercontent.com/k8snetworkplumbingwg/multus-cni/${MULTUS_VERSION}/deployments/multus-daemonset-thick.yml"
  fi
  # The stock limits (100m CPU, 50Mi) throttle Multus when tests start pods in
  # parallel, and pod sandboxes then fail with "context deadline exceeded".
  "${KUBECTL}" set resources daemonset/kube-multus-ds -n kube-system -c kube-multus --limits=cpu=1,memory=256Mi
  "${KUBECTL}" rollout status daemonset/kube-multus-ds -n kube-system --timeout=180s
}

deploy_controller() {
  local ns=kubevirtbmc-system deploy=deployment/kubevirtbmc-controller-manager existed=false
  if "${KUBECTL}" get "${deploy}" -n "${ns}" >/dev/null 2>&1; then
    existed=true
  fi
  log "deploying the controller (${MGR_IMG})"
  make deploy IMG="${MGR_IMG}"
  # A rebuilt image under the same tag does not change the pod template.
  if [[ "${existed}" == true ]]; then
    "${KUBECTL}" rollout restart "${deploy}" -n "${ns}"
  fi
  "${KUBECTL}" rollout status "${deploy}" -n "${ns}" --timeout=180s
}

require_kind_context

log "loading images into Kind cluster ${KIND_CLUSTER}"
"${KIND}" load docker-image --name "${KIND_CLUSTER}" "${MGR_IMG}" "${AGT_IMG}"

# Multus goes first: it rewrites the node's CNI config, which would disturb
# pods that are starting at the same time.
if [[ "${MULTUS_INSTALL_SKIP:-}" != true ]]; then
  install_multus
fi

# KubeVirt and cert-manager do not depend on each other: apply both, then wait.
wait_kubevirt=false
wait_cert_manager=false
if [[ "${KUBEVIRT_INSTALL_SKIP:-}" != true ]]; then
  if [[ "$(kubevirt_phase)" == Deployed ]]; then
    log "KubeVirt is already installed"
  else
    apply_kubevirt
    wait_kubevirt=true
  fi
fi
if [[ "${CERT_MANAGER_INSTALL_SKIP:-}" != true ]]; then
  if "${KUBECTL}" get crd certificates.cert-manager.io >/dev/null 2>&1; then
    log "cert-manager is already installed"
  else
    apply_cert_manager
  fi
  wait_cert_manager=true
fi
if [[ "${wait_cert_manager}" == true ]]; then
  log "waiting for cert-manager"
  "${KUBECTL}" wait deployment --all -n cert-manager --for=condition=Available --timeout=5m
fi
if [[ "${wait_kubevirt}" == true ]]; then
  log "waiting for KubeVirt"
  "${KUBECTL}" wait kubevirt/kubevirt -n kubevirt --for=jsonpath='{.status.phase}'=Deployed --timeout=8m
fi

deploy_controller
log "cluster is ready"
