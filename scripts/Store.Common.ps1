$ErrorActionPreference = 'Stop'

function Invoke-StoreKubectl {
    param(
        [Parameter(Mandatory)][string]$Context,
        [Parameter(Mandatory)][string[]]$Arguments,
        [string]$InputText,
        [switch]$Sensitive,
        [ValidateRange(1, 1815)][int]$RequestTimeoutSeconds = 15
    )
    $null = Get-Command kubectl -ErrorAction Stop
    $argsWithContext = @('--context', $Context, "--request-timeout=$($RequestTimeoutSeconds)s") + $Arguments
    $previousPreference = $ErrorActionPreference
    try {
        # Capture native stderr so observer jobs report a failed sample, not a fatal job error.
        $ErrorActionPreference = 'Continue'
        if ($Sensitive) {
            $result = @($InputText | & kubectl @argsWithContext 2>$null)
        }
        elseif ($PSBoundParameters.ContainsKey('InputText')) {
            $result = @($InputText | & kubectl @argsWithContext 2>&1)
        }
        else {
            $result = @(& kubectl @argsWithContext 2>&1)
        }
        $exitCode = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $previousPreference
    }
    $errors = @($result | Where-Object { $_ -is [Management.Automation.ErrorRecord] })
    if ($exitCode -ne 0) {
        $detail = 'Check context, connectivity and permissions.'
        if (-not $Sensitive -and $errors.Count) { $detail = ($errors | ForEach-Object { $_.ToString() }) -join ' ' }
        throw "kubectl $($Arguments[0]) failed (exit $exitCode). $detail"
    }
    foreach ($errorRecord in $errors) { Write-Warning $errorRecord.ToString() }
    ($result | Where-Object { $_ -isnot [Management.Automation.ErrorRecord] }) -join "`n"
}

function Get-StoreJson {
    param([string]$Context, [string[]]$Arguments)
    Invoke-StoreKubectl -Context $Context -Arguments ($Arguments + @('-o', 'json')) | ConvertFrom-Json
}

function Assert-StoreZones {
    param([string]$TargetZone, [string]$BackendZone)
    if ($TargetZone -notmatch '^[a-z0-9]+-[1-3]$' -or
        $BackendZone -notmatch '^[a-z0-9]+-[1-3]$' -or $TargetZone -eq $BackendZone) {
        throw 'Specify distinct full zone labels, for example swedencentral-1 and swedencentral-2.'
    }
}

function Get-StoreManifest {
    param(
        [ValidateSet('vulnerable', 'resilient')][string]$Profile,
        [string]$TargetZone,
        [string]$BackendZone
    )
    Assert-StoreZones $TargetZone $BackendZone
    $root = Join-Path (Split-Path $PSScriptRoot -Parent) 'k8s\store'
    $files = @('base\namespace.yaml', 'base\services.yaml', 'base\store-front-config.yaml', 'base\backends.yaml', "profiles\$Profile.yaml")
    $sha256 = [Security.Cryptography.SHA256]::Create()
    try {
        $configBytes = [IO.File]::ReadAllBytes((Join-Path $root 'base\store-front-config.yaml'))
        $configHash = [BitConverter]::ToString($sha256.ComputeHash($configBytes)).Replace('-', '').ToLowerInvariant()
    }
    finally { $sha256.Dispose() }
    $parts = foreach ($file in $files) { [IO.File]::ReadAllText((Join-Path $root $file)).Trim() }
    $manifest = ($parts -join "`n---`n").Replace('__TARGET_ZONE__', $TargetZone).Replace('__BACKEND_ZONE__', $BackendZone)
    $manifest = $manifest.Replace('__FRONTEND_CONFIG_SHA256__', $configHash)
    if ($manifest -match '__[A-Z_]+__') { throw 'Manifest contains unresolved template tokens.' }
    $manifest
}

function Assert-StoreCluster {
    param([string]$Context, [string]$SubscriptionId, [string]$ResourceGroup, [string]$ClusterName)
    $text = & az aks show --subscription $SubscriptionId --resource-group $ResourceGroup `
        --name $ClusterName --output json --only-show-errors
    if ($LASTEXITCODE -ne 0) { throw 'Unable to resolve the explicitly selected AKS cluster.' }
    $cluster = $text -join "`n" | ConvertFrom-Json
    if (-not $cluster.apiServerAccessProfile.enablePrivateCluster -or
        $cluster.publicNetworkAccess -ne 'Disabled' -or $cluster.provisioningState -ne 'Succeeded') {
        throw 'Expected a healthy private AKS cluster with public network access disabled.'
    }
    $config = Get-StoreJson $Context @('config', 'view', '--minify')
    $server = [uri]$config.clusters[0].cluster.server
    if ($server.Scheme -ne 'https' -or $server.DnsSafeHost -ne $cluster.privateFqdn) {
        throw 'The supplied kubectl context does not point to the selected private AKS cluster.'
    }
    $cluster
}

