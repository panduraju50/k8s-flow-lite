variable "namespace" {
  description = "Namespace to deploy the k8s-flow-lite DaemonSet into."
  type        = string
  default     = "observability"
}

variable "create_namespace" {
  description = "Whether to create the target namespace."
  type        = bool
  default     = false
}

variable "image" {
  description = "Fully qualified container image for k8s-flow-lite."
  type        = string
  default     = "ghcr.io/panduraju50/k8s-flow-lite:v0.1.0"
}

variable "image_pull_policy" {
  description = "Image pull policy for the agent container."
  type        = string
  default     = "IfNotPresent"
}

variable "capture_interface" {
  description = "Interface to capture on. 'any' spans all node interfaces; use 'cali+' to scope to Calico veths."
  type        = string
  default     = "any"
}

variable "bpf_filter" {
  description = "Classic BPF expression pushed to the kernel ring to prefilter traffic before it hits userspace."
  type        = string
  default     = "tcp or udp"
}

variable "max_flows" {
  description = "Hard cap on the LRU flow table. Bounds memory under adversarial (scan/flood) traffic."
  type        = number
  default     = 131072
}

variable "metrics_port" {
  description = "Port for the Prometheus /metrics and /healthz endpoints."
  type        = number
  default     = 9099
}

variable "json_log" {
  description = "Emit per-flow structured JSON to stdout for SIEM / DevSecOps audit ingestion."
  type        = bool
  default     = false
}

variable "resources" {
  description = "Container resource requests and limits."
  type = object({
    requests = object({
      cpu    = string
      memory = string
    })
    limits = object({
      cpu    = string
      memory = string
    })
  })
  default = {
    requests = { cpu = "50m", memory = "64Mi" }
    limits   = { cpu = "300m", memory = "256Mi" }
  }
}

variable "labels" {
  description = "Additional labels applied to all managed resources."
  type        = map(string)
  default     = {}
}
