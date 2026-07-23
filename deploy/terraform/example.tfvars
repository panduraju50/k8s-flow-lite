# Example configuration — copy to terraform.tfvars and adjust.

namespace        = "observability"
create_namespace = true

image = "ghcr.io/panduraju50/k8s-flow-lite:v0.1.0"

# Scope capture to Calico workload interfaces and prefilter at the kernel ring.
capture_interface = "cali+"
bpf_filter        = "tcp or udp"
max_flows         = 131072

# Enable structured per-flow JSON for SIEM / DevSecOps audit ingestion.
json_log = true

resources = {
  requests = { cpu = "50m", memory = "64Mi" }
  limits   = { cpu = "300m", memory = "256Mi" }
}
