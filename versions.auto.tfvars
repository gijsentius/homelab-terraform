# Versions shared by every site. Committed (unlike <site>.tfvars) so Renovate
# can bump them; tofu loads *.auto.tfvars automatically for every site.
# Don't set these in <site>.tfvars: scripts/tofu.sh refuses, since -var-file
# would silently win over this file.
#
# Talos and Kubernetes: merging a bump changes nothing on the nodes by itself.
# Upgrade with scripts/talos-upgrade.sh, then run tofu apply.

# renovate: datasource=github-releases depName=siderolabs/talos
talos_version = "v1.14.4"

# Must be in Talos' supported range for talos_version (see its release notes).
# renovate: datasource=github-releases depName=kubernetes/kubernetes
kubernetes_version = "v1.37.1"

# Only used to bootstrap a new cluster; Argo CD then manages itself from
# homelab-apps infrastructure/argocd/Chart.yaml. Keep the two equal.
# renovate: datasource=helm depName=argo-cd registryUrl=https://argoproj.github.io/argo-helm
argocd_chart_version = "10.10.5"
