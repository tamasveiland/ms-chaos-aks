# AKS Store deployment and first Chaos Studio demo plan

Status: repository preparation implemented using plain Kubernetes YAML.
The operator reports application deployment and observation are working;
revalidate live readiness before each fault. This document does not grant
fault permissions or authorize a scenario run. Follow
[01-deploy-application.md](01-deploy-application.md) for the first deployment.
Once observation is healthy, use
[02-first-chaos-demo-plan.md](02-first-chaos-demo-plan.md) as the focused
execution plan for the first before-and-after Chaos Studio use case.

## Objective

Deploy the lightweight AKS Store Demo into the existing private cluster, then
demonstrate **"zone-redundant cluster != zone-resilient application"** with two
comparable Compute Zone Down runs: a deliberately vulnerable storefront and
a storefront distributed across three zones.

The first demo proves storefront availability, not end-to-end order durability
or production readiness. Product, order, and queue resilience are later demos.

## Reuse the current infrastructure

Keep the existing `chaos-dev` environment, subscription, and Sweden Central
resources. Resolve resource names from azd outputs rather than hardcoding them.

| Existing component | Use in this plan |
| --- | --- |
| Private AKS, three zonal VMSS nodes | Host the application; verify actual node placement before each run. |
| Shared VNet and NAT gateway | Private application access and outbound image pulls. |
| Windows jump box and Bastion Basic | Run kubectl, browse the application, and host the external observer. |
| Entra authentication and Azure RBAC | Use the operator's identity; do not grant Kubernetes access to the VM identity. |
| Chaos Workspace scoped to the node resource group | Discover and disrupt only the approved node scale set. |
| Workspace Reader role | Retain discovery access; execution access is a separate, opt-in change. |

Do not recreate the cluster, import the sample's infrastructure, add a public
application endpoint, or install Chaos Mesh/the preview AKS Chaos extension.
Compute Zone Down operates through Azure Resource Manager and does not need
connectivity to the private Kubernetes API. It shuts down selected node VMs;
it does not reproduce every effect of a regional availability-zone outage.

## Application and access design

Use the four-component quickstart: `store-front`, `product-service`,
`order-service`, and RabbitMQ, in a dedicated `chaos-store` namespace.
Start from the upstream `2.2.0` quickstart manifest linked below, recording its
resolved source commit and retaining applicable license notices. Vendor the
reviewed manifest rather than downloading a moving branch at deployment time.

- Use published images, pinned to verified immutable digests during
  implementation. The sample release and individual container tags differ;
  inspect each image instead of assuming they all have the release's version.
- No ACR, image build, AI service, managed database, or ingress controller is
  needed for this first demo.
- Mount the prepared nginx ConfigMap: the pinned `2.1.0` storefront's built-in
  config incorrectly forwards API subpaths such as order health with a double
  slash. Preserve root order submission and catalog routes; verify order health
  through the storefront, not only directly against the backend.
- Replace the upstream public LoadBalancer with a **zone-redundant Standard
  internal LoadBalancer** for `store-front`, private frontend in the AKS subnet.
  Use the supported Azure internal-LB annotations; verify the resulting
  frontend is actually zone redundant and has no public IP. Keep the same
  Service and frontend IP for both runs.
- Reach the private HTTP endpoint from Edge and the observer on the jump box.
  Restrict the application's load-balancer source ranges to the jump subnet
  (`10.20.3.0/24`); verify the resulting access and probe rules.
- Do not use a pod port-forward for availability measurements: its connection
  can remain attached to one failed pod and misrepresent service availability.
- Preserve and validate probes. Review the sample's very small resource
  requests/limits against baseline usage, and budget for system pods, rollout
  surge, and operation with one node unavailable. Do not silently resize AKS.
- Replace sample RabbitMQ credentials with a Kubernetes Secret generated at
  deployment time. Do not print or commit values or include them in results.
  Kubernetes Secrets alone are not a production secret-management solution.
