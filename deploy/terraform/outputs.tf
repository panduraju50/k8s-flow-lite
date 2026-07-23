output "daemonset_name" {
  description = "Name of the deployed DaemonSet."
  value       = kubernetes_daemon_set_v1.this.metadata[0].name
}

output "namespace" {
  description = "Namespace the agent is deployed into."
  value       = var.namespace
}

output "service_account" {
  description = "ServiceAccount bound to the read-only ClusterRole."
  value       = kubernetes_service_account_v1.this.metadata[0].name
}

output "metrics_endpoint" {
  description = "Port serving Prometheus /metrics and /healthz on each node's host network."
  value       = "0.0.0.0:${var.metrics_port}/metrics"
}
