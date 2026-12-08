# First application deployment

Start from the Windows jump box and keep deployment separate from fault
injection.

The plain-YAML manifests and PowerShell helpers are ready to use. This guide
deploys the initial **vulnerable** profile: one storefront in the chosen target
zone, with its backends in a different zone. The
[deployment and demo plan](aks-store-demo-plan.md) describes the later
before-and-after fault demonstration. Following this guide does not run faults.

## 1. Get the existing resource names

On your workstation, in this repository:

```powershell
azd env select chaos-dev
$subscriptionId = azd env get-value AZURE_SUBSCRIPTION_ID
$resourceGroup = azd env get-value AZURE_RESOURCE_GROUP
$clusterName = azd env get-value AZURE_AKS_CLUSTER_NAME
$jumpBoxName = azd env get-value AZURE_JUMPBOX_NAME
$subscriptionId
$resourceGroup
$clusterName
$jumpBoxName
```

Keep these values for the next steps. There is no need to reprovision the
infrastructure.

Stage a source snapshot on the VM using Azure VM Run Command:

```powershell
.\scripts\Copy-StoreToJumpbox.ps1 -SubscriptionId $subscriptionId `
    -ResourceGroup $resourceGroup -VmName $jumpBoxName
```

This copies only `scripts` and `k8s`, not `.azure` or credentials, to a new
`C:\Lab\chaos-store-<timestamp>` directory. Record the path printed by the
script. Existing snapshot directories are never overwritten. The transfer
runs as the VM agent but **does not deploy workloads or grant AKS access**.
You need VM Run Command permission; otherwise use an approved source-transfer
method preserving these two directories. No Git installation or published
commit is required.

## 2. Connect to the Windows jump box

In Azure Portal, open the VM returned above:

**Connect > Bastion > RDP > Microsoft Entra ID (Preview)**

Inside its desktop, open a new PowerShell window:

```powershell
az login

$subscriptionId = '<subscription-id>'
$resourceGroup = '<resource-group>'
$clusterName = '<private-cluster-name>'

az account set --subscription $subscriptionId
az aks get-credentials --subscription $subscriptionId `
    --resource-group $resourceGroup --name $clusterName

kubelogin convert-kubeconfig -l azurecli
kubectl config current-context
kubectl get nodes -L topology.kubernetes.io/zone
```

**Checkpoint:** the context names the private cluster, and three nodes are
`Ready`, distributed across three zones.

If the private hostname reports `no such host`, use the troubleshooting section
below before continuing. A stopped cluster can have no private API DNS record;
refreshing credentials does not start it.

## 3. Check capacity and choose the demo zones

Run the remaining deployment steps **inside the jump box**, in the same
PowerShell session as step 2 so that `$subscriptionId`, `$resourceGroup`, and
`$clusterName` remain available. If you opened a new window, set those variables
and authenticate again as in step 2.

Capture the verified context and inspect actual node placement:

```powershell
$context = kubectl config current-context
if ($LASTEXITCODE -ne 0) { throw 'Unable to read the Kubernetes context.' }
$context

kubectl --context $context get nodes -L topology.kubernetes.io/zone
kubectl --context $context get pods --all-namespaces -o wide
kubectl --context $context describe nodes
```

Require exactly three **Ready, schedulable** nodes, one per zone. In
`describe nodes`, review **Allocatable**, **Allocated resources**, conditions,
and existing pods. Do not treat unused VM capacity as schedulable capacity:
AKS and system workloads already reserve some resources.

If Metrics Server is available, also inspect current usage:

```powershell
kubectl --context $context top nodes
kubectl --context $context top pods --all-namespaces
```

If metrics are unavailable, do not install anything as part of this step or
assume the nodes are idle. Review resource allocations and resolve any capacity
uncertainty before deployment.

Choose two different full zone labels that actually appear in the node output.
For example, **only if both labels are present**:

