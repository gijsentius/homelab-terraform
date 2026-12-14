#!/usr/bin/env bash
# Upgrade one site's nodes to the Talos and Kubernetes versions in
# versions.auto.tfvars. Changing those versions (by hand or a Renovate PR)
# doesn't touch running nodes; this does. Afterwards run
# './scripts/tofu.sh apply' so the stored machine configs match.
#
# Usage: [SITE=<site>] ./scripts/talos-upgrade.sh [--dry-run] [--yes] [--talos-only|--k8s-only]
#   --dry-run     show what would be upgraded, change nothing
#   --yes         don't ask for confirmation
#   --talos-only  skip the Kubernetes upgrade; --k8s-only skips Talos
#
# Order: workers one at a time, then control plane nodes one at a time; each
# must be back Ready and the cluster healthy before the next. Talos cordons
# and drains a node itself before rebooting it. Then Kubernetes, with
# 'talosctl upgrade-k8s' (control plane components, then kubelets).
# With a single control plane node the Kubernetes API is down while it reboots.
#
# Needs talosctl (same minor version as the target, or newer) and kubectl.
# Uses this site's talosconfig/kubeconfig files written by tofu apply.
set -euo pipefail

cd "$(dirname "$0")/.."

SITE="${SITE:-site-a}"
dry_run=false yes=false do_talos=true do_k8s=true
for arg in "$@"; do
  case "$arg" in
    --dry-run) dry_run=true ;;
    --yes) yes=true ;;
    --talos-only) do_k8s=false ;;
    --k8s-only) do_talos=false ;;
    *) echo "unknown argument: $arg" >&2; exit 2 ;;
  esac
done

suffix=""; [[ "$SITE" == "site-a" ]] || suffix="-$SITE"
export TALOSCONFIG="$PWD/talosconfig$suffix" KUBECONFIG="$PWD/kubeconfig$suffix"
for f in "$TALOSCONFIG" "$KUBECONFIG"; do
  [[ -f "$f" ]] || { echo "missing $f: run SITE=$SITE ./scripts/tofu.sh apply first" >&2; exit 1; }
done

# key = "value" from a tfvars file, or empty.
tfvar() { sed -nE "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*\"([^\"]*)\".*/\1/p" "$2" 2>/dev/null | tail -1; }

talos_version=$(tfvar talos_version versions.auto.tfvars)
k8s_version=$(tfvar kubernetes_version versions.auto.tfvars)
schematic=$(tfvar talos_schematic_id "$SITE.tfvars")
# Not set for the site: the variable's default in variables.tf.
[[ -n "$schematic" ]] || schematic=$(awk '/variable "talos_schematic_id"/,/^}/' variables.tf | sed -nE 's/^[[:space:]]*default[[:space:]]*=[[:space:]]*"([^"]*)".*/\1/p')
[[ -n "$talos_version" && -n "$k8s_version" && -n "$schematic" ]] \
  || { echo "couldn't read talos_version, kubernetes_version or talos_schematic_id" >&2; exit 1; }
# Same image as the install patch in main.tf, so the schematic's extensions stay.
image="factory.talos.dev/metal-installer/$schematic:$talos_version"

minor() { sed -E 's/^v?([0-9]+)\.([0-9]+).*/\1.\2/' <<<"$1"; }
client=$(talosctl version --client --short 2>/dev/null | sed -nE 's/.*(v[0-9]+\.[0-9]+\.[0-9]+).*/\1/p' | head -1)
if [[ -n "$client" && $(printf '%s\n%s\n' "$(minor "$client")" "$(minor "$talos_version")" | sort -V | head -1) != "$(minor "$talos_version")" ]]; then
  echo "talosctl $client is older than the target $talos_version; upgrade talosctl first." >&2
  exit 1
fi

# name ip role, workers first.
nodes=$(kubectl get nodes -o json | python3 -c '
import json,sys
rows=[]
for n in json.load(sys.stdin)["items"]:
    ip=next(a["address"] for a in n["status"]["addresses"] if a["type"]=="InternalIP")
    cp="node-role.kubernetes.io/control-plane" in n["metadata"]["labels"]
    rows.append((cp, n["metadata"]["name"], ip))
for cp,name,ip in sorted(rows):
    print(name, ip, "control-plane" if cp else "worker")')
first_cp=$(awk '$3=="control-plane"{print $2; exit}' <<<"$nodes")

node_version() { talosctl -n "$1" version 2>/dev/null | awk '/Server:/{s=1} s && /Tag:/{print $2; exit}'; }

echo "Site $SITE: target Talos $talos_version, Kubernetes $k8s_version"
echo "Installer image: $image"
todo=()
while read -r name ip role; do
  current=$(node_version "$ip")
  if [[ "$current" == "$talos_version" ]]; then state="up to date"; else state="upgrade from ${current:-unknown}"; todo+=("$name $ip"); fi
  printf '  %-10s %-16s %-14s %s\n' "$name" "$ip" "$role" "$state"
done <<<"$nodes"
current_k8s=$(kubectl version -o json | python3 -c 'import json,sys; print(json.load(sys.stdin)["serverVersion"]["gitVersion"])')
echo "  Kubernetes: $current_k8s -> $k8s_version"

$do_talos || todo=()
k8s_needed=false; $do_k8s && [[ "$current_k8s" != "$k8s_version" ]] && k8s_needed=true
if [[ ${#todo[@]} -eq 0 ]] && ! $k8s_needed; then echo "Nothing to do."; exit 0; fi
$dry_run && { echo "Dry run: nothing changed."; exit 0; }
if ! $yes; then
  read -r -p "Proceed? [y/N] " answer
  [[ "$answer" == [yY]* ]] || { echo "Aborted."; exit 1; }
fi

for entry in "${todo[@]}"; do
  read -r name ip <<<"$entry"
  echo; echo "== $name ($ip): Talos -> $talos_version"
  talosctl -n "$ip" upgrade --image "$image" --wait --timeout 20m
  [[ "$(node_version "$ip")" == "$talos_version" ]] \
    || { echo "$name doesn't report $talos_version after the upgrade; stopping." >&2; exit 1; }
  kubectl wait --for=condition=Ready "node/$name" --timeout=15m
  talosctl -n "$first_cp" health --wait-timeout 15m
done

if $k8s_needed; then
  echo; echo "== Kubernetes -> $k8s_version"
  talosctl -n "$first_cp" upgrade-k8s --to "$k8s_version"
fi

echo; echo "Done. Now run: SITE=$SITE ./scripts/tofu.sh apply"
