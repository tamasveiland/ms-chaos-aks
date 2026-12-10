# Load, zonal worker loss, and AKS capacity recovery

Status: scenario design and prerequisites only. No scaling infrastructure,
workload profile, load test, or Scenario is implemented by this document.
It does not authorize provisioning, permission grants, load, or faults.

## Objective and hypothesis

Demonstrate **"a cluster that fits the workload normally may not have enough
surviving capacity after losing a zone."**

Run representative traffic against a workload whose resource requests nearly
fill its eligible worker nodes. Shut down the approved worker capacity in one
zone. Replacement pods cannot fit on the remaining nodes, so Cluster Autoscaler
must add capacity in healthy zones before the workload fully recovers.

The expected chain of evidence is:

1. All desired replicas are Ready and baseline traffic meets agreed objectives.
2. Chaos Studio shuts down the approved node instances in the target zone.
3. Kubernetes detects the loss and creates replacement pods; some remain
   Pending with resource-related `FailedScheduling` events.
4. Cluster Autoscaler increases a healthy-zone node pool's desired count.
5. New nodes become Ready in healthy zones and run the pending replacements.
6. Application throughput and latency recover while the target capacity is
   still unavailable and the same offered traffic continues.

This is not primarily an HPA demonstration. Keep desired pod replicas fixed
for the first comparison so that node-capacity recovery is isolated. HPA can
be a later extension with its own baseline and replica bounds.

## Boundaries: simulated worker loss, not an actual zone outage

Use Chaos Studio Workspace **Compute Zone Down**, scoped to explicitly approved
AKS node VMSS resources and a verified numeric zone. No Chaos Mesh or preview
AKS Chaos extension is required.

A shutdown fault does not make Azure reject new allocations in that zone.
Cluster Autoscaler is not zone-aware; a single multizonal pool cannot guarantee
that replacement capacity lands outside the targeted zone. AKS repair can also
restore or replace stopped nodes. Recovery through either path must not be
misreported as healthy-zone scale-out.

For a controlled demo, use separately approved, single-zone VMSS user pools:

| Pool | Baseline | Improved run | Fault eligibility |
| --- | --- | --- | --- |
| Existing three-node system pool | Unchanged; autoscaler off | Unchanged | Excluded |
| Test user pool in target zone | One fixed node; autoscaler off | Unchanged | Only approved target |
| Test user pool in healthy zone A | One fixed node | Autoscaler min 1, max 2 | Excluded |
| Test user pool in healthy zone B | One fixed node | Autoscaler min 1, max 2 | Excluded |

These are proposed bounds, subject to measured capacity, quota, availability,
and cost approval. This adds three baseline user nodes, with up to two extra
nodes during recovery. It does not replace or resize the existing system pool.
Only the selected user-pool capacity is disrupted; system nodes in the same
zone remain running. Describe this explicitly as simulated zonal **workload
capacity** loss, not a complete physical zone outage.

Keep the target pool fixed throughout the test. Healthy-zone pools are the
only autoscaling candidates. Give all three test pools a common workload label,
and constrain the test Deployment to that label without pinning it to one zone.
Review taints/tolerations to keep unrelated workloads out. Do not edit the
underlying VMSS autoscale configuration; configure scaling through AKS.

The Workspace already discovers the node resource group, but discovery must
not become permission to fault every pool. Review the resolved Scenario targets,
exclude the system and healthy-zone VMSS resources, and scope execution access
only to the approved target VMSS. The existing permission opt-in alone does not
configure those Scenario exclusions.

## Prerequisites and differences from the existing demo

