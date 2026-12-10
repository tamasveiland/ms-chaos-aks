# First Chaos Studio use case: zone-redundant cluster != zone-resilient application

Status: execution plan only. Application observation is working according to
the operator; topology, permissions, and targets must still be checked
immediately before execution. This document does not authorize role grants,
application changes, or fault runs.

Use the existing private AKS, Chaos Workspace, jump box, application, and
observer. Do not recreate infrastructure. The
[application guide](01-deploy-application.md) supplies the deployment parameters;
the [overall plan](aks-store-demo-plan.md) explains the architecture.

## 1. Hypothesis and boundaries

Compare two runs of **Compute Zone Down**, changing only frontend replicas
and placement between runs.

| Property | Run A: vulnerable | Run B: improved frontend |
| --- | --- | --- |
| Frontend | One replica pinned to the target zone | Three replicas, one Ready replica per zone |
| Backends | Singletons pinned to a different zone | Unchanged |
| Fault | Shut down the approved node instance in one zone for five minutes | Same Scenario configuration and zone |
| Expected result | Requests fail because the only frontend is unavailable | Surviving frontends continue serving requests, possibly with convergence failures |

This tests worker-node disruption, not a complete physical availability-zone
outage. It does not test regional failure, private API failure, backend-zone
loss, sustained production load, or order durability. The Free AKS control
plane has no financially backed SLA. Losing one node in this lab's shared
system pool also affects any system pods on that node.

Use **Workspace Scenarios**, not Experiments (classic). No Chaos Mesh,
AKS Chaos extension, public Kubernetes endpoint, or application ingress
controller is needed for this service-direct compute fault.

## 2. Freeze the target and confirm readiness

On the workstation, resolve resource names from the existing environment:

```powershell
azd env select chaos-dev
$subscriptionId = azd env get-value AZURE_SUBSCRIPTION_ID
$resourceGroup = azd env get-value AZURE_RESOURCE_GROUP
$clusterName = azd env get-value AZURE_AKS_CLUSTER_NAME
$workspaceName = azd env get-value AZURE_CHAOS_WORKSPACE_NAME
$nodeResourceGroup = azd env get-value AZURE_AKS_NODE_RESOURCE_GROUP

az aks show --subscription $subscriptionId --resource-group $resourceGroup `
    --name $clusterName --query '{state:provisioningState,power:powerState.code,nodeResourceGroup:nodeResourceGroup}' -o json
az vmss list --subscription $subscriptionId --resource-group $nodeResourceGroup `
    --query '[].{name:name,id:id,zones:zones}' -o json
```

Check command exit codes and returned values before using them. Require AKS
`Running` / `Succeeded`, and confirm the live node resource group matches
the environment output. Never select a scale set merely because it is first
in a list.

On the jump box, in the existing authenticated deployment shell and current
source snapshot:

```powershell
kubectl --context $context get nodes -L topology.kubernetes.io/zone
kubectl --context $context get nodes -o 'custom-columns=NODE:.metadata.name,PROVIDER_ID:.spec.providerID'
kubectl --context $context get pods --all-namespaces -o wide

.\scripts\Test-StorePlacement.ps1 -Context $context -Profile vulnerable `
    -TargetZone $targetZone -BackendZone $backendZone
```

These commands assume the variables from the application guide are still
available. Reconstruct them from that guide if using a new shell; variables
are not shared with the workstation or observer window.

Match each node's provider ID to its Azure scale set and instance ID. Use the
verified scale-set name in a read-only instance inventory:

```powershell
$vmssName = '<verified-node-scale-set-name>'
az vmss list-instances --subscription $subscriptionId `
    --resource-group $nodeResourceGroup --name $vmssName --expand instanceView `
    --query '[].{instance:instanceId,id:id,zones:zones,status:instanceView.statuses}' -o json
