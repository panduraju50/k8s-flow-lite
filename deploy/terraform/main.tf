locals {
  name = "k8s-flow-lite"

  common_labels = merge({
    "app.kubernetes.io/name"       = local.name
    "app.kubernetes.io/component"  = "flow-analyzer"
    "app.kubernetes.io/managed-by" = "terraform"
  }, var.labels)
}

resource "kubernetes_namespace_v1" "this" {
  count = var.create_namespace ? 1 : 0

  metadata {
    name   = var.namespace
    labels = local.common_labels
  }
}

resource "kubernetes_service_account_v1" "this" {
  metadata {
    name      = local.name
    namespace = var.namespace
    labels    = local.common_labels
  }

  depends_on = [kubernetes_namespace_v1.this]
}

# Read-only access: the agent watches pod/endpoint identity to attribute flows.
# It can never mutate cluster state — compromise yields visibility, not control.
resource "kubernetes_cluster_role_v1" "reader" {
  metadata {
    name   = "${local.name}-reader"
    labels = local.common_labels
  }

  rule {
    api_groups = [""]
    resources  = ["pods", "endpoints", "services"]
    verbs      = ["get", "list", "watch"]
  }
}

resource "kubernetes_cluster_role_binding_v1" "reader" {
  metadata {
    name   = "${local.name}-reader"
    labels = local.common_labels
  }

  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = kubernetes_cluster_role_v1.reader.metadata[0].name
  }

  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account_v1.this.metadata[0].name
    namespace = var.namespace
  }
}

resource "kubernetes_daemon_set_v1" "this" {
  metadata {
    name      = local.name
    namespace = var.namespace
    labels    = local.common_labels
  }

  spec {
    selector {
      match_labels = {
        "app.kubernetes.io/name" = local.name
      }
    }

    strategy {
      type = "RollingUpdate"
    }

    template {
      metadata {
        labels = local.common_labels
        annotations = {
          "prometheus.io/scrape" = "true"
          "prometheus.io/port"   = tostring(var.metrics_port)
        }
      }

      spec {
        service_account_name             = kubernetes_service_account_v1.this.metadata[0].name
        host_network                     = true
        dns_policy                       = "ClusterFirstWithHostNet"
        priority_class_name              = "system-node-critical"
        termination_grace_period_seconds = 10

        # Observe every node, including tainted / control-plane nodes.
        toleration {
          operator = "Exists"
        }

        container {
          name              = local.name
          image             = var.image
          image_pull_policy = var.image_pull_policy

          args = concat([
            "--interface=${var.capture_interface}",
            "--bpf-filter=${var.bpf_filter}",
            "--max-flows=${var.max_flows}",
            "--metrics-addr=:${var.metrics_port}",
          ], var.json_log ? ["--json-log"] : [])

          env {
            name = "NODE_NAME"
            value_from {
              field_ref {
                field_path = "spec.nodeName"
              }
            }
          }

          port {
            name           = "metrics"
            container_port = var.metrics_port
            protocol       = "TCP"
          }

          # Narrow, explicit capabilities — packet capture only, never `privileged`.
          security_context {
            allow_privilege_escalation = false
            read_only_root_filesystem  = true
            run_as_non_root            = false # AF_PACKET requires the caps below

            capabilities {
              drop = ["ALL"]
              add  = ["NET_RAW", "NET_ADMIN"]
            }
          }

          resources {
            requests = {
              cpu    = var.resources.requests.cpu
              memory = var.resources.requests.memory
            }
            limits = {
              cpu    = var.resources.limits.cpu
              memory = var.resources.limits.memory
            }
          }

          liveness_probe {
            http_get {
              path = "/healthz"
              port = var.metrics_port
            }
            initial_delay_seconds = 5
            period_seconds        = 15
          }
        }
      }
    }
  }
}