- Treat the quickstart queue as disposable lab state. Its manifest has no
  persistent-volume claim; a StatefulSet alone does not provide durable storage.
  Do not use real customer data or claim accepted orders survive queue loss.

For a deterministic first demo, choose a target zone from live node labels.
Keep the three single-replica backend components in a different, healthy zone
for **both** runs. This deliberately isolates the storefront experiment; it is
not a backend resilience fix. Verify backend placement and sufficient capacity.
Never describe this teaching arrangement as an application-wide HA design.

## Prepared repository changes

These files implement the preparation work. Plain YAML profiles replace the
originally proposed Kustomize overlays, as selected during implementation.

| Path | Responsibility |
| --- | --- |
| `k8s\store\base\` | Adapted sample, namespace, private Service, Secret references, probes, and resource settings. |
| `k8s\store\base\store-front-config.yaml` | Correct storefront nginx API routing; mounted by both profiles with a rollout checksum. |
| `k8s\store\profiles\vulnerable.yaml` | One storefront replica, hard-pinned to the chosen target zone; explicit demo-only annotation. |
| `k8s\store\profiles\resilient.yaml` | Three storefront replicas; remove the target-zone pin and require zone distribution. |
| `k8s\store\source.json` and `LICENSE` | Upstream source revision, image-tag provenance, adaptations, and MIT attribution. |
| `scripts\Copy-StoreToJumpbox.ps1` | Transfer only application/deployment source to a new VM directory through Run Command, without deploying it. |
| `scripts\Deploy-Store.ps1` | Validate explicit cluster context and zone inputs, render/apply the selected plain-YAML profile, wait for readiness, and return the private URL. |
| `scripts\Test-StorePlacement.ps1` | Check current-revision Ready pods, node/zone placement, backend isolation, and endpoint membership; fail on mismatch. |
| `scripts\Store.Common.ps1` | Shared rendering, context validation, kubectl error handling, and placement checks. |
| `scripts\Watch-StoreDemo.ps1` and `store-dashboard.html` | Collect timestamped HTTP and Kubernetes observations; serve a loopback-only browser dashboard and save local evidence. |
| `infra\modules\chaos-execution-access.bicep` | Optional execution role on the explicitly approved node VMSS, not the shared resource group. |
| `infra\main.bicep` and parameters | Wire an opt-in execution-access flag, default false, and explicit target VMSS name. |
| `tests\Test-StorePreparation.ps1` | Offline transfer/deployment/placement checks with mocked Azure and Kubernetes commands. |
| `tests\Test-StoreObserver.ps1` | Local HTTP outage/recovery checks with a nonexistent Kubernetes context; no cluster access. |
| `tests\Test-StoreRouting.ps1` | Real nginx proxy regression with loopback backends; requires a local nginx binary via `-NginxPath`, not a VM deployment dependency. |
| `README.md` | Add workload deployment, private URL discovery, demo, and app-only cleanup instructions. |

The PowerShell renderer substitutes validated zone labels into plain YAML;
no Kustomize, Helm, or Python runtime is required on the Windows VM. Keep zone
selection explicit and validate rendered manifests before applying them.
Do not commit machine-specific rendered files.

Keep `azure.yaml` infrastructure-only for this iteration. Continue using
`scripts\Provision-Lab.ps1` for Bicep changes, and use the explicit workload
script from the jump box for Kubernetes resources. No automatic provisioning
hook may change demo mode or inject a fault. A workstation without private
routing cannot perform Kubernetes deployment simply by invoking azd.

## Deployment sequence

1. **Preflight and select the target.** On the workstation, obtain subscription,
   resource group, cluster, node resource group, Workspace, and VM names from
   the existing azd environment. Connect through Bastion; authenticate to Azure
   and AKS as documented in the README. Confirm the kubectl context refers to
   the intended private lab, and obtain an explicit target-zone choice.
2. **Verify topology and capacity.** Confirm three Ready nodes, one per zone;
   record the VMSS name/resource ID and each node's instance/zone mapping.
   Check allocatable capacity and current consumption. Stop if unrelated
   workloads are present on nodes that the fault would affect.
3. **Stage reviewed deployment files on the jump box.** Transfer a reviewed
   source snapshot through an approved method or fetch a specific repository
   revision if available. Do not assume uncommitted workstation changes are
   available remotely. Transfer resource names separately, not `.azure`
   credentials, kubeconfig files, or a full environment export.
4. **Deploy the vulnerable profile.** Render and review offline, then create
   the namespace and generate the lab Secret. Server-side dry-run manifests,
   then apply only to `chaos-store`. Wait with
   bounded timeouts for all components and the internal load balancer.
   Redeployment must reuse the Secret unless rotation is explicitly requested.
5. **Validate the application.** From the jump box, confirm private HTTP access,
   product listing, `/api/orders/health` reporting `status: ok`, and a synthetic
   order submission. Verify no public frontend exists. Check events, probes,
   restarts, image pulls, and resource
   use; make resource adjustments before establishing the baseline.
6. **Validate placement and observer.** Verify the single frontend is in the
   target zone and backends are outside it. Run the observer on the jump box,
   not a targeted node. Simulate an invalid URL/API query to confirm errors
   are visible and do not become false healthy samples.
7. **Prepare execution access separately.** After target approval, add
   Workspace Virtual Machine Contributor only on the discovered node VMSS,
   using the opt-in Bicep module. Preview and deploy that module alone at the
   node resource group; do not reprovision AKS or networking for a role grant.
   Use Scenario validation to confirm the exact required permissions; do not
   automatically grant broader roles if validation fails. Verify the operator
   can run the Workspace Scenario as well as administer Kubernetes.

For step 7, follow the
[isolated execution-access workflow](02-first-chaos-demo-plan.md#3-prepare-narrowly-scoped-execution-access).
Keep the opt-in inputs in `infra\main.parameters.json` consistent with the
approved grant, but preview and deploy only
`infra\modules\chaos-execution-access.bicep` through Azure CLI. Record its
`roleAssignmentId` and `targetResourceId` outputs for later removal; this
standalone deployment does not refresh the equivalent azd environment outputs.
This only grants execution access; Scenario configuration and runs remain manual.

Deployment is complete when all four components are healthy, private access
works, the profile's placement checks pass, and redeploying is repeatable.
Completing deployment does not start the demo or authorize disruption.

## Observer and evidence

Use the same jump-box observer and private URL for both runs. Poll HTTP about
once per second with a bounded timeout and fresh, cache-busted requests; avoid
browser-cache success and avoid automatic retries hiding individual failures.
Poll node/pod state less frequently, for example every five seconds, on an
independent loop so a slow API call cannot suspend application measurements.

Record UTC timestamps, HTTP status/error/latency, consecutive outage duration,
request success rate, p95 successful-request latency, target node readiness,
current frontend pod readiness/zone, and backend health. Exercise a static
storefront route as the primary signal and catalog/order operations as separate
signals; first verify the sample's actual routes and response semantics.

Save per-run observations and configuration locally outside tracked source,
alongside downloaded Scenario reports. Display stale/API-unavailable readings
as unknown, never healthy. Record actual sample gaps, timeouts, and observer
interruptions; do not infer availability during unobserved periods.
The prepared observer separates storefront, catalog, and order-health probes;
order submission is a manual smoke check, not an automated POST load generator.
Metrics in its summary cover the entire session. Use timestamped raw observations
to isolate the actual fault window when evaluating the objectives below.

## Demo runbook: zone-redundant cluster != zone-resilient application

### Safety gate, immediately before each run

Show the audience the three Ready nodes and their distinct zone labels.
Explain that AKS Free tier does not provide a financially backed control-plane
SLA and that this test concerns worker-node disruption and application behavior.

Confirm the exact node VMSS, numeric target zone, five-minute fault duration,
expected single target node, and recovery operator. The Workspace must remain
scoped to the node resource group, excluding the jump box and Bastion.
Review all resolved Scenario targets; do not run if additional targets appear.
Pause if an AKS upgrade, repair, scale operation, or unrelated incident is active.

Obtain explicit approval to run the fault. The previous approval to replace the
old cluster does not authorize these new disruptions.

Proposed stop conditions: any unexpected target, loss of a second zone's node,
or loss of observer/API visibility for more than 60 seconds. In run 2, also stop
for a continuous storefront outage exceeding 60 seconds. Expected storefront
unavailability in run 1 is not itself a stop condition. Agree these limits
before execution; stop and recover rather than extending a failing run.

### Run 1: expose the weakness

1. Apply `vulnerable`; wait for rollout completion. Require exactly one Ready
   frontend in the chosen zone and healthy backends in the non-target zone.
   Display this as a deliberate teaching anti-pattern.
2. Start the observer. Collect a two-minute baseline with at least 99% HTTP
   success and no continuous outage over five seconds; otherwise troubleshoot
   and restart the baseline. Record the selected zone and configuration.
3. In the **existing** Chaos Workspace, open **Compute Zone Down**. Configure
   the verified zone number and five-minute duration. Confirm validation and
   exact targets, then start the Scenario manually after approval.
4. Observe storefront failures, then node/pod readiness changes. These signals
   need not change simultaneously. The hard zone pin prevents the single
   frontend from moving to a surviving zone.
5. Verify the shutdown actually affected the intended node. If the run skips
   targets, or no application failure is observed, investigate; do not present
   that as a successful demonstration of resilience or vulnerability.
6. Allow normal restoration and verify all nodes and workloads recover.
   Continue observations for two healthy minutes. Record the actual outage
   and recovery times; do not promise a fixed Kubernetes recovery delay.

Expected lesson: three available zones at the cluster level did not protect
the single-zone frontend. Scenario success proves fault delivery, not
application health.

### Change only the storefront placement and replica count

1. In the same deployment shell used by the first-deployment guide, set
   `$deployment.Profile = 'resilient'` and run
   `.\scripts\Deploy-Store.ps1 @deployment`. This applies `resilient`, removing
   the hard target-zone pin and demo-only anti-pattern annotation through the
   same kubectl apply field ownership as the initial deployment.
2. Set three replicas with a zone topology spread constraint:
   `topology.kubernetes.io/zone`, `maxSkew: 1`,
   `whenUnsatisfiable: DoNotSchedule`, `minDomains: 3`, and a selector matching
   the frontend.
   Validate supported scheduler semantics on this cluster; the decisive gate
   is actual Ready replica coverage, not the presence of the YAML field.
3. Wait for rollout completion and termination of old-revision pods. Require
   exactly one current-revision Ready frontend in each of the three zones and
   verify Service EndpointSlices reflect the new replicas.
4. Keep backend placement, Service, load-balancer settings, traffic, and fault
   configuration unchanged. Confirm sufficient capacity and a fresh healthy
   two-minute baseline before continuing.

A PodDisruptionBudget may be discussed separately, but it does not prevent an
involuntary node shutdown and is not the fix demonstrated here. Hard spread can
leave replacement pods Pending during a zone loss; surviving Ready replicas
must carry traffic without waiting for replacement capacity.

### Run 2: repeat the same fault

1. Repeat the approval/safety gate and run the same five-minute Scenario
   against the same zone and VMSS, with the same observation settings.
2. Verify the intended node is disrupted and frontend replicas remain Ready
   in the two surviving zones. Continue measuring requests through the same
   internal load-balancer URL.
3. Proposed run-2 acceptance: at least 99% storefront HTTP success during the
   observed node disruption, with no continuous outage exceeding 30 seconds.
   These are demo objectives, not Azure guarantees. A short convergence blip
   is possible; any missed objective is a finding, not something to hide.
4. Verify all nodes recover, restore three-zone Ready coverage if Kubernetes
   does not automatically rebalance pods, and observe two more healthy minutes.
   Any rebalance must be deliberate and followed by placement verification.

Compare both Scenario reports with HTTP timelines: fault targets/timestamps,
success rate, longest outage, latency, and time to recovery. Report whether
each objective passed, failed, or could not be established. A changed target,
skipped shutdown, observer gap, or unrelated backend failure makes the
comparison inconclusive until explained and rerun.

The conclusion is **improved storefront availability under this node-zone
shutdown test**, not "the whole store is zone resilient." Backend singletons,
queue durability, and broader network/control-plane failures remain untested.

## Recovery, reset, and cleanup

- On a stop condition, stop/cancel the Scenario using its supported control
  and inspect restoration status. Do not assume cancellation restarts VMs.
  Confirm each targeted instance's power state and Kubernetes node readiness.
- If automatic restoration fails, identify exact affected instances and follow
  the reviewed AKS/VMSS recovery procedure with the operator; no blanket
  scale-set restarts, node resource group deletion, or cluster recreation.
  Escalate if recovery is not established within ten minutes after the planned
  fault end. Keep collecting evidence while recovery is in progress.
- Confirm workload health and Service endpoints after recovery. Keep the
  resilient profile as the normal end state; switching back to vulnerable is
  an explicit demo reset, never an automatic hook.
- Disable the opt-in execution grant and provision its removal after the demo.
  ARM incremental deployment does not delete a conditional role assignment
  merely because its flag becomes false: explicitly remove the exact
  scenario execution role assignment and verify absence. Preserve Reader.
  Use the previously recorded assignment ID, after checking its VMSS scope:
  `az role assignment delete --subscription <subscription-id> --ids <recorded-assignment-id>`.
  Confirm that exact assignment is absent with `az role assignment list` on
  the target VMSS. Reset the parameter values to `false` and empty before any
  later provision. Empty outputs after disabling are not proof of revocation.
- App-only cleanup deletes only the `chaos-store` namespace after verifying no
  Scenario is active, then confirms removal of its managed LB rules/frontend.
  Preserve the shared AKS load balancer, cluster, Workspace, VNet, and Bastion.
  Do not use `azd down` or delete resource groups for demo reset.
- Stop the observer and retain only reviewed, credential-free evidence.
  Existing VM, Bastion, NAT, node, disk, and load-balancer charges still apply.

## Local preparation checks

Run `.\tests\Test-StorePreparation.ps1` in a fresh PowerShell process. It mocks
Azure/Kubernetes commands; it does not deploy or contact the live cluster.
Run `.\tests\Test-StoreObserver.ps1` in a separate fresh process to exercise
local HTTP failure/recovery and visible Kubernetes observation failures.
It starts bounded loopback-only helpers and stops them afterward.
Compile infrastructure with `az bicep build --file .\infra\main.bicep --stdout`.
These checks do not establish live image startup, internal-LB provisioning, or
application availability; those remain first-deployment checkpoints.

## References

- [AKS Store Demo](https://github.com/Azure-Samples/aks-store-demo)
- [Pinned quickstart manifest, release 2.2.0](https://github.com/Azure-Samples/aks-store-demo/blob/2.2.0/aks-store-quickstart.yaml)
- [Microsoft's before-and-after zone demo](https://learn.microsoft.com/azure/chaos-studio/chaos-studio-tutorial-sample-app)
- [AKS node resilience guidance and caveats](https://learn.microsoft.com/azure/chaos-studio/chaos-studio-aks-guidance)
- [Workspace execution permissions](https://learn.microsoft.com/azure/chaos-studio/chaos-studio-workspace-permissions)
- [AKS internal load balancers](https://learn.microsoft.com/azure/aks/internal-lb)