```powershell
$targetZone = 'swedencentral-1'
$backendZone = 'swedencentral-2'
```

The target zone hosts the single storefront; the backend zone hosts RabbitMQ,
order service, and product service. The third zone is needed for the later
three-replica frontend profile. Keeping backends outside the target zone
isolates the first demonstration; it is not a resilient backend design.

Allow for these steady-state application requests, in addition to existing
workloads:

| Placement | CPU requests | Memory requests |
| --- | --- | --- |
| Backend node: RabbitMQ + order service + product service | 250m | 704 MiB |
| Target node: initial storefront | 100m | 128 MiB |
| Later resilient profile: one storefront per zone | 100m per node | 128 MiB per node |

Also leave room for rollout surge pods, system workloads, and actual usage
above requests. Stop if nodes are unhealthy or capacity is insufficient; the
deployment script does not resize the cluster.

**Checkpoint:** the context and both zone variables are set, node placement
matches the three-zone design, and the selected nodes have sufficient capacity.

## 4. Render and review the deployment

Enter the source snapshot directory printed by the copy script in step 1:

```powershell
Set-Location 'C:\Lab\chaos-store-<timestamp>'

foreach ($path in @('.\scripts\Deploy-Store.ps1', '.\k8s\store\base\services.yaml')) {
    if (-not (Test-Path -LiteralPath $path)) { throw "Required source file is missing: $path" }
}
```

If you already copied the prepared repository into `C:\_work`, use that path
instead, provided it contains both `scripts` and `k8s`. Use a fresh snapshot
after changing source files on the workstation; the VM copy does not update
automatically.

Build the deployment parameters using the variables from steps 2 and 3:

```powershell
$deployment = @{
    SubscriptionId = $subscriptionId
    ResourceGroup = $resourceGroup
    ClusterName = $clusterName
    Context = $context
    Profile = 'vulnerable'
    TargetZone = $targetZone
    BackendZone = $backendZone
}

.\scripts\Deploy-Store.ps1 @deployment -RenderOnly
```

`-RenderOnly` prints the rendered YAML without Azure or Kubernetes calls.
Confirm it contains:

- The `chaos-store` namespace and four application components.
- Digest-pinned images, resource requests/limits, probes, and Secret references
  rather than embedded RabbitMQ credentials.
- A `store-front-nginx` ConfigMap mounted into the frontend, with a rendered
  config checksum in its pod-template annotations to trigger configuration rollouts.
- One frontend pinned to `$targetZone`; all backends pinned to `$backendZone`.
- An internal `store-front` LoadBalancer in subnet `aks`, restricted to
  `10.20.3.0/24`, with no public frontend requested.

The source YAML contains zone tokens; **do not apply the directories directly**.
The script substitutes the selected zones. No Kustomize, Helm, Docker, Python,
or azd installation is required on the VM.

The vulnerable profile is an intentional demo anti-pattern, not production
guidance. No manifests need to be written or images built before proceeding.

## 5. Deploy the application

From the same directory and PowerShell session:

```powershell
.\scripts\Deploy-Store.ps1 @deployment
```

The script performs the following operations:

1. Confirms the explicit kubectl context points to the selected private AKS
   cluster and that three zonal nodes are Ready and schedulable.
2. Creates or updates `chaos-store` and creates a random RabbitMQ Secret only
   if it does not already exist.
3. Server-side dry-runs the rendered application, then applies it.
4. Waits for the RabbitMQ StatefulSet and three Deployments to finish rolling out.
5. Verifies current-revision Ready pods, zone placement, and Service endpoints.
6. Waits for the private load-balancer IP and checks the Azure frontend is
   Standard, private, and zoned across `1,2,3`.
7. Checks storefront HTML, the product catalog, and `/api/orders/health`
   reporting `status: ok`, then prints the application URL.

