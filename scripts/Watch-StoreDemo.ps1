[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Context,
    [Parameter(Mandatory)][uri]$StorefrontUrl,
    [Parameter(Mandatory)][ValidatePattern('^[a-z0-9]+-[1-3]$')][string]$TargetZone,
    [ValidateRange(1, 3600)][int]$DurationSeconds = 900,
    [ValidateRange(1024, 65535)][int]$Port = 8787,
    [string]$OutputDirectory = (Join-Path $env:LOCALAPPDATA ("ms-chaos-aks\demo-runs\" + [DateTime]::UtcNow.ToString('yyyyMMddTHHmmss') + '-' + [guid]::NewGuid().ToString('N')))
)

. (Join-Path $PSScriptRoot 'Store.Common.ps1')
if (-not $StorefrontUrl.IsAbsoluteUri -or $StorefrontUrl.Scheme -notin @('http', 'https') -or
    $StorefrontUrl.UserInfo -or $StorefrontUrl.Query -or $StorefrontUrl.Fragment -or
    $StorefrontUrl.AbsolutePath -ne '/') { throw 'Supply the base HTTP(S) URL without credentials, path, query or fragment.' }
$repository = [IO.Path]::GetFullPath((Split-Path $PSScriptRoot -Parent)).TrimEnd('\')
$outputPath = [IO.Path]::GetFullPath($OutputDirectory).TrimEnd('\')
if ($outputPath -eq $repository -or $outputPath.StartsWith($repository + '\', [StringComparison]::OrdinalIgnoreCase)) {
    throw 'Keep run evidence outside the repository.'
}
if (Test-Path -LiteralPath $outputPath) { throw 'Use a new evidence directory for each run.' }
New-Item -ItemType Directory -Path $outputPath | Out-Null
$dashboard = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'store-dashboard.html'))
$configuration = [ordered]@{
    startedUtc = [DateTime]::UtcNow.ToString('o')
    context = $Context; storefrontUrl = $StorefrontUrl.AbsoluteUri; targetZone = $TargetZone
    durationSeconds = $DurationSeconds; httpIntervalSeconds = 1; httpTimeoutSeconds = 2
    clusterIntervalSeconds = 5
    metricScope = 'Entire observer session, not automatically limited to the fault window. Preserve timestamps for comparison.'
}
$configuration | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $outputPath 'configuration.json') -Encoding UTF8

$httpWorker = {
    param($BaseUrl, $Name, $Path)
    $ErrorActionPreference = 'Stop'
    $lastStart = $null
    while ($true) {
        $start = [DateTime]::UtcNow
        $sample = [ordered]@{
            kind = 'http'; name = $Name; startedUtc = $start.ToString('o')
            completedUtc = $null; success = $false; status = $null; latencyMs = $null
            startGapSeconds = $null; error = $null
        }
        if ($lastStart) { $sample.startGapSeconds = [Math]::Round(($start - $lastStart).TotalSeconds, 3) }
        $lastStart = $start
        $response = $null
        $reader = $null
        $clock = [Diagnostics.Stopwatch]::StartNew()
        try {
            $url = $BaseUrl.TrimEnd('/') + $Path + '?sample=' + [guid]::NewGuid().ToString('N')
            $request = [Net.HttpWebRequest]::Create($url)
            $request.Timeout = 2000
            $request.ReadWriteTimeout = 2000
            $request.AllowAutoRedirect = $false
            $request.KeepAlive = $false
            $request.Proxy = $null
            $request.Headers['Cache-Control'] = 'no-cache, no-store'
            $response = $request.GetResponse()
            $sample.status = [int]$response.StatusCode
            $reader = [IO.StreamReader]::new($response.GetResponseStream())
            $body = $reader.ReadToEnd()
            if ($sample.status -ne 200) { throw "Unexpected HTTP status $($sample.status)." }
            if ($Name -eq 'storefront') {
                if ($body -notmatch '(?i)<html') { throw 'Expected storefront HTML, not a generic HTTP 200 response.' }
            }
            elseif ($Name -eq 'catalog') {
                $products = ConvertFrom-Json -InputObject $body
                if (-not @($products).Count -or $null -eq $products[0].id) { throw 'Expected a nonempty product array.' }
            }
            else {
                $health = ConvertFrom-Json -InputObject $body
                if ($health.status -ne 'ok') { throw 'Order health did not report ok.' }
            }
            $sample.success = $true
        }
        catch {
            if ($_.Exception.Response) {
                $sample.status = [int]$_.Exception.Response.StatusCode
                $_.Exception.Response.Dispose()
            }
            $sample.error = $_.Exception.Message
        }
        finally {
            if ($reader) { $reader.Dispose() }
            if ($response) { $response.Dispose() }
            $clock.Stop()
        }
        $sample.completedUtc = [DateTime]::UtcNow.ToString('o')
        $sample.latencyMs = [Math]::Round($clock.Elapsed.TotalMilliseconds, 1)
        [pscustomobject]$sample
        $remaining = 1000 - [int]$clock.ElapsedMilliseconds
        if ($remaining -gt 0) { Start-Sleep -Milliseconds $remaining }
    }
}
$clusterWorker = {
    param($ScriptPath, $KubeContext)
    . $ScriptPath
    while ($true) {
        $sample = [ordered]@{
            kind = 'cluster'; completedUtc = $null; success = $false; error = $null
            nodes = @(); pods = @()
        }
        try {
            $nodes = Get-StoreJson $KubeContext @('get', 'nodes')
            $pods = Get-StoreJson $KubeContext @('get', 'pods', '-n', 'chaos-store')
            $zones = @{}
            $sample.nodes = @(foreach ($node in $nodes.items) {
                $zone = $node.metadata.labels.'topology.kubernetes.io/zone'
                $zones[$node.metadata.name] = $zone
                [pscustomobject]@{
                    name = $node.metadata.name; zone = $zone
                    ready = [bool]@($node.status.conditions | Where-Object { $_.type -eq 'Ready' -and $_.status -eq 'True' }).Count
                }
            })
            $sample.pods = @(foreach ($pod in $pods.items) {
                $zone = $null
                if ($pod.spec.nodeName) { $zone = $zones[$pod.spec.nodeName] }
                [pscustomobject]@{
                    name = $pod.metadata.name; app = $pod.metadata.labels.app
                    node = $pod.spec.nodeName; zone = $zone
                    terminating = [bool]$pod.metadata.deletionTimestamp
                    ready = [bool]@($pod.status.conditions | Where-Object { $_.type -eq 'Ready' -and $_.status -eq 'True' }).Count
                }
            })
            $sample.success = $true
        }
        catch { $sample.error = $_.Exception.Message }
        $sample.completedUtc = [DateTime]::UtcNow.ToString('o')
        [pscustomobject]$sample
        Start-Sleep -Seconds 5
    }
}

$listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, $Port)
$jobs = @()
$stats = @{}
$state = [ordered]@{ configuration = $configuration; latest = @{}; metrics = @{}; serverUtc = $null }
$deadline = [DateTime]::UtcNow.AddSeconds($DurationSeconds)
try {
    $listener.Start()
    foreach ($probe in @(
        @{ Name = 'storefront'; Path = '/' },
        @{ Name = 'catalog'; Path = '/api/products' },
        @{ Name = 'order-health'; Path = '/api/orders/health' }
    )) {
        $stats[$probe.Name] = @{
            total = 0; succeeded = 0; latencies = [Collections.Generic.List[double]]::new()
            outageStart = $null; lastCompleted = $null; longestOutageSeconds = 0.0
            maxStartGapSeconds = 0.0; samplingGaps = 0
        }
        $jobs += Start-Job -ScriptBlock $httpWorker -ArgumentList $StorefrontUrl.AbsoluteUri, $probe.Name, $probe.Path
    }
    $jobs += Start-Job -ScriptBlock $clusterWorker -ArgumentList (Join-Path $PSScriptRoot 'Store.Common.ps1'), $Context
    Write-Host "Dashboard: http://127.0.0.1:$Port/ ; evidence: $outputPath"
    Write-Host 'Order-health is not proof of queue acceptance. Press Ctrl+C to stop; no faults are started or stopped by this observer.'
    while ([DateTime]::UtcNow -lt $deadline) {
        foreach ($job in $jobs) {
            if ($job.State -in @('Failed', 'Stopped', 'Completed')) { throw "Observer worker $($job.Id) ended unexpectedly: $($job.ChildJobs[0].JobStateInfo.Reason)" }
            foreach ($sample in @(Receive-Job -Job $job -ErrorAction Stop)) {
                $sample | ConvertTo-Json -Depth 12 -Compress |
                    Add-Content -LiteralPath (Join-Path $outputPath 'observations.jsonl') -Encoding UTF8
                if ($sample.kind -eq 'cluster') { $state.latest.cluster = $sample; continue }
                $state.latest[$sample.name] = $sample
                $metric = $stats[$sample.name]
                $metric.total++
                $metric.maxStartGapSeconds = [Math]::Max($metric.maxStartGapSeconds, [double]$sample.startGapSeconds)
                $started = [DateTime]::Parse($sample.startedUtc).ToUniversalTime()
                $metric.lastCompleted = [DateTime]::Parse($sample.completedUtc).ToUniversalTime()
                if ($sample.startGapSeconds -gt 2.5) {
                    $metric.samplingGaps++
                    $metric.outageStart = $null
                }
                if ($sample.success) {
                    $metric.succeeded++
                    $metric.latencies.Add([double]$sample.latencyMs)
                    if ($metric.outageStart) {
                        $metric.longestOutageSeconds = [Math]::Max($metric.longestOutageSeconds, ($started - $metric.outageStart).TotalSeconds)
                        $metric.outageStart = $null
                    }
                }
                elseif (-not $metric.outageStart) { $metric.outageStart = $started }
            }
        }
        foreach ($name in $stats.Keys) {
            $metric = $stats[$name]
            $longest = $metric.longestOutageSeconds
            if ($metric.outageStart) { $longest = [Math]::Max($longest, ($metric.lastCompleted - $metric.outageStart).TotalSeconds) }
            $sorted = @($metric.latencies | Sort-Object)
            $p95 = $null
            $successRate = $null
            if ($sorted.Count) { $p95 = $sorted[[int][Math]::Ceiling($sorted.Count * 0.95) - 1] }
            if ($metric.total) { $successRate = [Math]::Round(100 * $metric.succeeded / $metric.total, 2) }
            $state.metrics[$name] = @{
                samples = $metric.total; successPercent = $successRate; p95SuccessMs = $p95
                observedLongestOutageSeconds = [Math]::Round($longest, 1)
                maxStartGapSeconds = $metric.maxStartGapSeconds; samplingGaps = $metric.samplingGaps
            }
        }
        $state.serverUtc = [DateTime]::UtcNow.ToString('o')
        if ($listener.Pending()) {
            $client = $listener.AcceptTcpClient()
            try {
                $client.ReceiveTimeout = 1000
                $client.SendTimeout = 1000
                $stream = $client.GetStream()
                $buffer = [byte[]]::new(2048)
                $read = $stream.Read($buffer, 0, $buffer.Length)
                $request = [Text.Encoding]::ASCII.GetString($buffer, 0, $read)
                $status = '200 OK'
                $contentType = 'text/html; charset=utf-8'
                $body = $dashboard
                if ($request -match '^GET /state(?:\?[^ ]*)? HTTP/') {
                    $body = $state | ConvertTo-Json -Depth 15
                    $contentType = 'application/json; charset=utf-8'
                }
                elseif ($request -notmatch '^GET /(?:\?[^ ]*)? HTTP/') { $status = '404 Not Found'; $body = 'Not found' }
                $bytes = [Text.Encoding]::UTF8.GetBytes($body)
                $headers = [Text.Encoding]::ASCII.GetBytes("HTTP/1.1 $status`r`nContent-Type: $contentType`r`nContent-Length: $($bytes.Length)`r`nCache-Control: no-store`r`nX-Content-Type-Options: nosniff`r`nConnection: close`r`n`r`n")
                $stream.Write($headers, 0, $headers.Length)
                $stream.Write($bytes, 0, $bytes.Length)
            }
            catch [IO.IOException] { Write-Warning "Dashboard client disconnected or timed out: $($_.Exception.Message)" }
            finally { $client.Dispose() }
        }
        Start-Sleep -Milliseconds 50
    }
}
finally {
    $listener.Stop()
    foreach ($job in $jobs) { Stop-Job -Job $job; Remove-Job -Job $job -Force }
    $state.serverUtc = [DateTime]::UtcNow.ToString('o')
    $state | ConvertTo-Json -Depth 15 | Set-Content -LiteralPath (Join-Path $outputPath 'summary.json') -Encoding UTF8
    Write-Host "Observer stopped. Evidence retained at $outputPath"
}