function Get-StorePlacementIssues {
    param(
        $Nodes, $Pods, $Deployments, $ReplicaSets, $StatefulSets, $EndpointSlices,
        [string]$Profile, [string]$TargetZone, [string]$BackendZone
    )
    $nodeMap = @{}
    foreach ($node in $Nodes.items) { $nodeMap[$node.metadata.name] = $node }
    $zones = @($Nodes.items | ForEach-Object { $_.metadata.labels.'topology.kubernetes.io/zone' } |
        Sort-Object -Unique)
    if ($Nodes.items.Count -ne 3 -or $zones.Count -ne 3 -or $zones -notcontains $TargetZone -or
        $zones -notcontains $BackendZone) { 'Expected exactly three nodes in three zones, including both selected zones.' }
    foreach ($node in $Nodes.items) {
        if (-not @($node.status.conditions | Where-Object { $_.type -eq 'Ready' -and $_.status -eq 'True' }).Count -or
            $node.spec.unschedulable) { "Node $($node.metadata.name) is not Ready and schedulable." }
    }
    foreach ($app in @('store-front', 'product-service', 'order-service', 'rabbitmq')) {
        $expected = 1
        if ($app -eq 'store-front' -and $Profile -eq 'resilient') { $expected = 3 }
        $appPods = @($Pods.items | Where-Object { $_.metadata.labels.app -eq $app })
        if ($appPods.Count -ne $expected) { "$app has $($appPods.Count) pods; expected exactly $expected with no old/terminating pods." }
        $readyPods = @($appPods | Where-Object {
            -not $_.metadata.deletionTimestamp -and $_.status.phase -eq 'Running' -and
            @($_.status.conditions | Where-Object { $_.type -eq 'Ready' -and $_.status -eq 'True' }).Count
        })
        if ($readyPods.Count -ne $expected) { "$app does not have $expected Ready pods." }
        if ($app -eq 'rabbitmq') {
            $controller = @($StatefulSets.items | Where-Object { $_.metadata.name -eq $app })[0]
            if (-not $controller -or $controller.status.observedGeneration -lt $controller.metadata.generation -or
                $controller.status.currentRevision -ne $controller.status.updateRevision -or
                $controller.status.readyReplicas -ne 1) { 'RabbitMQ StatefulSet has not completed its update.' }
            foreach ($pod in $readyPods) {
                if ($pod.metadata.labels.'controller-revision-hash' -ne $controller.status.updateRevision) {
                    "RabbitMQ pod $($pod.metadata.name) is not on the current revision."
                }
            }
        }
        else {
            $controller = @($Deployments.items | Where-Object { $_.metadata.name -eq $app })[0]
            if (-not $controller -or $controller.status.observedGeneration -lt $controller.metadata.generation -or
                $controller.spec.replicas -ne $expected -or $controller.status.updatedReplicas -ne $expected -or
                $controller.status.availableReplicas -ne $expected) { "$app Deployment has not completed its rollout." }
            $currentSets = @($ReplicaSets.items | Where-Object {
                @($_.metadata.ownerReferences | Where-Object { $_.uid -eq $controller.metadata.uid -and $_.controller }).Count -and
                $_.metadata.annotations.'deployment.kubernetes.io/revision' -eq
                    $controller.metadata.annotations.'deployment.kubernetes.io/revision'
            })
            foreach ($pod in $readyPods) {
                $owner = @($pod.metadata.ownerReferences | Where-Object { $_.controller })[0]
                if ($currentSets.metadata.uid -notcontains $owner.uid) { "$app pod $($pod.metadata.name) is from an old revision." }
            }
        }
        $appZones = @()
        foreach ($pod in $readyPods) {
            $node = $nodeMap[$pod.spec.nodeName]
            if (-not $node) { "Pod $($pod.metadata.name) has no known node."; continue }
            $zone = $node.metadata.labels.'topology.kubernetes.io/zone'
            $appZones += $zone
            if ($app -ne 'store-front' -and $zone -ne $BackendZone) { "$app is outside the backend zone." }
            if ($app -eq 'store-front' -and $Profile -eq 'vulnerable' -and $zone -ne $TargetZone) {
                'Vulnerable frontend is outside the target zone.'
            }
        }
        if ($app -eq 'store-front' -and $Profile -eq 'resilient' -and
            @($appZones | Sort-Object -Unique).Count -ne 3) { 'Resilient frontend does not cover all three zones.' }
        $endpoints = @($EndpointSlices.items | Where-Object {
            $_.metadata.labels.'kubernetes.io/service-name' -eq $app
        } | ForEach-Object { $_.endpoints } | Where-Object {
            $_.conditions.ready -eq $true -and $_.conditions.terminating -ne $true
        })
        $endpointNames = @($endpoints | ForEach-Object { $_.targetRef.name } | Sort-Object -Unique)
        $podNames = @($readyPods.metadata.name | Sort-Object -Unique)
        if ($endpointNames.Count -ne $expected -or
            @(Compare-Object -ReferenceObject (@('') + $podNames) -DifferenceObject (@('') + $endpointNames)).Count) {
            "$app Service endpoints do not match its current Ready pods."
        }
    }
}