Initial image pulls and load-balancer provisioning can take several minutes.
The default wait is 600 seconds per rollout/check, not a single overall
ten-minute deadline. A successful run ends with
`Application ready at http://<private-ip>/ (vulnerable)` and confirms no faults
were run.

The namespace and Secret are created **before** the application's server-side
dry run. If a later check fails, the script stops with an error but does not
roll back or delete partially created resources. Diagnose the reported failure,
then rerun the same deployment command; do not delete the namespace to retry.

Credentials are not printed, put in process arguments, or written to disk.
Redeployments reuse the existing Secret. Do not delete it independently to
rotate credentials.

## 6. Verify placement and use the storefront

Inspect the deployed resources:

```powershell
kubectl --context $context get deployments,statefulsets,pods,services -n chaos-store -o wide
kubectl --context $context get nodes -L topology.kubernetes.io/zone
kubectl --context $context get events -n chaos-store --sort-by=.metadata.creationTimestamp

.\scripts\Test-StorePlacement.ps1 -Context $context -Profile vulnerable `
    -TargetZone $targetZone -BackendZone $backendZone
```

Expect one Ready pod for each component. The frontend must be on the target
zone's node; the other three must be on the backend zone's node. The placement
script must print `Placement verified: vulnerable`.

Discover the URL and open it in the jump-box browser:

```powershell
$storefrontIp = kubectl --context $context get service store-front -n chaos-store `
    -o 'jsonpath={.status.loadBalancer.ingress[0].ip}'
if ($LASTEXITCODE -ne 0 -or -not $storefrontIp) { throw 'Storefront IP is not available.' }

$storefrontUrl = "http://$storefrontIp/"
$storefrontUrl
Start-Process $storefrontUrl
```

Although kubectl displays this under `EXTERNAL-IP`, it must be a **private**
address from `10.20.0.0/23`. It is not expected to open from your ordinary
internet-connected workstation. Use the jump box; do not add a public IP or
use a pod port-forward as the demo's availability endpoint.

In the store, verify products load and submit a synthetic order. Confirm the
UI reports success; the deployment script's HTTP checks do not submit an order.
RabbitMQ has disposable `emptyDir` storage, so this is not evidence of durable
order processing. Use only synthetic data.

## 7. Stop at the deployment checkpoint

The first deployment is ready when the deployment script finishes successfully,
placement verification passes, and the private browser smoke check succeeds.
Keep `$deployment`, `$context`, `$targetZone`, and `$backendZone` in this
session for the later demo.

**Do not grant Chaos execution permissions or run Compute Zone Down yet.**
Observer setup, baseline measurement, and explicit fault approval come after
application deployment.

## 8. Optional: prepare observation for the later demo

Open another PowerShell window **on the jump box**. Variables are not shared
between windows: enter the same snapshot path, verified context, and target-zone
label used above. Continue using the same Windows user and Azure login.

```powershell
Set-Location 'C:\Lab\chaos-store-<timestamp>'
$context = '<verified-context-from-step-3>'
$targetZone = '<same-target-zone-label-from-step-3>'

$storefrontIp = kubectl --context $context get service store-front -n chaos-store `
    -o 'jsonpath={.status.loadBalancer.ingress[0].ip}'
if ($LASTEXITCODE -ne 0 -or -not $storefrontIp) { throw 'Storefront IP is not available.' }

.\scripts\Watch-StoreDemo.ps1 -Context $context `
    -StorefrontUrl "http://$storefrontIp/" -TargetZone $targetZone
```

Open `http://127.0.0.1:8787/` on the jump box. The observer stops after 15 minutes
or Ctrl+C. Independent workers probe storefront HTML, catalog JSON, and order
health while Kubernetes observations run separately. Order health does not
prove queue acceptance. Only loopback serves the dashboard; no inbound VM
firewall opening is needed.

