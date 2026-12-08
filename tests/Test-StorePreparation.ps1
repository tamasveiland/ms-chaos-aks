$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
. (Join-Path $root 'scripts\Store.Common.ps1')

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

function Assert-Throws {
    param([scriptblock]$Action, [string]$Pattern)
    try { & $Action }
    catch {
        if ($_.Exception.Message -notmatch $Pattern) { throw }
        return
    }
    throw "Expected an exception matching: $Pattern"
}

function New-Snapshot {
    param([string]$Profile = 'vulnerable')
    $nodes = @(1..3 | ForEach-Object {
        @{
            metadata = @{ name = "node$_"; labels = @{ 'topology.kubernetes.io/zone' = "swedencentral-$_" } }
            spec = @{}
            status = @{ conditions = @(@{ type = 'Ready'; status = 'True' }) }
        }
    })
    $pods = @()
    $deployments = @()
    $sets = @()
    $slices = @()
    foreach ($app in @('store-front', 'product-service', 'order-service', 'rabbitmq')) {
        $count = 1
        if ($app -eq 'store-front' -and $Profile -eq 'resilient') { $count = 3 }
        $endpoints = @()
        foreach ($index in 1..$count) {
            $node = 'node2'
            if ($app -eq 'store-front') { $node = "node$index" }
            $pods += @{
                metadata = @{
                    name = "$app-$index"; labels = @{ app = $app; 'controller-revision-hash' = 'current' }
                    ownerReferences = @(@{ uid = "$app-rs"; controller = $true })
                }
                spec = @{ nodeName = $node }
                status = @{ phase = 'Running'; conditions = @(@{ type = 'Ready'; status = 'True' }) }
            }
            $endpoints += @{ conditions = @{ ready = $true }; targetRef = @{ name = "$app-$index" } }
        }
        $deployments += @{
            metadata = @{ name = $app; uid = $app; generation = 2; annotations = @{ 'deployment.kubernetes.io/revision' = '2' } }
            spec = @{ replicas = $count }
            status = @{ observedGeneration = 2; updatedReplicas = $count; availableReplicas = $count }
        }
        $sets += @{
            metadata = @{
                uid = "$app-rs"; annotations = @{ 'deployment.kubernetes.io/revision' = '2' }
                ownerReferences = @(@{ uid = $app; controller = $true })
            }
        }
        $slices += @{
            metadata = @{ labels = @{ 'kubernetes.io/service-name' = $app } }
            endpoints = $endpoints
        }
    }
    @{
        Nodes = @{ items = $nodes }; Pods = @{ items = $pods }; Deployments = @{ items = $deployments }
        ReplicaSets = @{ items = $sets }; EndpointSlices = @{ items = $slices }
        StatefulSets = @{ items = @(@{
            metadata = @{ name = 'rabbitmq'; generation = 2 }
            status = @{ observedGeneration = 2; currentRevision = 'current'; updateRevision = 'current'; readyReplicas = 1 }
        }) }
    }
}

foreach ($profile in @('vulnerable', 'resilient')) {
    $snapshot = New-Snapshot $profile
    $issues = @(Get-StorePlacementIssues @snapshot -Profile $profile -TargetZone swedencentral-1 -BackendZone swedencentral-2)
    Assert-True ($issues.Count -eq 0) "Valid $profile fixture rejected: $($issues -join '; ')"
}
$snapshot.Pods.items[1].spec.nodeName = 'node1'
$issues = @(Get-StorePlacementIssues @snapshot -Profile resilient -TargetZone swedencentral-1 -BackendZone swedencentral-2)
Assert-True ([bool]($issues -match 'all three zones')) 'Co-located Ready replicas must not pass resilient placement.'

$snapshot = New-Snapshot
$snapshot.Pods.items[0].metadata.ownerReferences[0].uid = 'old-rs'
$issues = @(Get-StorePlacementIssues @snapshot -Profile vulnerable -TargetZone swedencentral-1 -BackendZone swedencentral-2)
Assert-True ([bool]($issues -match 'old revision')) 'Old Ready revision must not satisfy the deployment gate.'

$snapshot = New-Snapshot
$snapshot.EndpointSlices.items[0].endpoints = @()
$issues = @(Get-StorePlacementIssues @snapshot -Profile vulnerable -TargetZone swedencentral-1 -BackendZone swedencentral-2)
Assert-True ([bool]($issues -match 'Service endpoints')) 'Missing endpoints must fail even when pods are Ready.'

