# k8s-flow-lite

> A lightweight, single-binary network traffic analyzer for Kubernetes — pod-to-pod flow mapping and packet capture **without** an eBPF toolchain, a sidecar mesh, or a control plane to babysit.

<p align="left">
  <img src="https://img.shields.io/badge/Kubernetes-1.24%2B-326CE5?style=flat-square&logo=kubernetes&logoColor=white" alt="Kubernetes 1.24+" />
  <img src="https://img.shields.io/badge/CNI-Project%20Calico-FF6D00?style=flat-square&logo=projectcalico&logoColor=white" alt="Calico" />
  <img src="https://img.shields.io/badge/Go-1.22%2B-00ADD8?style=flat-square&logo=go&logoColor=white" alt="Go 1.22+" />
  <img src="https://img.shields.io/badge/deploy-DaemonSet-blue?style=flat-square" alt="DaemonSet" />
  <img src="https://img.shields.io/badge/license-Apache--2.0-lightgrey?style=flat-square" alt="License" />
</p>

`k8s-flow-lite` is a userspace flow analyzer that runs as a node-local DaemonSet, captures traffic straight off the host `AF_PACKET` socket, correlates every flow back to its **source and destination pod** using the Kubernetes API, and exports clean per-flow metrics for Prometheus. It is built for the moments when you need *observability into east-west traffic right now* and you don't have — or don't want — a service mesh, a kernel eBPF pipeline, or a vendor agent to get it.

