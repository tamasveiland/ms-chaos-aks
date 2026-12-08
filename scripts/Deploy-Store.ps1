[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidateSet('vulnerable', 'resilient')][string]$Profile,
    [Parameter(Mandatory)][string]$TargetZone,
    [Parameter(Mandatory)][string]$BackendZone,
    [string]$Context,
    [string]$SubscriptionId,
    [string]$ResourceGroup,
    [string]$ClusterName,
    [switch]$RenderOnly,
    [ValidateRange(60, 1800)][int]$TimeoutSeconds = 600
)

. (Join-Path $PSScriptRoot 'Store.Common.ps1')
$manifest = Get-StoreManifest -Profile $Profile -TargetZone $TargetZone -BackendZone $BackendZone
if ($RenderOnly) { $manifest; return }
foreach ($required in @('Context', 'SubscriptionId', 'ResourceGroup', 'ClusterName')) {
    if (-not (Get-Variable -Name $required -ValueOnly)) { throw "-$required is required unless -RenderOnly is used." }
}
$cluster = Assert-StoreCluster $Context $SubscriptionId $ResourceGroup $ClusterName
$nodes = Get-StoreJson $Context @('get', 'nodes')
$zones = @($nodes.items | ForEach-Object { $_.metadata.labels.'topology.kubernetes.io/zone' } | Sort-Object -Unique)
if ($nodes.items.Count -ne 3 -or $zones.Count -ne 3 -or $zones -notcontains $TargetZone -or
    $zones -notcontains $BackendZone) { throw 'Expected three nodes in distinct zones including the selected zones.' }
foreach ($node in $nodes.items) {
    if ($node.spec.unschedulable -or -not @($node.status.conditions | Where-Object {
        $_.type -eq 'Ready' -and $_.status -eq 'True'
    }).Count) { throw "Node $($node.metadata.name) is not Ready and schedulable." }
}
Write-Warning 'This deploys lab workloads only. Review capacity and unrelated workloads before any later fault run.'
$namespacePath = Join-Path (Split-Path $PSScriptRoot -Parent) 'k8s\store\base\namespace.yaml'
Invoke-StoreKubectl $Context @('apply', '-f', $namespacePath) | Write-Host
$existing = Invoke-StoreKubectl $Context @('get', 'secret', 'rabbitmq-credentials', '-n', 'chaos-store', '--ignore-not-found', '-o', 'name')
if (-not $existing) {
    $bytes = [byte[]]::new(32)
    $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($bytes) } finally { $rng.Dispose() }
    $secret = @{
        apiVersion = 'v1'; kind = 'Secret'; type = 'Opaque'
        metadata = @{ name = 'rabbitmq-credentials'; namespace = 'chaos-store' }
        data = @{
            username = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('storeuser'))
            password = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes([Convert]::ToBase64String($bytes)))
        }
    } | ConvertTo-Json -Depth 8
    # create avoids persisting another copy of credentials in a last-applied annotation.
    Invoke-StoreKubectl $Context @('create', '-f', '-') -InputText $secret -Sensitive | Write-Host
    $secret = $null
    [Array]::Clear($bytes, 0, $bytes.Length)
}
Invoke-StoreKubectl $Context @('apply', '--dry-run=server', '-f', '-') -InputText $manifest | Write-Host
Invoke-StoreKubectl $Context @('apply', '-f', '-') -InputText $manifest | Write-Host
foreach ($workload in @('statefulset/rabbitmq', 'deployment/product-service', 'deployment/order-service', 'deployment/store-front')) {
    Invoke-StoreKubectl $Context @('rollout', 'status', $workload, '-n', 'chaos-store', "--timeout=$($TimeoutSeconds)s") `
        -RequestTimeoutSeconds ($TimeoutSeconds + 15) | Write-Host
}
& (Join-Path $PSScriptRoot 'Test-StorePlacement.ps1') -Context $Context -Profile $Profile `
    -TargetZone $TargetZone -BackendZone $BackendZone -TimeoutSeconds $TimeoutSeconds
$deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
do {
    $service = Get-StoreJson $Context @('get', 'service', 'store-front', '-n', 'chaos-store')
    $ip = @($service.status.loadBalancer.ingress)[0].ip
    if ($ip) { break }
    Start-Sleep -Seconds 5
} while ([DateTime]::UtcNow -lt $deadline)
if (-not $ip) { throw 'Timed out waiting for the internal load-balancer IP.' }
if ($service.metadata.annotations.'service.beta.kubernetes.io/azure-load-balancer-internal' -ne 'true' -or
    $ip -notmatch '^10\.20\.[01]\.\d{1,3}$') { throw 'Storefront is not using the expected private AKS subnet.' }
$lbText = & az network lb list --subscription $SubscriptionId --resource-group $cluster.nodeResourceGroup --output json --only-show-errors
if ($LASTEXITCODE -ne 0) { throw 'Unable to verify the Azure load balancer.' }
$lbs = $lbText -join "`n" | ConvertFrom-Json
$frontends = @(foreach ($lb in $lbs) {
    foreach ($frontend in $lb.frontendIPConfigurations) {
        if ($frontend.privateIPAddress -eq $ip) {
            if ($lb.sku.name -ne 'Standard' -or $frontend.publicIPAddress -or
                (@($frontend.zones | Sort-Object) -join ',') -ne '1,2,3') {
                throw 'Expected a Standard, private, explicitly three-zone load-balancer frontend. Inspect Azure configuration before the demo.'
            }
            $frontend
        }
    }
})
if ($frontends.Count -ne 1) { throw 'Could not uniquely verify the private load-balancer frontend in the node resource group.' }
$response = Invoke-WebRequest -UseBasicParsing -Uri "http://$ip/" -TimeoutSec 10
if ($response.StatusCode -ne 200 -or $response.Content -notmatch '(?i)<html') { throw 'Storefront did not return its HTML page.' }
$products = Invoke-RestMethod -Uri "http://$ip/api/products" -TimeoutSec 10
if (-not $products) { throw 'Catalog returned no products.' }
$orderHealth = Invoke-RestMethod -Uri "http://$ip/api/orders/health" -TimeoutSec 10
if ($orderHealth.status -ne 'ok') { throw 'Order health did not report ok through the storefront.' }
Write-Host "Application ready at http://$ip/ ($Profile). Submit a synthetic order in the browser."
Write-Host 'No Chaos execution permissions were granted and no faults were run.'
