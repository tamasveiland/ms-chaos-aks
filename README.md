# ms-chaos-aks

A dev/test lab for Azure Kubernetes Service (AKS) and Azure Chaos Studio,
provisioned with Azure Developer CLI (`azd`) and Bicep.

## Next step: application and first demo

Follow [First application deployment](docs/01-deploy-application.md) to deploy
the prepared plain-YAML Store sample from the Windows jump box. See the
[AKS Store deployment and demo plan](docs/aks-store-demo-plan.md) for demonstrating
**"zone-redundant cluster != zone-resilient application"** with before-and-after
Chaos Studio runs. Deployment and observation are explicit PowerShell commands;
neither provisioning nor application deployment starts faults. Chaos execution
access remains disabled by default.

Once deployment and observation are healthy, follow the
[first Chaos Studio demo plan](docs/02-first-chaos-demo-plan.md) for target
verification, scoped execution access, the two approved runs, and recovery.

For a separate proposed scenario combining sustained load, zonal worker-capacity
loss, and healthy-zone autoscaling, see the
[load and zone-loss scaling plan](docs/03-load-zone-loss-scaling-plan.md).
This is documentation only; the additional pools, scaling configuration, and
load test are not implemented or enabled.

## Step 1: infrastructure

The infrastructure creates:

- A resource group and a **private AKS cluster** using the Free control-plane tier.
- Three `Standard_D2s_v5` Azure Linux 3 nodes in a VM scale set across availability
  zones 1, 2, and 3. Nodes share a system pool for this lab; there is no autoscaler
  or node autoprovisioning to interfere with future node-level tests.
- Azure CNI Overlay with Cilium in a Bicep-managed VNet (`10.20.0.0/16`).
  AKS uses `10.20.0.0/23`, Bastion uses `10.20.2.0/26`, and the jump box uses
  `10.20.3.0/24`. Pod and service ranges remain separate.
- A NAT gateway provides explicit outbound internet access for nodes and the
  jump box. This is a private API cluster, **not an air-gapped environment**.
- Microsoft Entra authentication and Azure RBAC, with local accounts disabled.
  The deploying user receives cluster-user access and Kubernetes cluster-admin
  permissions scoped to this cluster.
- A Chaos Studio Workspace with a system-assigned identity, scoped to the
  **AKS-managed node resource group**, where the node scale sets actually live.
  Its identity receives **Reader only** for discovery.
- Azure Bastion **Basic**, with its own public IP and an `AzureBastionSubnet`,
  for browser-based RDP to a **Windows Server 2025 Desktop Experience** jump box.
  The VM has no public IP. Its subnet NSG allows inbound RDP only from the
  Bastion subnet and denies all other inbound traffic.
- Trusted Launch, Secure Boot, vTPM, managed boot diagnostics, and Microsoft
  Entra sign-in on the jump box. The deploying user receives Virtual Machine
  Administrator Login on this VM. Azure CLI, `kubectl`, and `kubelogin` are
  installed automatically.

The Kubernetes API has **no public endpoint or public FQDN**. AKS creates a
private DNS zone and links it to the shared VNet, so the Windows jump box can
resolve and reach the API without peering, a VPN, or DNS overrides.
This is a learning environment, not a production reference architecture.
The Free tier has no financially backed control-plane SLA. Nodes, disks, public
IPs, NAT gateway, Bastion, Windows VM, and network usage incur charges. No application,
monitoring workspace, fault scenario, Chaos Mesh, or AKS Chaos extension is
installed, and provisioning does not inject faults.

Chaos Studio Workspaces are the current resource model. Legacy experiments,
targets, and capabilities are intentionally not created. Node-level testing
uses the scale sets; pod-level testing can be added later with the Chaos Studio
AKS extension (preview), but Microsoft currently lists private clusters as
**not validated** for that extension. Node-level service-direct scenarios use
Azure Resource Manager and do not require access to the private API.
Fault-execution permissions must be granted separately
after agreeing the scenario, blast radius, stop conditions, and recovery plan.

## Prerequisites

- Azure Developer CLI (`azd`), Azure CLI (`az`), and Bicep (`az bicep install`).
- A subscription and region supporting AKS, the chosen VM size and zones, and
  Chaos Studio Workspaces. `swedencentral` supports both services.
- At least 8 free regional and Standard DSv5-family vCPUs: 6 for the AKS nodes
  and 2 for the Windows jump box. Allow another 2 for an upgrade surge node,
  and additional temporary capacity if replacing an existing cluster.
- Permission to create resource groups and resources at subscription scope,
  and permission to assign roles (for example, Contributor plus Role Based
  Access Control Administrator). Contributor alone cannot create role assignments.
- A same-tenant Microsoft Entra user account to sign in to the jump box.
  Bastion portal Entra RDP authentication is currently in public preview and
  is subject to your tenant's Conditional Access policies.

Register providers if they are not already registered:

```powershell
az provider register --namespace Microsoft.ContainerService --subscription <subscription-id> --wait
az provider register --namespace Microsoft.Chaos --subscription <subscription-id> --wait
az provider register --namespace Microsoft.Compute --subscription <subscription-id> --wait
az provider register --namespace Microsoft.Network --subscription <subscription-id> --wait
az provider register --namespace Microsoft.ManagedIdentity --subscription <subscription-id> --wait
```

## Provision

From the repository root in PowerShell:

```powershell
az login
azd auth login
azd env new chaos-dev --subscription <subscription-id> --location swedencentral --no-prompt
azd env set AZURE_SUBSCRIPTION_ID <subscription-id>
azd env set AZURE_LOCATION swedencentral

$principalId = az ad signed-in-user show --query id --output tsv
if ($LASTEXITCODE -ne 0) { throw 'Unable to resolve the signed-in user.' }
azd env set AZURE_PRINCIPAL_ID $principalId

.\scripts\Provision-Lab.ps1 -Preview
.\scripts\Provision-Lab.ps1
```

The provisioning wrapper generates a strong local VM recovery password in
process memory, passes it to azd as a secure Bicep parameter, and clears it on
exit. It never writes the password to disk or displays it. A new password is
generated on each invocation; normal access uses Entra ID. For a known recovery
password, supply `JUMPBOX_ADMIN_PASSWORD` in the process environment from your
secret manager before invoking the wrapper, then clear it afterward. Do not
store it with `azd env set`, commit it, or put it in a command-line argument.
If Entra sign-in fails, an authorized administrator can reset the local
`labadmin` account through Azure VM password reset.

Local azd environment values under `.azure` are ignored by Git; do not commit
credentials or kubeconfig files. `AKS_ADMIN_IP_CIDR` is no longer used.

This is an infrastructure-only project: no `services` entry is needed in
`azure.yaml`. `azd provision` is the primary workflow. Defaults for node count and
VM size are in `infra\main.bicep`; change those deliberately and preview again.
Resource names are stable per environment, subscription, and region.

### Migration from the original public lab

The private cluster name ends in `-private`, and its node resource group ends
in `-private-nodes`. This deliberately creates a replacement rather than
attempting an unsupported direct flip of the original non-VNet-integrated
cluster. Provisioning points the existing Chaos Workspace at the new nodes.
Incremental deployment **does not delete the old cluster**. Once access and
node readiness are confirmed, explicitly delete only the old lab cluster after
approval; AKS deletes its old managed node resource group. Do not delete the
shared resource group, which contains the Workspace and replacement resources.

## Connect through Bastion

On your workstation, get the resource names:

```powershell
$resourceGroup = azd env get-value AZURE_RESOURCE_GROUP
$clusterName = azd env get-value AZURE_AKS_CLUSTER_NAME
$subscriptionId = azd env get-value AZURE_SUBSCRIPTION_ID
$jumpBoxName = azd env get-value AZURE_JUMPBOX_NAME
```

In the Azure portal, open the jump box VM, then **Connect > Bastion**. Select
**RDP** and **Microsoft Entra ID (Preview)** and sign in. Allow browser popups
for `cdn.bastion.azure.com`. Bastion Basic supports browser RDP, not native
client tunneling. The VM's local recovery username is `labadmin`.

Inside the Windows desktop, open a **new PowerShell window** and run the
following, substituting the subscription ID and names obtained above:

```powershell
az login
$subscriptionId = '<subscription-id>'
$resourceGroup = '<resource-group>'
$clusterName = '<private-cluster-name>'
az account set --subscription $subscriptionId
az aks get-credentials --subscription $subscriptionId --resource-group $resourceGroup --name $clusterName
kubelogin convert-kubeconfig -l azurecli
kubectl get nodes -L topology.kubernetes.io/zone
```

The Azure CLI sign-in is your own interactive user identity, not the VM's
managed identity. No cluster credentials or Azure credentials are baked into
the image. Role assignments can take several minutes to propagate.

Direct `kubectl` access from an ordinary internet-connected workstation is
expected to fail. Use the jump box, or separately configure VPN/private routing
and DNS. For an Azure management-plane check:

```powershell
az aks command invoke --subscription $subscriptionId --resource-group $resourceGroup --name $clusterName --command "kubectl get nodes -L topology.kubernetes.io/zone"
```

Run Command requires its own AKS permissions and creates a temporary pod.

In the Azure portal, open **Chaos Studio > Workspaces** and select the name from
`azd env get-value AZURE_CHAOS_WORKSPACE_NAME`. Its scope should be the node
resource group from `azd env get-value AZURE_AKS_NODE_RESOURCE_GROUP`. Discovery
is read-only; a future scenario still needs appropriate execution roles.

## Costs and cleanup

To pause node compute when the lab is not in use:

```powershell
az aks stop --subscription $subscriptionId --resource-group $resourceGroup --name $clusterName
# Resume before provisioning changes or using the cluster.
az aks start --subscription $subscriptionId --resource-group $resourceGroup --name $clusterName
```

Stopping does not remove disks or other billable resources. To pause jump box
compute, deallocate it separately:

```powershell
az vm deallocate --subscription $subscriptionId --resource-group $resourceGroup --name $jumpBoxName
```

**Bastion and the NAT gateway continue to incur charges** even when AKS is
stopped and the VM is deallocated. To permanently
remove the lab, review the selected azd environment and run `azd down`. This
deletes the environment's resources; AKS also removes its managed node resource
group. Do not use it against an environment containing resources you need.

## References

- [Chaos Studio Workspaces](https://learn.microsoft.com/azure/chaos-studio/chaos-studio-workspaces-overview)
- [AKS node resilience testing](https://learn.microsoft.com/azure/chaos-studio/chaos-studio-aks-guidance)
- [Workspace permissions](https://learn.microsoft.com/azure/chaos-studio/chaos-studio-workspace-permissions)
- [Workspace Bicep schema](https://learn.microsoft.com/azure/templates/microsoft.chaos/workspaces)
- [AKS Azure Verified Module](https://github.com/Azure/bicep-registry-modules/tree/main/avm/res/container-service/managed-cluster)
- [Private AKS clusters](https://learn.microsoft.com/azure/aks/private-clusters)
- [Bastion Entra authentication](https://learn.microsoft.com/azure/bastion/bastion-entra-id-authentication)
