#!/usr/bin/env bash
# Module 06 helper: Cluster API on kind with the Docker provider (CAPD). Run from WSL (Path B).
# Every command wraps steps that 06-cluster-api/README.md teaches by hand, so you can rebuild fast
# after you've done them once, and so the whole module can test itself.
#
#   scripts/capi.sh mgmt-up              Lab 6.1  kind management cluster + Cluster API providers
#   scripts/capi.sh cluster-up           Lab 6.2  workload cluster dev-1: create, kubeconfig, Calico
#   scripts/capi.sh scale <n>            Lab 6.3  set the number of worker machines
#   scripts/capi.sh upgrade [version]    Lab 6.4  change dev-1's Kubernetes version
#   scripts/capi.sh kill-worker          Lab 6.5  delete a worker's container behind Cluster API's back
#   scripts/capi.sh verify <check>       grade a lab: cluster | scale <n> | upgrade [version] | heal
#   scripts/capi.sh status               clusterctl describe + machines + nodes
#   scripts/capi.sh down                 delete dev-1 the right way, then the management cluster
#   scripts/capi.sh test                 self-test: all of the above in order (~25 minutes)
#
# Versions are pinned below. Override any of them with an environment variable, for example:
#   CLUSTER=dev-2 scripts/capi.sh cluster-up

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MODULE="$ROOT/06-cluster-api"

CAPI_VERSION="${CAPI_VERSION:-v1.14.5}"        # Cluster API + its kubeadm and Docker providers
MGMT="${MGMT:-capi-mgmt}"                      # kind cluster that runs the Cluster API controllers
CLUSTER="${CLUSTER:-dev-1}"                    # the workload cluster
K8S_VERSION="${K8S_VERSION:-v1.34.11}"          # dev-1 starts here (Lab 6.2)...
UPGRADE_VERSION="${UPGRADE_VERSION:-v1.35.8}"   # ...and is upgraded to this (Lab 6.4)
CALICO_VERSION="${CALICO_VERSION:-v3.32.2}"     # same Calico as kind/README.md
WORKDIR="${WORKDIR:-$MODULE/.work}"             # generated manifests and kubeconfigs (git-ignored)

CTX="kind-$MGMT"
WL_KUBECONFIG="$WORKDIR/$CLUSTER.kubeconfig"
WORKERS="cluster.x-k8s.io/cluster-name=$CLUSTER,topology.cluster.x-k8s.io/deployment-name=md-0"

mk() { kubectl --context "$CTX" "$@"; }               # kubectl against the management cluster
wk() { kubectl --kubeconfig "$WL_KUBECONFIG" "$@"; }  # kubectl against the workload cluster
fail() { echo "❌ FAIL: $*"; return 1; }
usage() { sed -n '2,17p' "$0"; exit 1; }

need_tools() {
  local t
  for t in docker kind kubectl clusterctl; do
    command -v "$t" >/dev/null || { echo "❌ $t is not installed (see 06-cluster-api/README.md, Prerequisites)"; exit 1; }
  done
}

need_mgmt() {
  kind get clusters 2>/dev/null | grep -qx "$MGMT" || { echo "❌ No management cluster '$MGMT'. Run: scripts/capi.sh mgmt-up"; exit 1; }
}

