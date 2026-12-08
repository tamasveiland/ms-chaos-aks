[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Context,
    [Parameter(Mandatory)][ValidateSet('vulnerable', 'resilient')][string]$Profile,
    [Parameter(Mandatory)][string]$TargetZone,
    [Parameter(Mandatory)][string]$BackendZone,
    [ValidateRange(1, 1800)][int]$TimeoutSeconds = 300
)

. (Join-Path $PSScriptRoot 'Store.Common.ps1')
Assert-StoreZones $TargetZone $BackendZone
$deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
do {
    try {
        $snapshot = @{
            Nodes = Get-StoreJson $Context @('get', 'nodes')
            Pods = Get-StoreJson $Context @('get', 'pods', '-n', 'chaos-store')
            Deployments = Get-StoreJson $Context @('get', 'deployments', '-n', 'chaos-store')
            ReplicaSets = Get-StoreJson $Context @('get', 'replicasets', '-n', 'chaos-store')
            StatefulSets = Get-StoreJson $Context @('get', 'statefulsets', '-n', 'chaos-store')
            EndpointSlices = Get-StoreJson $Context @('get', 'endpointslices', '-n', 'chaos-store')
        }
        $issues = @(Get-StorePlacementIssues @snapshot -Profile $Profile -TargetZone $TargetZone -BackendZone $BackendZone)
    }
    catch {
        $issues = @("Placement observation failed: $($_.Exception.Message)")
    }
    if ($issues.Count -eq 0) {
        Write-Host "Placement verified: $Profile, target $TargetZone, backends $BackendZone."
        return
    }
    Write-Warning ($issues -join ' ')
    if ([DateTime]::UtcNow -lt $deadline) { Start-Sleep -Seconds 5 }
} while ([DateTime]::UtcNow -lt $deadline)
throw "Placement verification timed out: $($issues -join ' ')"