```

Record a target sheet outside the repository: subscription, Workspace,
Workspace principal, node resource group, VMSS resource ID, numeric Azure
zone, node name, instance ID, backend zone, private application URL, and UTC
capture time. Verify the numeric zone against Azure instance metadata rather
than assuming a Kubernetes label suffix is sufficient.

**Go/no-go gate:** exactly three Ready, schedulable nodes in three zones;
exactly one matching node instance in the target zone; no unapproved workloads;
backends healthy in the other zone; enough remaining CPU/memory for system
workloads and surviving frontends. No upgrade, repair, scale operation, or
unrelated incident may be active. Recheck this gate before both runs.

## 3. Prepare narrowly scoped execution access

This stage requires separate approval before implementation.

The existing Workspace discovers the AKS node resource group and initially
has Reader access. Its identity needs **Virtual Machine Contributor** on the
approved node VMSS to perform shutdown/restoration. Reader alone is insufficient.
The existing `infra\modules\chaos-execution-access.bicep` implements that grant.

After approval, on the workstation:

1. In `infra\main.parameters.json`, set `enableChaosExecution.value` to `true`
   and `chaosTargetVmssName.value` to the verified VMSS name. This keeps future
   full deployments consistent; changing this file alone grants nothing.
2. Preview **only** the existing execution-access module using the commands
   below. Require exactly one role-assignment creation, or no change if the
   exact grant already exists. Existing infrastructure may appear as `Ignore`;
   there must be no AKS, VMSS, VNet, or other infrastructure modifications.
3. Only after approval of that isolated preview, deploy the same module to the
   node resource group in incremental mode.
4. Record its `roleAssignmentId` and `targetResourceId` outputs and verify the
   assignment's principal, role, and scope.

Do not run `Provision-Lab.ps1` solely to enable fault permissions. It previews
and redeploys the full infrastructure, including AKS, networking, and the jump
box. Full previews can show API-default or server-populated property differences;
do not assume every reported difference is harmless. Investigate any actual
infrastructure update separately from this access grant.

From the repository root, reuse the verified `$subscriptionId`,
`$nodeResourceGroup`, and `$vmssName`:

```powershell
$workspacePrincipalId = azd env get-value AZURE_CHAOS_WORKSPACE_PRINCIPAL_ID
if ($LASTEXITCODE -ne 0 -or -not $workspacePrincipalId) {
    throw 'Cannot resolve the Workspace principal.'
}
$accessDeploymentName = 'chaos-execution-access'

az deployment group what-if --subscription $subscriptionId `
    --resource-group $nodeResourceGroup --name $accessDeploymentName `
    --mode Incremental --template-file .\infra\modules\chaos-execution-access.bicep `
    --parameters vmssName=$vmssName principalId=$workspacePrincipalId
if ($LASTEXITCODE -ne 0) { throw 'Execution-access preview failed.' }
```

**Stop here for approval.** The following command creates the reviewed grant;
it is not another preview and does not start a Scenario:

```powershell
az deployment group create --subscription $subscriptionId `
    --resource-group $nodeResourceGroup --name $accessDeploymentName `
    --mode Incremental --template-file .\infra\modules\chaos-execution-access.bicep `
    --parameters vmssName=$vmssName principalId=$workspacePrincipalId `
    --query properties.outputs -o json
if ($LASTEXITCODE -ne 0) { throw 'Execution-access deployment failed.' }
```

Save both output IDs outside the repository before cleanup. This standalone
deployment does **not** refresh azd's
`AZURE_CHAOS_EXECUTION_ROLE_ASSIGNMENT_ID` or
`AZURE_CHAOS_EXECUTION_TARGET_RESOURCE_ID`; those values may remain empty or
stale. Use the outputs returned above, or retrieve them with
`az deployment group show` for the same subscription, node resource group,
and deployment name. The module uses the same deterministic role-assignment
name as the full lab deployment, so this is not a second, competing grant.

The grant covers the **whole VMSS**, not just one instance or zone. The
Scenario's reviewed zone filter provides the additional targeting restriction.
Check for broader inherited grants; a narrow new assignment does not remove
existing permissions.

The role-assignment operator needs permission to assign roles at that scope.
The person running/canceling Scenarios separately needs suitable Workspace
permissions; Contributor or an approved custom role is required for running.
Verify cancellation and recovery access in advance. Do not use the portal's
**Fix Permissions** option to grant broader access without review.

