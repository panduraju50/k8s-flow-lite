# Terraform Module — k8s-flow-lite

Declarative deployment of the `k8s-flow-lite` DaemonSet, its read-only RBAC, and
ServiceAccount via the [`hashicorp/kubernetes`](https://registry.terraform.io/providers/hashicorp/kubernetes/latest)
provider. Deploys the exact same least-privilege posture documented in the root
[`README.md`](../../README.md) — narrow `NET_RAW`/`NET_ADMIN` capabilities, a
read-only root filesystem, and `list/watch`-only cluster access.

## Usage

```bash
cd deploy/terraform

# Provider auth is inherited from your kubeconfig / cluster context.
export KUBE_CONFIG_PATH=~/.kube/config

cp example.tfvars terraform.tfvars   # then edit to taste

terraform init
terraform plan  -var-file=terraform.tfvars
terraform apply -var-file=terraform.tfvars
```

> Configure the `kubernetes` provider however your platform standard dictates —
> static kubeconfig, EKS `aws eks get-token`, or a `data.aws_eks_cluster` block.
> This module intentionally does **not** pin a provider auth method so it drops
> cleanly into an existing GitOps / Terragrunt stack.

## Inputs

| Name | Type | Default | Description |
| :--- | :--- | :--- | :--- |
| `namespace` | `string` | `observability` | Target namespace. |
| `create_namespace` | `bool` | `false` | Create the namespace as part of this module. |
| `image` | `string` | `ghcr.io/panduraju50/k8s-flow-lite:v0.1.0` | Agent container image. |
| `image_pull_policy` | `string` | `IfNotPresent` | Container image pull policy. |
| `capture_interface` | `string` | `any` | Capture interface (`any`, `cali+`, `eth0`, …). |
| `bpf_filter` | `string` | `tcp or udp` | Classic-BPF kernel prefilter expression. |
| `max_flows` | `number` | `131072` | Hard cap on the LRU flow table. |
| `metrics_port` | `number` | `9099` | Prometheus `/metrics` + `/healthz` port. |
| `json_log` | `bool` | `false` | Emit per-flow JSON to stdout for SIEM/audit. |
| `resources` | `object` | 50m/64Mi → 300m/256Mi | Container requests/limits. |
| `labels` | `map(string)` | `{}` | Extra labels on all managed resources. |

## Outputs

| Name | Description |
| :--- | :--- |
| `daemonset_name` | Name of the deployed DaemonSet. |
| `namespace` | Namespace the agent runs in. |
| `service_account` | ServiceAccount bound to the read-only ClusterRole. |
| `metrics_endpoint` | Host-network metrics endpoint per node. |

## Managed resources

- `kubernetes_namespace_v1` (optional)
- `kubernetes_service_account_v1`
- `kubernetes_cluster_role_v1` — `list/watch` on pods, endpoints, services
- `kubernetes_cluster_role_binding_v1`
- `kubernetes_daemonset_v1` — `hostNetwork`, `system-node-critical`, tolerates all taints