| Area | Required preparation |
| --- | --- |
| Separate opt-in configuration | Implement reviewed AKS user pools and a separate workload profile later. Preserve existing infrastructure defaults and both first-demo profiles. |
| Capacity and budget | Approve baseline/maximum nodes, regional and VM-family vCPU quota, zonal SKU capacity, subnet IPs, pod capacity, and temporary recovery/surge allowance. Quota is not a capacity reservation. |
| Scheduling | Prefer baseline spread across all three test zones, but allow replacements in either healthy zone. Do not reuse the existing frontend's hard `minDomains: 3` / `DoNotSchedule` constraints unchanged. Validate that a new healthy-zone node can satisfy each pending pod's constraints. |
| Resources | Calibrate CPU/memory requests and limits using real workload measurements. Reserve capacity for node services and DaemonSets; avoid host OOM or system starvation as the mechanism. Each pod must fit on a fresh eligible node. |
| Autoscaler | Verify healthy-pool min/max settings, profile, logs/status access, and unready-node safety thresholds. The profile is cluster-wide. Review similar-node-group balancing without making the failed pool a scaling candidate. Do not relax safety limits blindly or introduce NAP/VMSS autoscaling. |
| Workload selection | Use a stateless, controller-managed workload with enough replicas to expose a capacity deficit. Verify baseline placement includes the targeted user node. |
| Dependencies | Keep RabbitMQ, product-service, and order-service outside the fault target for this scenario. They currently use single replicas pinned to a backend zone; RabbitMQ uses disposable `emptyDir` storage. |
| Private load generation | Use Azure Load Testing with VNet injection, or a separately approved private load generator outside targeted pools. Verify routing, DNS, NSGs, and the Service source allowlist. |
| Evidence | Capture load results, application metrics, resource requests, scheduling events, node identity/zone, pool desired counts, autoscaler decisions, and the Chaos Scenario report on one UTC timeline. |

The current internal Service permits sources only from `10.20.3.0/24`.
A VNet-injected Azure Load Testing engine in another subnet needs an explicitly
reviewed source-range/network change. Keep the application private. Do not
host the generator on a node being disrupted or let generator CPU/network
limits masquerade as an application bottleneck.

The existing observer is useful for independent health checks, but it is not
a throughput load generator and does not provide autoscaler evidence. Its
first-demo placement checks also enforce a different topology; do not bypass
them and claim this new scenario passed.

## Establish a genuine capacity deficit

"Almost full" must be measured in two ways: actual CPU/memory use under traffic,
and scheduled resource requests relative to node allocatable capacity.
Cluster Autoscaler reacts to unschedulable pods, not high CPU alone.

Let `W` be the total requests of the fixed test replicas and `C` the eligible
capacity after reserving node overhead and other scheduled requests. Arrange
for `W` to fit before the fault but exceed surviving capacity in at least one
resource after it. Check per-node fit and fragmentation, not only cluster totals.

For example, with three equivalent test nodes, demand around 75-80% of their
combined usable CPU requests exceeds the two-node surviving capacity. This is
a sizing illustration, not a prescribed CPU stress level. Calibrate traffic,
replica count, and measured requests together; do not inflate requests merely
to manufacture a performance claim.

Confirm all desired replicas fit and are Ready before the fault, with no pending
scale-up already in progress. Ensure the healthy pools' maximum combined capacity
can fit the full workload. Keep load, replicas, images, requests, limits,
placement policy, probes, and backend configuration identical between runs.

Start with catalog reads or another verified, repeatable stateless operation,
not only static HTML or `/health`. Establish that the selected service, rather
than a singleton backend or the generator, is the measured bottleneck. Add order
traffic only with separate test-data, cleanup, and acceptance/durability checks.

## Proposed comparison

| Phase | Run A: fixed surviving capacity | Run B: healthy-zone autoscaling |
| --- | --- | --- |
| Baseline | Three test nodes; fixed replicas; all Ready | Same starting nodes, replicas, and traffic; only healthy pools have autoscaler enabled |
| Load | Ramp to the calibrated level, then hold | Replay the same ramp and steady offered load |
| Fault | Shut down the approved target-zone user node | Same targets and fault configuration |
| Expected result | Some replacement pods remain Pending for lack of resources; quantify any user impact | Healthy pools grow; pending pods run on new healthy-zone nodes; quantify recovery |
| Restore | End the fault and verify recovery | Verify recovery under load before ending the fault, then verify restoration |

Pending replicas do not necessarily imply failed requests: surviving replicas
may still serve traffic. Measure the actual throughput/error/latency impact
rather than promising the baseline run will fail an application objective.