Evidence defaults to a new directory under
`%LOCALAPPDATA%\ms-chaos-aks\demo-runs`, outside the repository. It includes
configuration, JSON-lines observations, and a summary. Metrics cover the whole
observer session, not an automatically selected fault window. Requests have a
two-second timeout, so slow requests can reduce the intended one-second cadence.
The dashboard reports stale visibility and sampling gaps; missing observations
must not be treated as healthy time.

To check error reporting, use a separate short observer session against a
known-unreachable URL, then use a fresh session for the real baseline.
Never reuse that intentionally failing session as demo evidence.

## Troubleshooting before retrying

| Symptom | Next check |
| --- | --- |
| `no such host` for the private API | Check AKS power state below. If running, inspect jump-box DNS resolution and the private-zone VNet link. |
| Three nodes are not Ready or a node is cordoned | Wait for startup/recovery and investigate node conditions. Do not bypass the script's gate. |
| `Pending` pods | Inspect the pod's scheduling events, selected zone, resource requests, and available node capacity. |
| `ImagePullBackOff` | Inspect pod events for the failing registry/image and verify outbound access. Do not replace digest-pinned images with `latest`. |
| Rollout or placement timeout | Inspect events, pod readiness, and current/previous container logs; fix the cause before retrying. |
| Load-balancer IP remains pending | Inspect Service events and AKS identity network permissions. Do not create a public Service as a workaround. |
| Azure frontend verification fails | Inspect the actual load balancer's SKU, private IP, and frontend zones before starting any demo. |
| Storefront/catalog work but `order-health` returns 404 | Refresh the source snapshot and redeploy as described below; the pinned image's original nginx config mishandles API subpaths. |
| HTTP or order submission fails | Check frontend, product, order-service, and RabbitMQ logs as appropriate. HTTP health alone does not establish queue acceptance. |

### Order-health returns 404

The pinned `2.1.0` storefront image's original nginx configuration forwards
`/api/orders/health` as `//health`, but the order service registers `/health`.
The repository now mounts corrected nginx routing for both profiles. Do not
change the observer URL or treat a 404 as healthy.

On the workstation, transfer a **new** snapshot using step 1's copy command.
Then, on the jump box, use that new directory and redeploy with the original
parameters in the original deployment window:

```powershell
Set-Location 'C:\Lab\chaos-store-<new-timestamp>'
.\scripts\Deploy-Store.ps1 @deployment
```

If `$deployment` is no longer available, reconstruct it as in step 4, keeping
the current profile and the same target/backend zones. No infrastructure
reprovisioning or namespace/Secret deletion is required. The ConfigMap checksum
causes the frontend to roll out; the Service and private endpoint are reused.

After deployment succeeds, stop the old observer with Ctrl+C. Start a new
observer from the new snapshot as in step 8, using a fresh evidence directory
and verifying all three HTTP checks are healthy before measuring the baseline.
The old run's failed samples remain valid historical evidence.

### Private API DNS and workload failures

For private API DNS failures, check the control plane without needing kubectl:

```powershell
az aks show --subscription $subscriptionId --resource-group $resourceGroup `
    --name $clusterName --query '{powerState:powerState.code,state:provisioningState}' `
    --output table
```

If `Stopped`, intentionally start the existing cluster through Azure Portal
or `az aks start` only when ready to resume node compute charges. Wait for
`Running` and `Succeeded`. AKS recreates the private API endpoint on startup;
the IP may change, so do not hardcode it in a hosts file. If a stale negative
DNS cache remains on the jump box, run `Clear-DnsClientCache` and retry
`kubectl --context $context get nodes`.

For a workload failure, replace the placeholders with the affected pod and
container names from `kubectl get pods` and `kubectl describe pod`:

```powershell
kubectl --context $context describe pod '<pod-name>' -n chaos-store
kubectl --context $context logs '<pod-name>' -n chaos-store -c '<container-name>' --tail=100
# Use only when the container has restarted and a previous instance exists.
kubectl --context $context logs '<pod-name>' -n chaos-store -c '<container-name>' --previous --tail=100
```