# ── Lab 6.1 ─────────────────────────────────────────────────────────────────────────────────────
mgmt_up() {
  need_tools
  if [ "$(docker info --format '{{.CgroupVersion}}')" != 2 ]; then
    echo "⚠️  Docker reports cgroup v1. Kubernetes 1.35+ nodes won't start on cgroup v1 (kind/README.md, section 1)."
  fi
  if kind get clusters 2>/dev/null | grep -qx "$MGMT"; then
    echo "ℹ️  kind cluster '$MGMT' already exists, reusing it"
  else
    # MGMT_NODE_IMAGE overrides the node image in kind-mgmt.yaml (only needed for testing)
    kind create cluster --name "$MGMT" --config "$MODULE/kind-mgmt.yaml" ${MGMT_NODE_IMAGE:+--image "$MGMT_NODE_IMAGE"}
  fi
  if [ -n "$(mk get providers.clusterctl.cluster.x-k8s.io -A -o name 2>/dev/null)" ]; then
    echo "ℹ️  Cluster API is already installed in '$MGMT'"
  else
    # ClusterClass ("topology") is still behind a feature gate in v1.14. clusterctl reads this
    # variable while it installs the providers, so it has to be set at init time.
    # Pin every provider: without versions, clusterctl installs whatever is newest today
    CLUSTER_TOPOLOGY=true clusterctl init --kubeconfig-context "$CTX" \
      --core "cluster-api:$CAPI_VERSION" \
      --bootstrap "kubeadm:$CAPI_VERSION" \
      --control-plane "kubeadm:$CAPI_VERSION" \
      --infrastructure "docker:$CAPI_VERSION" \
      --wait-providers
  fi
  # clusterctl's inventory: one Provider object per installed provider
  mk get providers.clusterctl.cluster.x-k8s.io -A
  if mk -n capi-system get deploy capi-controller-manager -o jsonpath='{.spec.template.spec.containers[0].args}' | grep -q 'ClusterTopology=false'; then
    echo "❌ Cluster API was installed without CLUSTER_TOPOLOGY=true, so ClusterClass-based clusters will be rejected."
    echo "   Start over: kind delete cluster --name $MGMT && scripts/capi.sh mgmt-up"
    exit 1
  fi
}

# ── Lab 6.2 ─────────────────────────────────────────────────────────────────────────────────────
cluster_up() {
  need_tools; need_mgmt
  mkdir -p "$WORKDIR"
  if mk get cluster "$CLUSTER" &>/dev/null; then
    echo "ℹ️  Cluster '$CLUSTER' already exists"
  else
    clusterctl generate cluster "$CLUSTER" --kubeconfig-context "$CTX" \
      --flavor development \
      --kubernetes-version "$K8S_VERSION" \
      --control-plane-machine-count=1 \
      --worker-machine-count=1 > "$WORKDIR/$CLUSTER.yaml"
    mk apply -f "$WORKDIR/$CLUSTER.yaml"
  fi

  echo "⏳ Waiting for the first control plane node (2-5 minutes)..."
  mk wait --for=condition=ControlPlaneInitialized "cluster/$CLUSTER" --timeout=15m

  # CAPD labels its containers like kind does, so kind can export a kubeconfig that points at
  # 127.0.0.1:<published port>. That address works on Docker Desktop (WSL2) and on Linux.
  kind get kubeconfig --name "$CLUSTER" > "$WL_KUBECONFIG"
  echo "✅ Kubeconfig written to $WL_KUBECONFIG"

  # Nodes stay NotReady until a CNI runs. Calico's manifest puts everything in kube-system, which the
  # cluster's Pod Security admission exempts. Server-side apply: the CRDs are too big for client-side.
  wk apply --server-side -f "https://raw.githubusercontent.com/projectcalico/calico/$CALICO_VERSION/manifests/calico.yaml" >/dev/null
  echo "✅ Calico $CALICO_VERSION applied"

  echo "⏳ Waiting for the cluster to become Available (3-8 minutes)..."
  mk wait --for=condition=Available "cluster/$CLUSTER" --timeout=20m
  wk wait --for=condition=Ready nodes --all --timeout=10m
  clusterctl describe cluster "$CLUSTER" --kubeconfig-context "$CTX"
}

# ── Labs 6.3 and 6.4: change the desired state, Cluster API does the rest ────────────────────────
scale() {
  need_mgmt
  [[ "${1:-}" =~ ^[0-9]+$ ]] || usage
  mk patch "cluster/$CLUSTER" --type=json \
    -p "[{\"op\":\"replace\",\"path\":\"/spec/topology/workers/machineDeployments/0/replicas\",\"value\":$1}]"
}

upgrade() {
  need_mgmt
  mk patch "cluster/$CLUSTER" --type=merge -p "{\"spec\":{\"topology\":{\"version\":\"${1:-$UPGRADE_VERSION}\"}}}"
}