## 4. Save and validate the Scenario, without running it

In the existing Workspace, use **Designer > Compute Zone Down > Use Template**.
Suggested Scenario name: `store-front-zone-loss`; configuration: `one-zone-5m`.
Saving configuration is a separate approved preparation action, not approval
to start it.

| Setting | Required value |
| --- | --- |
| Discovery scope | Existing AKS node resource group only |
| Target zone | One verified numeric Azure zone containing the vulnerable frontend |
| Duration | Five minutes (`PT5M`), on every shutdown Action |
| Compute targets | Approved node VMSS; exactly one zone-matching instance |
| Exclusions | Jump box, Bastion, other VMSS/VMs, other zones, unrelated resources |
| Other faults | None; no database, network, agent-pressure, or instance-delete Actions |

The template includes VMSS and standalone-VM shutdown Actions, normally in
parallel, and its documented default is **15 minutes**. Explicitly change
every applicable duration to five minutes. Review `Zones`, shutdown mode
(`GracefulShutdown`), and restoration behavior in the resolved configuration;
record them and keep them identical for both runs.

Require zero standalone VM targets. Inspect the resolved targets of **each**
Action: the generic `vmZoneShutdown` / compute-shutdown Action also supports
VMSS resources, despite its display name. It must not be assumed empty just
because this scope contains no standalone VMs. If both shutdown Actions
resolve to the same VMSS, stop: for this VMSS-only lab, obtain approval to
remove the redundant generic `vmZoneShutdown` Action in Designer, retaining
`vmssZoneShutdown`, then save and revalidate before either run. Keep that
single-Action configuration unchanged for the comparison.

An actually empty Action may be skipped; a skipped **VMSS shutdown** does not
establish fault delivery.
Validate permissions and inspect all resolved targets, not only the Scenario
name or Workspace summary. If filtering cannot isolate the approved targets,
stop and revise the configuration before running. Never widen the scope to
make validation pass.

Download or record the saved configuration and its validation result. Establish
who owns cancellation and the independently available recovery procedure.
Keep Azure Portal access available outside the jump-box session.

### If the portal shows `ValidationTargetsUnresolved`

This means the portal did not receive resolved targets; it is not evidence
that a fault ran, nor proof that additional permissions are needed. Confirm
discovery Reader access, the VMSS-scoped execution grant, the explicit resource
filter, and the zone mapping first. A physical zone such as
`swedencentral-az1` must be checked against this subscription's logical-zone
mapping, not inferred from its name.

Refresh the resource view and revalidate without selecting Run. Validation
is asynchronous: wait for a terminal result, not `Validating` or merely HTTP
202. Inspect the latest configuration validation's `properties.status`,
`resources`, `errors`, and decoded `executionPlanJson` through the REST API
if the portal still shows an unresolved-target message. A successful backend
validation with the expected resources can distinguish an outdated portal
display from a current target-resolution failure; refresh or reopen the blade.
Do not widen permissions or bypass the target review to clear the message.

## 5. Agree on measurements, stop conditions, and approvals

These are proposed demo objectives, not Azure availability guarantees.
Approve them before either run; do not relax them after seeing results.

| Measure or condition | Proposed rule |
| --- | --- |
| Healthy baseline, each run | At least two minutes; each HTTP probe >=99% success, no continuous outage >5 seconds |
| Run A observation | Confirm intended node shutdown and correlated storefront outage |
| Run B storefront objective | >=99% successful sampled requests in the fault window; no continuous outage >30 seconds |
| Recovery confirmation | All three nodes Ready, required placement/endpoints healthy, then two healthy minutes |
| Immediate cancellation request | Unexpected target, a second zone's node lost, or unsafe/unrelated impact |
| Visibility stop | Observer failure, stale cluster visibility, or API visibility loss lasting >60 seconds |
| Additional Run B stop | Continuous storefront outage >60 seconds |
| Recovery escalation | Not recovered within ten minutes after planned fault end |

An expected frontend outage in Run A is not itself a cancellation trigger.
A 31-second Run B outage misses its objective even though its 60-second
stop threshold has not yet been reached.

