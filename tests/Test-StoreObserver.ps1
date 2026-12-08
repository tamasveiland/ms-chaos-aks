$ErrorActionPreference = 'Stop'
$observerPath = Join-Path (Split-Path $PSScriptRoot -Parent) 'scripts\Watch-StoreDemo.ps1'
$runPath = Join-Path ([IO.Path]::GetTempPath()) ('store-observer-test-' + [guid]::NewGuid().ToString('N'))
$fixture = $null
$observer = $null

function Get-FreePort {
    $probe = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $probe.Start()
    try { $probe.LocalEndpoint.Port } finally { $probe.Stop() }
}

$fixturePort = Get-FreePort
$dashboardPort = Get-FreePort
try {
    $fixture = Start-Job -ScriptBlock {
        param($Port)
        $ErrorActionPreference = 'Stop'
        $server = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, $Port)
        $frontRequests = 0
        $catalogRequests = 0
        $server.Start()
        try {
            while ($true) {
                if (-not $server.Pending()) { Start-Sleep -Milliseconds 50; continue }
                $client = $server.AcceptTcpClient()
                try {
                    $client.ReceiveTimeout = 2000
                    $stream = $client.GetStream()
                    $buffer = [byte[]]::new(2048)
                    $read = $stream.Read($buffer, 0, $buffer.Length)
                    $request = [Text.Encoding]::ASCII.GetString($buffer, 0, $read)
                    $status = '200 OK'
                    if ($request -match '^GET /api/products') {
                        $catalogRequests++
                        $body = '[{"id":1,"name":"test product"}]'
                        if ($catalogRequests -gt 3) { $body = '<html>not a catalog</html>' }
                    }
                    elseif ($request -match '^GET /api/orders/health') { $body = '{"status":"ok"}' }
                    else {
                        $frontRequests++
                        $body = '<html>storefront</html>'
                        if ($frontRequests -ge 4 -and $frontRequests -le 6) { $status = '503 Service Unavailable'; $body = 'outage' }
                    }
                    $bytes = [Text.Encoding]::UTF8.GetBytes($body)
                    $headers = [Text.Encoding]::ASCII.GetBytes("HTTP/1.1 $status`r`nContent-Length: $($bytes.Length)`r`nConnection: close`r`n`r`n")
                    $stream.Write($headers, 0, $headers.Length)
                    $stream.Write($bytes, 0, $bytes.Length)
                }
                finally { $client.Dispose() }
            }
        }
        finally { $server.Stop() }
    } -ArgumentList $fixturePort
    $observer = Start-Job -ScriptBlock {
        param($Path, $Url, $Port, $RunPath)
        & $Path -Context 'store-observer-test-context-does-not-exist' -StorefrontUrl $Url `
            -TargetZone swedencentral-1 -DurationSeconds 18 -Port $Port -OutputDirectory $RunPath
    } -ArgumentList $observerPath, "http://127.0.0.1:$fixturePort/", $dashboardPort, $runPath

    $deadline = [DateTime]::UtcNow.AddSeconds(30)
    $dashboard = $null
    do {
        try { $dashboard = Invoke-WebRequest -UseBasicParsing -Uri "http://127.0.0.1:$dashboardPort/" -TimeoutSec 2 }
        catch [Net.WebException] {
            if ([DateTime]::UtcNow -ge $deadline) { throw }
            Start-Sleep -Milliseconds 500
        }
        catch [System.Net.Http.HttpRequestException] {
            if ([DateTime]::UtcNow -ge $deadline) { throw }
            Start-Sleep -Milliseconds 500
        }
        catch [OperationCanceledException] {
            if ([DateTime]::UtcNow -ge $deadline) { throw }
            Start-Sleep -Milliseconds 500
        }
    } while (-not $dashboard -and [DateTime]::UtcNow -lt $deadline)
    if (-not $dashboard -or $dashboard.Content -notmatch 'AKS Store resilience observer') { throw 'Dashboard did not become responsive.' }
    $state = Invoke-RestMethod -Uri "http://127.0.0.1:$dashboardPort/state" -TimeoutSec 2
    if (-not $state.serverUtc) { throw 'Dashboard state endpoint is invalid.' }
    if (-not (Wait-Job -Job $observer -Timeout 45)) { throw 'Observer did not stop at its bounded duration.' }
    Receive-Job -Job $observer -ErrorAction Stop
    if ($observer.State -ne 'Completed') { throw "Observer failed: $($observer.ChildJobs[0].JobStateInfo.Reason)" }
    $summary = Get-Content -LiteralPath (Join-Path $runPath 'summary.json') -Raw | ConvertFrom-Json
    $front = $summary.metrics.storefront
    if ($front.samples -lt 7 -or $front.successPercent -le 0 -or $front.successPercent -ge 100 -or
        $front.observedLongestOutageSeconds -lt 1) { throw 'Observer did not capture the storefront outage and recovery.' }
    if ($summary.metrics.catalog.successPercent -ge 100) { throw 'HTTP 200 with invalid catalog HTML was accepted.' }
    if ($summary.metrics.'order-health'.successPercent -ne 100) { throw 'Healthy independent order probe was disrupted.' }
    if ($summary.latest.cluster.success -ne $false -or -not $summary.latest.cluster.error) { throw 'Kubernetes failure was hidden.' }
    $observations = @(Get-Content -LiteralPath (Join-Path $runPath 'observations.jsonl') |
        ForEach-Object { $_ | ConvertFrom-Json })
    if (-not @($observations | Where-Object { $_.kind -eq 'http' -and -not $_.success -and $_.error }).Count) {
        throw 'HTTP failures were not persisted as evidence.'
    }
    Write-Host 'Observer integration tests passed (local HTTP fixture, nonexistent Kubernetes context).'
}
finally {
    foreach ($job in @($observer, $fixture)) {
        if ($job) { Stop-Job -Job $job; Remove-Job -Job $job -Force }
    }
    foreach ($name in @('configuration.json', 'observations.jsonl', 'summary.json')) {
        $path = Join-Path $runPath $name
        if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path }
    }
    if (Test-Path -LiteralPath $runPath) { Remove-Item -LiteralPath $runPath }
}