# ── Lab 6.5: a "VM" dies ─────────────────────────────────────────────────────────────────────────
kill_worker() {
  need_mgmt
  local machine node
  machine=$(mk get machines -l "$WORKERS" -o jsonpath='{.items[0].metadata.name}')
  [ -n "$machine" ] || { echo "❌ No worker machines found for $CLUSTER"; exit 1; }
  node=$(mk get machine "$machine" -o jsonpath='{.status.nodeRef.name}')
  [ -n "$node" ] || { echo "❌ Machine $machine has no node yet. Wait until the cluster is Available."; exit 1; }
  mkdir -p "$WORKDIR"
  echo "$machine $node" > "$WORKDIR/killed"
  docker rm -f "$node" >/dev/null
  echo "💥 Deleted the container behind node $node (Machine $machine)."
  echo "   Cluster API wasn't told. Watch it notice: kubectl get machines -w"
}

# ── Checks (verify) ──────────────────────────────────────────────────────────────────────────────
cluster_field() { mk get cluster "$CLUSTER" -o jsonpath="$1" 2>/dev/null || true; }

check_cluster() {
  local avail cpw cpr ww wr total notready
  mk get cluster "$CLUSTER" &>/dev/null || fail "No Cluster '$CLUSTER' in the management cluster. Hint: kubectl get clusters -A" || return
  avail=$(cluster_field '{.status.conditions[?(@.type=="Available")].status}')
  [ "$avail" = True ] || fail "Cluster '$CLUSTER' is not Available (Available=${avail:-unknown}). Hint: clusterctl describe cluster $CLUSTER" || return
  cpw=$(cluster_field '{.status.controlPlane.desiredReplicas}'); cpr=$(cluster_field '{.status.controlPlane.readyReplicas}')
  [ "${cpr:-0}" = "${cpw:-x}" ] || fail "Control plane: ${cpr:-0}/${cpw:-?} machines ready" || return
  ww=$(cluster_field '{.status.workers.desiredReplicas}'); wr=$(cluster_field '{.status.workers.readyReplicas}')
  [ "${wr:-0}" = "${ww:-x}" ] || fail "Workers: ${wr:-0}/${ww:-?} machines ready" || return
  [ -s "$WL_KUBECONFIG" ] || fail "No kubeconfig at $WL_KUBECONFIG. Hint: kind get kubeconfig --name $CLUSTER > $WL_KUBECONFIG" || return
  total=$(wk get nodes --no-headers 2>/dev/null | wc -l || true)
  notready=$(wk get nodes --no-headers 2>/dev/null | awk '$2 != "Ready"' | wc -l || true)
  [ "$total" -eq $((cpw + ww)) ] || fail "Workload cluster has $total nodes, expected $((cpw + ww))" || return
  [ "$notready" -eq 0 ] || fail "$notready node(s) not Ready in the workload cluster. Hint: is the CNI running? kubectl --kubeconfig $WL_KUBECONFIG get pods -n kube-system" || return
  echo "✅ PASS: '$CLUSTER' is Available: $cpr control plane + $wr worker machine(s), $total nodes Ready."
}

check_scale() {
  local want=$1 ww wr nodes
  ww=$(cluster_field '{.status.workers.desiredReplicas}'); wr=$(cluster_field '{.status.workers.readyReplicas}')
  [ "${ww:-}" = "$want" ] || fail "spec asks for ${ww:-?} worker(s), not $want. Hint: kubectl get cluster $CLUSTER -o jsonpath='{.spec.topology.workers}'" || return
  [ "${wr:-0}" = "$want" ] || fail "${wr:-0}/$want worker machines ready. Hint: kubectl get machines" || return
  nodes=$(wk get nodes --no-headers -l '!node-role.kubernetes.io/control-plane' 2>/dev/null | awk '$2 == "Ready"' | wc -l || true)
  [ "$nodes" -eq "$want" ] || fail "$nodes/$want worker nodes Ready in the workload cluster" || return
  echo "✅ PASS: $want worker machine(s) ready, $nodes worker node(s) Ready."
}

check_upgrade() {
  local want=$1 topo cpv wv kubelets
  topo=$(cluster_field '{.spec.topology.version}')
  [ "$topo" = "$want" ] || fail "spec.topology.version is $topo, not $want" || return
  cpv=$(cluster_field '{range .status.controlPlane.versions[*]}{.version}{" "}{end}')
  [ "$cpv" = "$want " ] || fail "Control plane machines run: ${cpv:-?}(rollout still going?). Hint: clusterctl describe cluster $CLUSTER" || return
  wv=$(cluster_field '{range .status.workers.versions[*]}{.version}{" "}{end}')
  [ "$wv" = "$want " ] || fail "Worker machines run: ${wv:-?}(rollout still going?)" || return
  kubelets=$(wk get nodes -o jsonpath='{range .items[*]}{.status.nodeInfo.kubeletVersion}{"\n"}{end}' 2>/dev/null | sort -u | tr '\n' ' ' || true)
  [ "$kubelets" = "$want " ] || fail "Nodes report kubelet versions: ${kubelets:-?}" || return
  check_cluster >/dev/null || fail "All machines are on $want, but the cluster isn't healthy yet: run scripts/capi.sh verify cluster" || return
  echo "✅ PASS: control plane, workers and every kubelet run $want, and the cluster is Available."
}