Name a run operator, recovery operator, and approver; one person may hold
multiple roles if they can observe and recover safely. Record explicit approval
for **each** run with its exact targets, duration, impact, and stop conditions.
Application deployment, successful observation, or earlier infrastructure
approval does not authorize either fault.

## 6. Run A: demonstrate the vulnerable frontend

If needed, after approval to change the application, use the existing
deployment parameters to establish the vulnerable profile:

```powershell
$deployment.Profile = 'vulnerable'
.\scripts\Deploy-Store.ps1 @deployment
```

Do not redeploy if the profile is already correct and its gates pass. Confirm
exactly one current-revision Ready frontend on the target node and healthy
backends elsewhere. Submit a synthetic order before the run as a manual smoke
check, not a durability assertion.

In a separate jump-box PowerShell window, use the same verified context,
target zone, source snapshot, and private base URL:

```powershell
.\scripts\Watch-StoreDemo.ps1 -Context $context `
    -StorefrontUrl $storefrontUrl -TargetZone $targetZone -DurationSeconds 1800
```

Set those variables in this window explicitly. Use the URL from
`service/store-front`, not a pod port-forward.

```powershell
$ip = kubectl get service store-front -n chaos-store `
    -o jsonpath='{.status.loadBalancer.ingress[0].ip}'
"http://$ip"
$storefrontUrl = "http://$ip"
```

Open `http://127.0.0.1:8787/`.
Use a fresh evidence directory; the default creates one outside the repository.
The 30-minute limit leaves room for baseline, a five-minute fault, and recovery.
Do not start if too little observation time remains.

After the healthy baseline and final target review, obtain Run A approval and
start the saved Scenario manually. Record run ID and UTC start time. Observe
actual VM power state, node/pod state, and HTTP results; their transitions need
not occur simultaneously. The frontend's hard zone pin prevents relocation to
a healthy zone.

Test faulty environment

```powershell
kubectl get nodes -L topology.kubernetes.io/zone
kubectl describe pod -n chaos-store store-front-7fff5dc7f8-v9m9
```

All three HTTP probes traverse the frontend. Catalog and order-health failures
during frontend loss do **not** prove backend failure; inspect backend pods,
endpoints, and logs separately. HTTP order-health also does not prove message
acceptance or durable order storage.

Verify the intended shutdown in the Scenario report and Azure instance state.
A healthy application with skipped fault delivery is inconclusive, not a pass.
On normal completion, verify restoration and collect two healthy minutes.
Stop the observer and retain its output plus the Scenario report.

## 7. Run B: improve only frontend placement, then repeat

Only after Run A is fully recovered and the application change is approved:

```powershell
$deployment.Profile = 'resilient'
.\scripts\Deploy-Store.ps1 @deployment
.\scripts\Test-StorePlacement.ps1 -Context $context -Profile resilient `
    -TargetZone $targetZone -BackendZone $backendZone