$snapshot = New-Snapshot
$snapshot.Pods.items[1].spec.nodeName = 'node1'
$snapshot.StatefulSets.items[0].status.updateRevision = 'new'
$issues = @(Get-StorePlacementIssues @snapshot -Profile vulnerable -TargetZone swedencentral-1 -BackendZone swedencentral-2)
Assert-True ([bool]($issues -match 'outside the backend zone')) 'Backend in target zone was accepted.'
Assert-True ([bool]($issues -match 'completed its update')) 'Stale StatefulSet revision was accepted.'

$global:storeMock = @{
    calls = [Collections.Generic.List[string]]::new()
    secretExists = $true
    wrongContext = $false
    failDryRun = $false
    unhealthyOrder = $false
    orderHttpFailure = $false
    copyFailure = $false
    transferScriptPath = $null
    snapshot = New-Snapshot
    cluster = @{
    apiServerAccessProfile = @{ enablePrivateCluster = $true }
    publicNetworkAccess = 'Disabled'; provisioningState = 'Succeeded'
    privateFqdn = 'lab.private.example'; nodeResourceGroup = 'lab-nodes'
    }
}

function az {
    $global:LASTEXITCODE = 0
    if ($args[0] -eq 'vm') {
        $argumentList = @($args)
        $scriptArgument = $argumentList[[Array]::IndexOf($argumentList, '--scripts') + 1]
        $global:storeMock.transferScriptPath = $scriptArgument.Substring(1)
        $remote = [IO.File]::ReadAllText($global:storeMock.transferScriptPath)
        $matched = [regex]::Match($remote, "FromBase64String\('([^']+)'\)")
        $stream = [IO.MemoryStream]::new([Convert]::FromBase64String($matched.Groups[1].Value))
        Add-Type -AssemblyName System.IO.Compression
        $archive = [IO.Compression.ZipArchive]::new($stream)
        try {
            $entries = @($archive.Entries | ForEach-Object { $_.FullName.Replace('\', '/') })
            Assert-True ([bool]($entries -match '^scripts/Deploy-Store.ps1$')) 'Transfer omitted the deployment script.'
            Assert-True ([bool]($entries -match '^k8s/store/base/backends.yaml$')) 'Transfer omitted manifests.'
            Assert-True (-not @($entries | Where-Object { $_ -notmatch '^(scripts|k8s)/' }).Count) 'Transfer included files outside its source allowlist.'
        }
        finally { $archive.Dispose(); $stream.Dispose() }
        $message = 'STORE_SNAPSHOT_READY:C:\Lab\store-test'
        if ($global:storeMock.copyFailure) { $message = 'VM script failed before extraction.' }
        return (@{ value = @(@{ message = $message }) } | ConvertTo-Json -Depth 5)
    }
    if ($args[0] -eq 'aks') { return ($global:storeMock.cluster | ConvertTo-Json -Depth 10) }
    if ($args[0] -eq 'network') {
        return (ConvertTo-Json -InputObject @(@{
            sku = @{ name = 'Standard' }
            frontendIPConfigurations = @(@{ privateIPAddress = '10.20.0.10'; zones = @('1', '2', '3') })
        }) -Depth 10)
    }
    throw "Unexpected az call: $args"
}
function kubectl {
    $arguments = @($args)
    $body = @($input) -join "`n"
    $global:storeMock.calls.Add(($arguments -join ' '))
    $global:LASTEXITCODE = 0
    if ($arguments -contains 'config') {
        $server = 'https://lab.private.example'
        if ($global:storeMock.wrongContext) { $server = 'https://wrong.private.example' }
        return (@{ clusters = @(@{ cluster = @{ server = $server } }) } | ConvertTo-Json -Depth 8)
    }
    if ($arguments -contains '--dry-run=server' -and $global:storeMock.failDryRun) { $global:LASTEXITCODE = 1; return }
    if ($arguments -contains 'secret') {
        if ($global:storeMock.secretExists) { return 'secret/rabbitmq-credentials' }
        return
    }
    if ($arguments -contains 'create') {
        $secret = $body | ConvertFrom-Json
        Assert-True ($secret.kind -eq 'Secret' -and $secret.data.password) 'Secret creation input was invalid.'
        $global:storeMock.secretExists = $true
        return 'secret/rabbitmq-credentials created'
    }
    foreach ($kind in @{ nodes = 'Nodes'; pods = 'Pods'; deployments = 'Deployments'; replicasets = 'ReplicaSets'; statefulsets = 'StatefulSets'; endpointslices = 'EndpointSlices' }.GetEnumerator()) {
        if ($arguments -contains $kind.Key) { return ($global:storeMock.snapshot[$kind.Value] | ConvertTo-Json -Depth 20) }
    }
    if ($arguments -contains 'service') {
        return (@{
            metadata = @{ annotations = @{ 'service.beta.kubernetes.io/azure-load-balancer-internal' = 'true' } }
            status = @{ loadBalancer = @{ ingress = @(@{ ip = '10.20.0.10' }) } }
        } | ConvertTo-Json -Depth 10)
    }
    if ($arguments -contains 'apply' -or $arguments -contains 'rollout') { return 'ok' }
    throw "Unexpected kubectl call: $arguments"
}
function Invoke-WebRequest { @{ StatusCode = 200; Content = '<html>store</html>' } }
function Invoke-RestMethod {
    param([string]$Uri, [int]$TimeoutSec)
    if ($Uri.EndsWith('/api/orders/health')) {
        if ($global:storeMock.orderHttpFailure) { throw 'Order health returned 404 Not Found.' }
        if ($global:storeMock.unhealthyOrder) { return @{ status = 'degraded' } }
        return @{ status = 'ok' }
    }
    if ($Uri.EndsWith('/api/products')) { return @(@{ id = 1; name = 'test product' }) }
    throw "Unexpected HTTP probe: $Uri"
}

$deploy = Join-Path $root 'scripts\Deploy-Store.ps1'
$parameters = @{
    Profile = 'vulnerable'; TargetZone = 'swedencentral-1'; BackendZone = 'swedencentral-2'
    Context = 'lab'; SubscriptionId = 'subscription'; ResourceGroup = 'lab'; ClusterName = 'lab'
    TimeoutSeconds = 60
}
$rendered = & $deploy @parameters -RenderOnly
Assert-True ($global:storeMock.calls.Count -eq 0) 'RenderOnly made a cluster call.'
Assert-True ($rendered -notmatch '__[A-Z_]+__') 'Rendered manifest contains unresolved tokens.'
Assert-True ($rendered -match 'chaos-demo/nginx-config-sha256: "[a-f0-9]{64}"') 'Frontend has no rendered config rollout checksum.'
Assert-Throws { & $deploy -Profile vulnerable -TargetZone 'zone"; bad' -BackendZone swedencentral-2 -RenderOnly } 'distinct full zone labels'
Assert-Throws { & $deploy -Profile vulnerable -TargetZone swedencentral-1 -BackendZone swedencentral-1 -RenderOnly } 'distinct full zone labels'

$global:storeMock.wrongContext = $true
Assert-Throws { & $deploy @parameters } 'context does not point'
Assert-True (-not @($global:storeMock.calls | Where-Object { $_ -match ' apply | create ' }).Count) 'Wrong context performed a write.'
$global:storeMock.wrongContext = $false
$global:storeMock.calls.Clear()
& $deploy @parameters
Assert-True (-not @($global:storeMock.calls | Where-Object { $_ -match ' create ' }).Count) 'Redeployment rotated an existing Secret.'
Assert-True (@($global:storeMock.calls | Where-Object {
    $_ -match ' rollout status ' -and $_ -match '--request-timeout=75s'
}).Count -eq 4) 'Rollout watches must not inherit the short query timeout.'

$global:storeMock.secretExists = $false
$global:storeMock.calls.Clear()
& $deploy @parameters
Assert-True (@($global:storeMock.calls | Where-Object { $_ -match ' create ' }).Count -eq 1) 'First deployment did not create exactly one Secret.'

$global:storeMock.unhealthyOrder = $true
Assert-Throws { & $deploy @parameters } 'Order health did not report ok through the storefront'
$global:storeMock.unhealthyOrder = $false

$global:storeMock.orderHttpFailure = $true
Assert-Throws { & $deploy @parameters } 'Order health returned 404 Not Found'
$global:storeMock.orderHttpFailure = $false

$global:storeMock.calls.Clear()
$global:storeMock.failDryRun = $true
Assert-Throws { & $deploy @parameters } 'kubectl apply failed'
Assert-True (-not @($global:storeMock.calls | Where-Object { $_ -match ' apply -f -$' }).Count) 'Failed dry run still applied workloads.'

$copy = Join-Path $root 'scripts\Copy-StoreToJumpbox.ps1'
$copyParameters = @{
    SubscriptionId = 'subscription'; ResourceGroup = 'lab'; VmName = 'jumpbox'
    DestinationDirectory = 'C:\Lab\store-test'
}
& $copy @copyParameters
Assert-True (-not (Test-Path -LiteralPath $global:storeMock.transferScriptPath)) 'Transfer left its temporary script on disk.'
$global:storeMock.copyFailure = $true
Assert-Throws { & $copy @copyParameters } 'VM did not confirm source extraction'
Assert-True (-not (Test-Path -LiteralPath $global:storeMock.transferScriptPath)) 'Failed transfer left its temporary script on disk.'
Remove-Variable -Name storeMock -Scope Global
$global:LASTEXITCODE = 0
Write-Host 'Store preparation tests passed.'