check_heal() {
  local machine node
  [ -s "$WORKDIR/killed" ] || fail "Nothing to check: run scripts/capi.sh kill-worker first" || return
  read -r machine node < "$WORKDIR/killed"
  if mk get machine "$machine" &>/dev/null; then
    fail "Machine $machine still exists (MachineHealthCheck waits 5 minutes before it remediates). Hint: kubectl get machines -w" || return
  fi
  if wk get node "$node" &>/dev/null; then
    fail "Node $node is still registered in the workload cluster" || return
  fi
  check_cluster >/dev/null || fail "The dead machine is gone, but its replacement isn't Ready yet. Hint: kubectl get machines" || return
  echo "✅ PASS: Machine $machine was remediated and replaced; the cluster is back to full strength."
}

verify() {
  need_mgmt
  case "${1:-}" in
    cluster) check_cluster ;;
    scale)   check_scale "${2:?usage: verify scale <n>}" ;;
    upgrade) check_upgrade "${2:-$UPGRADE_VERSION}" ;;
    heal)    check_heal ;;
    *)       usage ;;
  esac
}

status() {
  need_mgmt
  clusterctl describe cluster "$CLUSTER" --kubeconfig-context "$CTX" || true
  echo; mk get machines -o wide
  if [ -s "$WL_KUBECONFIG" ]; then echo; wk get nodes -o wide || true; fi
}

# ── Clean up ─────────────────────────────────────────────────────────────────────────────────────
down() {
  if kind get clusters 2>/dev/null | grep -qx "$MGMT"; then
    # Delete the Cluster object, never the YAML you applied: the Cluster's finalizers make the
    # controllers tear down machines and the load balancer in the right order first.
    if mk get cluster "$CLUSTER" &>/dev/null; then
      mk delete cluster "$CLUSTER" --timeout=10m
    fi
    kind delete cluster --name "$MGMT"
  fi
  rm -rf "$WORKDIR"
}

# ── Self-test ────────────────────────────────────────────────────────────────────────────────────
# Kubernetes is eventually consistent, so re-check until the expected state arrives (or time runs out).
expect() {  # expect <minutes> <check> [args]
  local minutes=$1 out=""; shift
  for _ in $(seq 1 $((minutes * 6))); do
    if out=$(verify "$@" 2>&1); then echo "   │ $out"; return; fi
    sleep 10
  done
  echo "❌ '$*' never passed. Last output:"; echo "$out"; status || true; exit 1
}

selftest() {
  echo "▶ 1/7 management cluster";         mgmt_up
  echo "▶ 2/7 workload cluster";           cluster_up;                    expect 10 cluster
  echo "▶ 3/7 scale workers 1 → 2";        scale 2;                       expect 15 scale 2
  echo "▶ 4/7 scale workers 2 → 1";        scale 1;                       expect 10 scale 1
  echo "▶ 5/7 upgrade to $UPGRADE_VERSION"; upgrade "$UPGRADE_VERSION";    expect 25 upgrade "$UPGRADE_VERSION"
  echo "▶ 6/7 kill a worker";              kill_worker;                   expect 20 heal
  echo "▶ 7/7 delete everything";          down
  echo "✅ Module 06 self-test passed"
}

[ $# -ge 1 ] || usage
cmd=$1; shift
case "$cmd" in
  mgmt-up)     mgmt_up ;;
  cluster-up)  cluster_up ;;
  scale)       scale "$@" ;;
  upgrade)     upgrade "$@" ;;
  kill-worker) kill_worker ;;
  verify)      verify "$@" ;;
  status)      status ;;
  down)        down ;;
  test)        selftest ;;
  *)           usage ;;
esac