> **Positioning:** This is a portfolio/experimental project. It is deliberately scoped to be small, auditable, and easy to reason about. Read the [Design Trade-offs](#-why-i-built-this--what-i-learned) section — the *what I chose not to do* is as important as the features.

---

## Table of Contents

- [Problem Statement](#-problem-statement)
- [Architectural Design](#-architectural-design)
- [Metrics Output](#-metrics-output)
- [Installation](#-installation)
- [Usage & CLI Flags](#-usage--cli-flags)
- [Kubernetes DaemonSet Deployment](#-kubernetes-daemonset-deployment)
- [Integrating with Project Calico Network Policies](#-integrating-with-project-calico-network-policies)
- [Security Considerations](#-security-considerations-cks-perspective)
- [Why I Built This & What I Learned](#-why-i-built-this--what-i-learned)
- [Roadmap](#-roadmap)
- [License](#-license)

---

## 🎯 Problem Statement

When an SRE gets paged at 03:00 because "Service A can't reach Service B," the question is almost always the same: **is traffic actually flowing between these two pods, and if not, who is dropping it?**

The industry's default answers to that question are surprisingly heavy:

| Approach | What it costs you |
| :--- | :--- |
| **Service mesh (Istio/Linkerd)** | A sidecar (or ambient ztunnel) on every workload, mTLS cert rotation, a control plane to run 24/7, and 50–150MB of memory *per pod*. Enormous value for traffic management and zero-trust — but massive overkill if all you need is *"did the packet arrive?"* |
| **eBPF observability suites (Hubble/Cilium, Pixie, etc.)** | A hard dependency on kernel version, `BTF`/`CO-RE` availability, and a privileged agent loading programs into the kernel. Brilliant tools — but they assume you can meet the kernel bar on *every* node, including the ancient managed/edge nodes you don't control. |
| **`kubectl exec` + `tcpdump` per pod** | Manual, non-persistent, doesn't correlate to pod identity, and requires a shell in a container that increasingly ships as `distroless` with no shell at all. |
| **Full APM agents** | Language-specific instrumentation, licensing, and a data pipeline you now own. |

`k8s-flow-lite` targets the gap underneath all of these:

- **No eBPF, no kernel gymnastics.** Capture uses the portable `AF_PACKET` interface (via `gopacket`), which works on effectively any Linux kernel a modern cluster runs. No `BTF`, no CO-RE, no `bpf()` syscalls to audit.
- **No sidecars, no mesh control plane.** One DaemonSet pod per node. Nothing is injected into your workloads. Removing it is `kubectl delete -f`.
- **Pod identity, not just IPs.** Raw packet tools give you `10.0.3.14 → 10.0.7.9`. This tool resolves both ends to `namespace/pod` and `workload` via the API server, so the output speaks the language your on-call actually thinks in.
- **Small, static, auditable blast radius.** A single Go binary in a `scratch`/`distroless` image. You can read the entire capture path in an afternoon and reason precisely about what capabilities it needs (`CAP_NET_RAW` + `CAP_NET_ADMIN`, nothing more).

**The thesis:** for *flow-level troubleshooting and DevSecOps auditing*, you do not need to load code into the kernel or wrap every workload in a proxy. You need to see the flows, attribute them to pods, and export the numbers. That is all this does — and it tries to do it well.

---

## 🏗️ Architectural Design

`k8s-flow-lite` runs as a privileged-but-narrow DaemonSet. Each instance only ever concerns itself with the traffic on **its own node**, which keeps the design horizontally scalable by construction — there is no aggregation tier that becomes a bottleneck.

```
┌──────────────────────────────── Node ─────────────────────────────────┐
│                                                                        │
│   Host network namespace                                               │
│   ┌──────────────┐   AF_PACKET (RX ring)   ┌──────────────────────┐    │
│   │  eth0 / cali* │ ──────────────────────▶ │  Capture Engine      │    │
│   │  (host + veth │   BPF prefilter         │  (gopacket / pcap)   │    │
│   │   endpoints)  │                         └──────────┬───────────┘    │
│   └──────────────┘                                     │ raw packets    │
│                                                        ▼                │
│                                          ┌──────────────────────────┐   │
│                                          │  Decode + Flow Assembler  │   │
│                                          │  5-tuple → flow key       │   │
│                                          │  bounded LRU flow table   │   │
│                                          └──────────┬───────────────┘   │
│                                                     │ flow key (src/dst IP)│
│                                                     ▼                    │
│   ┌──────────────────────┐   watch Pods/Endpoints  ┌──────────────────┐ │
│   │  Kubernetes API      │ ◀──────────────────────  │  IP → Pod Mapper │ │
│   │  (node-scoped watch) │   informer cache         │  (local cache)   │ │
│   └──────────────────────┘                          └──────────┬───────┘ │
│                                                                │ enriched │
│                                                                ▼          │
│                                                   ┌──────────────────────┐│
│                                                   │  Metrics Exporter    ││
│                                                   │  /metrics (Prom)     ││
│                                                   │  + optional JSON log ││
│                                                   └──────────┬───────────┘│
└──────────────────────────────────────────────────────────────┼──────────┘
                                                                 ▼
                                                       Prometheus / Grafana
                                                       Loki / SIEM (audit)
```

### Components

1. **Capture Engine** — Opens an `AF_PACKET` socket on the configured interface(s). A kernel-level **BPF prefilter** (classic cBPF, *not* eBPF — the same expression language `tcpdump` uses) is pushed down so the kernel discards uninteresting traffic before it ever crosses into userspace. This is the single most important performance lever: you filter at the ring, not in Go.

2. **Flow Assembler** — Decodes L3/L4 headers and folds packets into a canonical 5-tuple flow key `(proto, src_ip, src_port, dst_ip, dst_port)`. Flow state lives in a **bounded LRU table** with a hard cap on cardinality (`--max-flows`) so a scan or SYN flood can never OOM the agent. Idle flows are evicted on a timer.

3. **IP → Pod Mapper** — A Kubernetes **informer** maintains a node-scoped, in-memory index of `PodIP → {namespace, pod, workload, labels}`. Lookups are O(1) against the local cache; the agent never hits the API server on the hot path. The watch is filtered to the local node where possible to keep the cache small and the API load negligible.

4. **Metrics Exporter** — Enriched flows are aggregated into Prometheus counters/gauges and served on `/metrics`. Optionally, per-flow records are emitted as structured JSON to stdout for shipping into Loki / a SIEM for **DevSecOps audit trails** (who talked to whom, when, over what port).

### Design principles

- **Node-local, shared-nothing.** No leader election, no cross-node coordination, no central collector to scale or secure. Scaling the cluster scales the tooling for free.
- **Bounded everything.** Every buffer, queue, and table has an explicit ceiling. An observability tool must never be the thing that takes down the node it's observing.
- **Fail open, degrade loud.** If the API watch drops, capture keeps running and flows fall back to raw-IP labels; the degradation is surfaced as a metric, never a silent gap.

---

## 📈 Metrics Output

All metrics are exposed at `:9099/metrics` (configurable) in Prometheus text format.

| Metric | Type | Labels | Meaning |
| :--- | :--- | :--- | :--- |
| `flowlite_flows_total` | counter | `src_ns, src_pod, dst_ns, dst_pod, proto, dst_port, verdict` | Observed flows, attributed to pod identity |
| `flowlite_bytes_total` | counter | `src_ns, src_pod, dst_ns, dst_pod, direction` | Bytes per flow direction |
| `flowlite_active_flows` | gauge | `node` | Current entries in the flow table |
| `flowlite_flow_table_evictions_total` | counter | `reason` | LRU / idle evictions (capacity-pressure signal) |
| `flowlite_unmapped_flows_total` | counter | `reason` | Flows that could not be resolved to a pod (cache miss / external IP) |
| `flowlite_capture_drops_total` | counter | `iface` | Packets dropped by the kernel ring (backpressure signal) |
| `flowlite_api_watch_state` | gauge | `resource` | 1 = healthy informer, 0 = disconnected |

> `flowlite_capture_drops_total` and `flowlite_flow_table_evictions_total` are your **saturation SLIs** for the tool itself — alert on them so the observer stays honest.

---

## 📦 Installation

### Build from source

```bash
git clone https://github.com/panduraju50/k8s-flow-lite.git
cd k8s-flow-lite
make build            # produces ./bin/k8s-flow-lite (static, CGO-free where possible)
```

### Container image

```bash
make image IMG=ghcr.io/panduraju50/k8s-flow-lite:v0.1.0
make push IMG=ghcr.io/panduraju50/k8s-flow-lite:v0.1.0
```

---

## 🖥️ Usage & CLI Flags

```
k8s-flow-lite [flags]
```

| Flag | Default | Description |
| :--- | :--- | :--- |
| `--interface`, `-i` | `any` | Capture interface. `any` captures across all node interfaces; set explicitly (e.g. `cali+`) to scope to Calico veths. |
| `--bpf-filter` | `""` | Classic BPF expression pushed to the kernel ring (e.g. `"tcp and not port 22"`). Your first line of defense against overhead. |
| `--metrics-addr` | `:9099` | Listen address for the Prometheus `/metrics` endpoint. |
| `--max-flows` | `65536` | Hard cap on the LRU flow table. Bounds memory; excess triggers eviction, counted in metrics. |
| `--flow-idle-timeout` | `120s` | Idle duration after which a flow is evicted and finalized. |
| `--sample-rate` | `1` | 1 = capture every packet; `N` = 1-in-N sampling for very high-throughput nodes. |
| `--snaplen` | `256` | Bytes captured per packet. Headers only by default — we never need payloads for flow mapping. |
| `--enrich` | `true` | Enable Kubernetes API pod enrichment. Set `false` to run as a pure raw-flow exporter. |
| `--node-name` | `$NODE_NAME` | Node to scope the pod watch to (usually injected via the downward API). |
| `--json-log` | `false` | Emit per-flow structured JSON to stdout for SIEM/audit ingestion. |
| `--log-level` | `info` | `debug`, `info`, `warn`, `error`. |
| `--version` | — | Print version and exit. |

### Examples

```bash
# Troubleshoot: watch TCP flows to a specific service port, header-only capture
k8s-flow-lite -i any --bpf-filter "tcp and port 8080" --snaplen 128

# Audit mode: full pod-attributed flow log to stdout for the SIEM, sampled 1:4
k8s-flow-lite --json-log --sample-rate 4 --bpf-filter "not port 22"

# Scope capture to Calico workload interfaces only
k8s-flow-lite -i "cali+" --bpf-filter "tcp or udp"
```

---

## ☸️ Kubernetes DaemonSet Deployment

The agent runs on `hostNetwork` (to see real node traffic) with a **minimal, explicit capability set** — no blanket `privileged: true`.

```yaml
apiVersion: apps/v1
kind: DaemonSet
metadata:
  name: k8s-flow-lite
  namespace: observability
  labels:
    app.kubernetes.io/name: k8s-flow-lite
spec:
  selector:
    matchLabels:
      app.kubernetes.io/name: k8s-flow-lite
  updateStrategy:
    type: RollingUpdate
  template:
    metadata:
      labels:
        app.kubernetes.io/name: k8s-flow-lite
      annotations:
        prometheus.io/scrape: "true"
        prometheus.io/port: "9099"
    spec:
      serviceAccountName: k8s-flow-lite
      hostNetwork: true                # see the node's real traffic
      dnsPolicy: ClusterFirstWithHostNet
      priorityClassName: system-node-critical
      tolerations:
        - operator: Exists             # observe every node, including tainted/control-plane
      containers:
        - name: k8s-flow-lite
          image: ghcr.io/panduraju50/k8s-flow-lite:v0.1.0
          args:
            - "--interface=any"
            - "--bpf-filter=tcp or udp"
            - "--max-flows=131072"
            - "--metrics-addr=:9099"
          env:
            - name: NODE_NAME
              valueFrom:
                fieldRef:
                  fieldPath: spec.nodeName
          ports:
            - name: metrics
              containerPort: 9099
              protocol: TCP
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            runAsNonRoot: false        # AF_PACKET needs the caps below
            capabilities:
              drop: ["ALL"]
              add: ["NET_RAW", "NET_ADMIN"]   # packet capture only — nothing else
          resources:
            requests:
              cpu: 50m
              memory: 64Mi
            limits:
              cpu: 300m
              memory: 256Mi
          livenessProbe:
            httpGet:
              path: /healthz
              port: 9099
            initialDelaySeconds: 5
            periodSeconds: 15
      terminationGracePeriodSeconds: 10
```

### RBAC (least privilege)

The agent only needs to **read** pods and endpoints — never write:

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: k8s-flow-lite
  namespace: observability
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: k8s-flow-lite-reader
rules:
  - apiGroups: [""]
    resources: ["pods", "endpoints", "services"]
    verbs: ["get", "list", "watch"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: k8s-flow-lite-reader
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: k8s-flow-lite-reader
subjects:
  - kind: ServiceAccount
    name: k8s-flow-lite
    namespace: observability
```

---

### Deploy with Terraform

For teams that manage cluster add-ons as code, a ready-to-use module lives in
[`deploy/terraform`](./deploy/terraform). It provisions the DaemonSet, the
read-only RBAC, and the ServiceAccount with the same least-privilege posture as
the manifests above — capabilities scoped to `NET_RAW`/`NET_ADMIN`, read-only
root filesystem, and `list/watch`-only cluster access.

```bash
cd deploy/terraform
cp example.tfvars terraform.tfvars     # edit interface, BPF filter, resources

terraform init
terraform apply -var-file=terraform.tfvars
```

```hcl
# Or consume it as a module from your platform stack:
module "k8s_flow_lite" {
  source            = "github.com/panduraju50/k8s-flow-lite//deploy/terraform"
  namespace         = "observability"
  create_namespace  = true
  capture_interface = "cali+"          # scope to Calico veths
  bpf_filter        = "tcp or udp"
  json_log          = true             # ship per-flow JSON to the SIEM
}
```

See the module's [README](./deploy/terraform/README.md) for the full input/output
reference. This keeps `k8s-flow-lite` first-class in a GitOps / Terragrunt
workflow instead of a one-off `kubectl apply`.

---

## 🛡️ Integrating with Project Calico Network Policies

This is where `k8s-flow-lite` earns its keep for a DevSecOps team. Calico enforces `GlobalNetworkPolicy` / `NetworkPolicy` at the node, but a policy you *wrote* and traffic that is *actually flowing* are two different things. `k8s-flow-lite` gives you the empirical view to close that loop.

### 1. Author policy from observed reality, not guesswork

Run the agent in `--json-log` mode across the cluster for a baseline window. Because every flow is attributed to `src` and `dst` pod identity, you can derive **exactly which pod-to-pod paths are in use** and generate least-privilege Calico policy from that ground truth — instead of shipping an over-broad `allow` and hoping.

```bash
# Extract the real dependency graph for the 'payments' namespace over a window
kubectl logs -n observability -l app.kubernetes.io/name=k8s-flow-lite \
  | jq -r 'select(.dst_ns=="payments") | "\(.src_ns)/\(.src_workload) -> \(.dst_workload):\(.dst_port)"' \
  | sort -u
```

That deduplicated list is your allow-list. Turn it into policy:

```yaml
apiVersion: projectcalico.org/v3
kind: NetworkPolicy
metadata:
  name: payments-api-allow
  namespace: payments
spec:
  selector: app == 'payments-api'
  types: [Ingress]
  ingress:
    - action: Allow
      protocol: TCP
      source:
        selector: app == 'checkout'   # observed by k8s-flow-lite as a real caller
      destination:
        ports: [8080]
```

### 2. Verify enforcement — catch the drops Calico is (or isn't) making

The critical operational question after applying a `default-deny` posture is: *"Did I just break something?"* Because the agent sees traffic on the wire independently of the CNI's decision, a flow that appears in capture but never completes a handshake is a strong signal of a **policy drop**.

Pair it with Calico's own denied-packet visibility for a cross-check:

```yaml
apiVersion: projectcalico.org/v3
kind: GlobalNetworkPolicy
metadata:
  name: default-deny-with-logging
spec:
  selector: all()
  types: [Ingress, Egress]
  ingress:
    - action: Log            # Calico logs denied packets
    - action: Deny
  egress:
    - action: Log
    - action: Deny
```

Now you have two independent witnesses: **Calico's `Log` action** tells you what the policy engine *decided to drop*, and **`k8s-flow-lite`'s `flowlite_flows_total` vs. completed-flow delta** tells you what *the application was trying to do*. The gap between them is your misconfigured policy — surfaced in minutes instead of after a customer escalation.

### 3. Continuous audit / drift detection

Feed the JSON flow log into your SIEM and alert when a flow appears between two workloads that **no Calico policy explicitly permits**. That's either a policy gap or a genuine lateral-movement signal — exactly the east-west blind spot that a default-deny posture is supposed to eliminate but rarely gets verified against.

---

## 🔒 Security Considerations (CKS Perspective)

This tool captures traffic, so it holds real power and must be treated accordingly:

- **Capabilities, not `privileged`.** It requests only `CAP_NET_RAW` and `CAP_NET_ADMIN`. It explicitly `drop: ["ALL"]` first and never asks for `SYS_ADMIN`, host paths, or the Docker socket. Audit it with `capsh`/Falco and you'll find nothing else.
- **Headers, not payloads.** Default `--snaplen 256` captures L3/L4 headers only. It is a *flow* analyzer, not a wiretap — it does not need, request, or store application payloads or TLS plaintext. Keep it that way to stay clear of data-privacy scope (PCI-DSS/FISC).
- **Read-only RBAC.** The ServiceAccount can `list/watch` pods; it cannot mutate cluster state. Compromising the agent yields visibility, not control.
- **Read-only root FS + no privilege escalation** in the `securityContext`, so the container surface is immutable at runtime.
- **Least-exposure metrics.** The `/metrics` endpoint carries topology metadata (namespaces, workload names). Scope it to your monitoring namespace with a Calico policy — don't expose it cluster-wide.

---

## 💡 Why I Built This & What I Learned

> *This section is the honest engineering log — the trade-offs, the things I got wrong first, and how each decision maps back to running 24/7 high-availability platforms.*

### The itch

I have spent enough on-call rotations staring at a `NetworkPolicy` I was *pretty sure* was correct, unable to answer the simplest possible question — *is the packet even arriving?* — without either `exec`-ing into a distroless container that has no shell, or standing up a mesh I didn't want to operate. Every tool I reached for was either too heavy to justify or made assumptions (kernel version, sidecar injection, a control plane) that I couldn't guarantee on every node in a multi-region fleet. `k8s-flow-lite` is the tool I wished I'd had at 03:00.

### Trade-off 1 — `AF_PACKET` over eBPF (portability over raw efficiency)

eBPF is the "correct" modern answer for kernel-level observability, and I want to be clear that it is a superior technology *when you can guarantee the substrate*. I deliberately chose the older `AF_PACKET` path instead, and I made that choice with my eyes open:

- **Why:** In a real fleet you inherit nodes you don't control — managed node groups on older kernels, edge nodes, appliance images without `BTF`. `AF_PACKET` works essentially everywhere Linux runs. eBPF CO-RE does not. For an SRE tool, *"runs on every node in the fleet, unconditionally"* beats *"20% more efficient on the nodes where it happens to load."*
- **The cost I accepted:** Copying packets to userspace is more expensive than filtering in-kernel with eBPF. **The lesson was that the cBPF prefilter is everything.** My first naive version captured everything and filtered in Go — CPU was embarrassing under load. Pushing a classic-BPF expression down to the ring so the kernel drops uninteresting frames *before the copy* cut CPU by an order of magnitude. The kernel is faster than my Go code will ever be; the job is to give it the filter as early as possible.

### Trade-off 2 — Memory management under adversarial traffic

An observability agent that OOMs the node it's watching is worse than no agent at all — it turns a *visibility* incident into an *availability* incident. This drove the two hardest lessons:

- **Bound the flow table, always.** The flow table is the obvious unbounded-growth hazard: a port scan or SYN flood mints a near-infinite stream of unique 5-tuples. I capped it as a fixed-size **LRU with idle eviction** (`--max-flows`) and — crucially — exported the eviction rate as a metric. Now capacity pressure is an *SLI you can alert on*, not a silent OOM at 04:00.
- **Fight allocator pressure with pooling.** In Go, the hot capture loop is a GC minefield — a fresh decode struct per packet at line rate produces punishing garbage. Reusing decode buffers via `sync.Pool` and decoding into pre-allocated layer structs (the `gopacket` `DecodingLayerParser` pattern) flattened the GC sawtooth. **The takeaway: at high packet rates the bottleneck isn't your logic, it's the garbage your logic creates.** Steady-state memory has to be *flat*, because a slow leak in a DaemonSet is a leak on *every node simultaneously* — a fleet-wide failure with a single root cause.

### Trade-off 3 — Concurrency: a pipeline, not a mutex free-for-all

The capture path is a classic producer/consumer problem, and my first instinct — one big shared map behind a mutex — was wrong.

- **Structure:** capture goroutine → buffered channel → decode/enrich workers → aggregation. A **bounded channel** between stages is the backpressure mechanism: if enrichment can't keep up, the buffer fills, and I make an explicit, *observable* choice to drop-and-count rather than block the capture goroutine (which would cause kernel ring drops anyway). **Dropping data you can measure is acceptable; blocking the pipeline and dropping data you can't is not.**
- **The API cache is the unlock.** Pod enrichment cannot touch the API server on the hot path — at line rate you'd DoS your own control plane. A client-go **informer** keeps a local, eventually-consistent `PodIP → identity` index, so enrichment is a lock-light local map lookup. This mirrors how *every* well-behaved controller works, and internalizing that "watch-and-cache, never poll-on-hot-path" pattern is one of the most transferable lessons from the project.
- **Correctness:** `-race` in CI, and a firm rule that the capture goroutine owns no shared mutable state — it only *sends*. Fewer locks, fewer 03:00 deadlock mysteries.

### How this maps to 24/7 HA SRE

Everything above is really the same instinct that keeps a multi-region platform up:

- **Bounded resources = predictable blast radius.** A DaemonSet touches every node; a memory bug ships to your entire fleet at once. Hard ceilings on every buffer are the same discipline as setting resource limits and circuit breakers on production services.
- **Observe the observer.** Capture drops, flow-table evictions, and API-watch health are first-class metrics *because a monitoring tool that fails silently is a liability.* An SRE tool must be honest about its own degradation — the same reason we instrument our instrumentation.
- **Fail open, degrade loud.** If the API watch drops, capture keeps running and flows fall back to raw-IP labels, with the degradation exported as a metric. Partial data beats no data during an incident — graceful degradation is the whole job.
- **Least privilege by construction.** `CAP_NET_RAW`/`CAP_NET_ADMIN` and read-only RBAC, nothing more. On a platform aligned to PCI-DSS / FISC, "why does this pod have that capability?" is a question you must be able to answer in one sentence — and here you can.

**What I'd do next:** an optional eBPF capture backend selected at runtime (best of both — CO-RE where the kernel supports it, `AF_PACKET` fallback everywhere else), and conntrack integration to distinguish *policy* drops from ordinary connection teardown with certainty.

---

## 🗺️ Roadmap

- [ ] Optional eBPF capture backend with automatic `AF_PACKET` fallback
- [ ] Conntrack correlation to positively identify Calico/`iptables` policy drops
- [ ] Grafana dashboard + prebuilt Prometheus alerting rules
- [ ] OpenTelemetry flow-log exporter
- [ ] Helm chart with values for BPF filter, sampling, and capability profiles
- [ ] IPv6 flow support

---

## 📄 License

Apache License 2.0 — see [`LICENSE`](./LICENSE).

---

## 👤 Author

**Panduranga Raju M (Pandu)** — Senior Site Reliability Engineer · CKS / CKA / CKAD · Tokyo, Japan

Building code-first infrastructure tooling in Go & Rust for zero-trust, high-availability Kubernetes platforms.

[GitHub · @panduraju50](https://github.com/panduraju50) · [LinkedIn · pandurangaraju](https://www.linkedin.com/in/pandurangaraju/)

> *Contributions, issues, and design critiques are welcome — this is a learning-in-public project and the trade-offs are meant to be argued about.*