```

The existing profile supplies three replicas and hard zone spreading; do not
hand-edit or scale around its constraints. Require one current-revision Ready
frontend per zone, old-revision pods terminated, and correct EndpointSlices.
Keep backend placement, Secret, images, Service/private URL, fault configuration,
and observation settings unchanged.

Start a fresh observer session, establish the same healthy baseline, repeat
the target/safety review, and obtain **new Run B approval**. Run the same saved
five-minute Scenario. Verify actual shutdown and surviving Ready frontends in
both healthy zones. Record failed requests rather than hiding them with retries.

Hard spreading can leave a replacement pod Pending while a zone is unavailable;
the surviving replicas must serve traffic. A PodDisruptionBudget would not
prevent this involuntary shutdown. Do not change scheduling or capacity mid-run.
Record any AKS repair/reconciliation that changes the experiment conditions.

After restoration, verify three-zone placement again; pods need not rebalance
automatically. If placement fails, investigate and perform only an explicitly
approved targeted correction after the run. Collect two healthy minutes once
the intended end state is restored, then stop the observer.

## 8. Recovery and permission cleanup

On a stop condition, request cancellation and preserve observations. Cancellation
is **not** proof of rollback. Inspect each Action's cleanup status and each
target instance's power state; the configured duration is not a guaranteed
upper bound on application recovery.

Before any run, the recovery operator must review an instance-scoped recovery
procedure and confirm access independent of the Workspace. If restoration fails,
reconcile the run's actual target IDs with current Azure/Kubernetes inventory
(AKS may replace nodes). If the approved affected instance still exists and is
stopped, use the reviewed instance-level **Start** operation. Do not issue
whole-scale-set restarts, delete/reimage nodes, recreate the cluster, or perform
unreviewed changes in the AKS-managed resource group. Escalate if the cause or
safe recovery action is unclear.

Require healthy nodes, workloads, endpoints, private HTTP checks, and a synthetic
order smoke check before declaring recovery. Stop fault testing after an
unexpected impact or inconclusive recovery; do not proceed directly to Run B.

When both runs are finished, leave the resilient profile deployed unless a
different end state is explicitly approved. After confirming no Scenario is
active, revoke the exact recorded execution role assignment following the
[overall plan's cleanup procedure](aks-store-demo-plan.md#recovery-reset-and-cleanup),
and reset the Bicep inputs to `false` / empty. A conditional resource disappearing
from an incremental deployment does **not** revoke an existing assignment.
Verify revocation and preserve discovery Reader access.

Do not delete the namespace, application, observer evidence, or shared
infrastructure as part of this comparison. Normal lab charges continue;
review current Chaos Studio usage charges before scheduling the runs.

## 9. Evidence and decision

For each run, retain the target sheet, source/profile/configuration identity,
approval, Scenario run ID/report, and observer `configuration.json`,
`observations.jsonl`, and `summary.json`. Store credential-free evidence outside
the repository. Mark baseline, Action start/end, confirmed node loss, restoration,
and stable recovery in UTC.

The dashboard and summary report **whole-session** metrics. Calculate the
comparison from raw HTTP samples whose `startedUtc` is within the reported
shutdown Action start/end window, using the same rule for both runs. Publish the
measured node-unavailable interval separately, including recovery after Action
completion. Report request counts, success percentage, longest observed outage,
p95 successful-request latency, and time to stable recovery for each probe.
Do not merge the baseline into fault-window availability.

Record `startGapSeconds` gaps over 2.5 seconds and stale/missing cluster readings.
Do not infer continuous availability through gaps or round unobserved time into
healthy time. If missing data prevents a threshold from being established, mark
that objective inconclusive. Latency of successful requests alone can look good
while many other requests fail.

| Result | Run A | Run B |
| --- | --- | --- |
| Exact approved shutdown confirmed | Record target and timing | Record target and timing |
| Fault-window storefront successes / requests | Record | Record |
| Longest observed storefront outage / sampling gaps | Record | Record |
| Catalog and order-health results | Record separately | Record separately |
| Surviving frontend zones and backend health | Record | Record |
| Full recovery and placement restored | Record | Record |
| Verdict | Vulnerability demonstrated / not demonstrated / inconclusive | Objective passed / failed / inconclusive |

The intended conclusion is **improved frontend availability under the same
node-zone shutdown**, not application-wide zone resilience. Unexpected backend
failure, changed targets/configuration, skipped shutdown, or material observation
gaps invalidate the simple before/after comparison until explained and rerun.

## References

Reviewed against Microsoft documentation on 2026-12-08:

- [AKS node testing with Workspaces](https://learn.microsoft.com/azure/chaos-studio/chaos-studio-aks-guidance)
- [Compute Zone Down and Scenario designer](https://learn.microsoft.com/azure/chaos-studio/chaos-studio-scenarios)
- [Supported shutdown Actions and parameters](https://learn.microsoft.com/azure/chaos-studio/chaos-studio-workspaces-supported-resources)
- [Workspace identities and permissions](https://learn.microsoft.com/azure/chaos-studio/chaos-studio-workspace-permissions)
- [Chaos Studio reliability and cancellation caveats](https://learn.microsoft.com/azure/reliability/reliability-chaos-studio)