Azure Load Testing can be started/stopped through Workspace Actions in a custom
Scenario, or operated separately with aligned timestamps. A start Action does
not establish that target load has been reached. Gate fault injection on a
measured steady-load baseline. AKS Cluster Autoscaler, not Chaos Studio, owns
the node scale-out; this is not a built-in AKS scaling fault.

## Execution gates and proposed objectives

Before implementation, agree exact node budgets, traffic limits, objective
thresholds, duration, recovery actions, and a named recovery operator.
Reuse the first demo's identity/target-verification principles, not its
three-node placement assumptions or blanket ban on scaling during the run:
healthy-pool autoscaling is expected here; unrelated manual scaling is not.

Allow time for node failure detection, pod eviction tolerations, autoscaler
decisions, Azure provisioning, image pulls, and readiness. The first demo's
five-minute fault may end before recovery can be demonstrated. A proposed
20-minute maximum fault window and 15-minute recovery objective from confirmed
node loss require explicit approval and calibration; neither is a guarantee.
Use identical approved fault duration in both runs.

Record separate timestamps for confirmed loss, replacement pods becoming
unschedulable, scale-up request, new node Ready, replacement pods Ready, and
application recovery. Define recovery as all desired replicas Ready and
application error rate/p95 latency back within the agreed thresholds for two
continuous minutes at unchanged offered load.

Run B demonstrates the intended recovery only if new nodes in healthy zones
host replacement pods and the recovery objective is met **before target capacity
returns**. Recovery after fault expiry, target-pool repair, manual scaling,
reduced traffic, or reduced replica count does not prove that hypothesis.
Missing autoscaler/placement evidence makes the result inconclusive.

Stop and recover on unexpected targets, a second test zone losing capacity,
system/backend disruption, lost observer/API visibility for more than 60 seconds,
breached approved traffic/cost limits, or the agreed application-impact limit.
Record quota/allocation failures and autoscaler refusal explicitly; do not
silently raise pool maxima or extend the fault. PDBs can constrain voluntary
scale-in but do not prevent involuntary node shutdown.

## Recovery, reset, and cost cleanup

On cancellation or completion, verify actual instance power state, nodes,
workloads, endpoints, and application traffic. A successful Scenario status is
not proof that nodes or the application recovered. Use the reviewed,
instance-scoped recovery approach from the
[first demo](02-first-chaos-demo-plan.md#8-recovery-and-permission-cleanup);
reconcile target IDs if AKS repair replaced an instance.

Reduce/stop load only after collecting the under-fault recovery evidence, or
earlier as an explicitly recorded safety action. Remove only approved test
workload demand and observe eligible healthy-pool scale-in. Lower traffic alone
does not lower fixed replica requests, so it need not make nodes removable.
Do not promise immediate scale-in; PDBs, placement, local storage, and autoscaler
timers can delay or prevent it.

Restore the agreed baseline between runs, including actual node counts and
placement, rather than assuming disabling the autoscaler deletes extra nodes.
Before returning to the original demo, restore its profile and validate its
own topology. Remove separately approved test pools/resources only after
checking workloads have moved and no fault is active. Revoke the exact test
execution grant when no longer needed, preserving discovery access and any
unrelated permissions. Retain credential-free evidence outside tracked source.

## References

- [AKS Cluster Autoscaler overview and zonal considerations](https://learn.microsoft.com/en-us/azure/aks/cluster-autoscaler-overview)
- [AKS autoscaler configuration and profile settings](https://learn.microsoft.com/en-us/azure/aks/cluster-autoscaler)
- [AKS resilience testing with Chaos Studio Workspaces](https://learn.microsoft.com/en-us/azure/chaos-studio/chaos-studio-aks-guidance)
- [Workspace supported resources and Actions](https://learn.microsoft.com/en-us/azure/chaos-studio/chaos-studio-workspaces-supported-resources)
- [Azure Load Testing private endpoint testing](https://learn.microsoft.com/en-us/azure/load-testing/how-to-test-private-endpoint)
