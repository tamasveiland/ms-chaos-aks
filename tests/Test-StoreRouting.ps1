[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$NginxPath
)

$ErrorActionPreference = 'Stop'
$NginxPath = (Resolve-Path -LiteralPath $NginxPath).Path
$root = Split-Path $PSScriptRoot -Parent
$runPath = Join-Path ([IO.Path]::GetTempPath()) ('store-routing-test-' + [guid]::NewGuid().ToString('N'))
$fixture = $null
$nginx = $null

function Get-FreePort {
    $probe = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $probe.Start()
    try { $probe.LocalEndpoint.Port } finally { $probe.Stop() }
}

function Invoke-NginxControl {
    param([string[]]$Arguments)
    $previousPreference = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $messages = & $NginxPath -p $runPath -c $configPath @Arguments 2>&1
        $exitCode = $LASTEXITCODE
    }
    finally { $ErrorActionPreference = $previousPreference }
    $messages | ForEach-Object { Write-Host $_ }
    if ($exitCode -ne 0) { throw "nginx command failed with exit code $exitCode." }
}

$backendPort = Get-FreePort
do { $frontendPort = Get-FreePort } while ($frontendPort -eq $backendPort)
$configPath = Join-Path $runPath 'nginx.conf'
try {
    New-Item -ItemType Directory -Path (Join-Path $runPath 'html') | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $runPath 'logs') | Out-Null
    [IO.File]::WriteAllText((Join-Path $runPath 'html\index.html'), '<html>storefront</html>')
    $lines = [IO.File]::ReadAllLines((Join-Path $root 'k8s\store\base\store-front-config.yaml'))
    $configStart = [Array]::IndexOf($lines, '  default.conf: |') + 1
    if ($configStart -eq 0) { throw 'ConfigMap has no default.conf block.' }
    $server = ($lines[$configStart..($lines.Length - 1)] -replace '^    ', '') -join "`n"
    $server = $server.Replace('listen 8080;', "listen 127.0.0.1:$frontendPort;").Replace('listen [::]:8080;', '')
    $server = $server.Replace('http://order-service:3000/', "http://127.0.0.1:$backendPort/")
    $server = $server.Replace('http://product-service:3002/', "http://127.0.0.1:$backendPort/")
    $prefix = $runPath.Replace('\', '/')
    $server = $server.Replace('root /usr/share/nginx/html;', "root `"$prefix/html`";")
    $config = @"
worker_processes 1;
error_log "$prefix/error.log";
pid "$prefix/nginx.pid";
events { worker_connections 128; }
http {
    access_log off;
    client_body_temp_path "$prefix/client_temp";
    proxy_temp_path "$prefix/proxy_temp";
    fastcgi_temp_path "$prefix/fastcgi_temp";
    uwsgi_temp_path "$prefix/uwsgi_temp";
    scgi_temp_path "$prefix/scgi_temp";
    $server
}
"@
    [IO.File]::WriteAllText($configPath, $config, [Text.Encoding]::ASCII)
    $fixture = Start-Job -ScriptBlock {
        param($Port)
        $ErrorActionPreference = 'Stop'
        $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, $Port)
        $listener.Start()
        try {
            while ($true) {
                if (-not $listener.Pending()) { Start-Sleep -Milliseconds 25; continue }
                $client = $listener.AcceptTcpClient()
                try {
                    $client.ReceiveTimeout = 2000
                    $stream = $client.GetStream()
                    $buffer = [byte[]]::new(8192)
                    $read = $stream.Read($buffer, 0, $buffer.Length)
                    if ($read -eq 0) { continue }
                    $request = [Text.Encoding]::ASCII.GetString($buffer, 0, $read)
                    $status = '200 OK'
                    if ($request -match '^GET /health(?:\?[^ ]*)? HTTP/') { $body = '{"status":"ok"}' }
                    elseif ($request -match '^POST /(?:\?[^ ]*)? HTTP/') { $status = '201 Created'; $body = '{"accepted":true}' }
                    elseif ($request -match '^GET /(?:\?[^ ]*)? HTTP/') { $body = '[{"id":1,"name":"test product"}]' }
                    elseif ($request -match '^GET /1(?:\?[^ ]*)? HTTP/') { $body = '{"id":1}' }
                    else { $status = '404 Not Found'; $body = '{"error":"Unexpected upstream path"}' }
                    $bytes = [Text.Encoding]::UTF8.GetBytes($body)
                    $headers = [Text.Encoding]::ASCII.GetBytes("HTTP/1.1 $status`r`nContent-Type: application/json`r`nContent-Length: $($bytes.Length)`r`nConnection: close`r`n`r`n")
                    $stream.Write($headers, 0, $headers.Length)
                    $stream.Write($bytes, 0, $bytes.Length)
                }
                finally { $client.Dispose() }
            }
        }
        finally { $listener.Stop() }
    } -ArgumentList $backendPort
    $deadline = [DateTime]::UtcNow.AddSeconds(15)
    do {
        $probe = [Net.Sockets.TcpClient]::new()
        try {
            $probe.Connect([Net.IPAddress]::Loopback, $backendPort)
            $backendReady = $true
        }
        catch [Net.Sockets.SocketException] { $backendReady = $false; Start-Sleep -Milliseconds 100 }
        finally { $probe.Dispose() }
    } while (-not $backendReady -and [DateTime]::UtcNow -lt $deadline)
    if (-not $backendReady) { throw 'Local upstream fixture did not start.' }

    Invoke-NginxControl -Arguments @('-t')
    $nginx = Start-Process -FilePath $NginxPath -ArgumentList @('-p', "`"$runPath`"", '-c', "`"$configPath`"") -PassThru
    $baseUrl = "http://127.0.0.1:$frontendPort"
    $deadline = [DateTime]::UtcNow.AddSeconds(10)
    do {
        try { $front = Invoke-WebRequest -UseBasicParsing -Uri "$baseUrl/" -TimeoutSec 2 }
        catch [Net.WebException] {
            if ([DateTime]::UtcNow -ge $deadline) { throw }
            Start-Sleep -Milliseconds 100
        }
        catch [Net.Http.HttpRequestException] {
            if ([DateTime]::UtcNow -ge $deadline) { throw }
            Start-Sleep -Milliseconds 100
        }
    } while (-not $front -and [DateTime]::UtcNow -lt $deadline)
    if ($front.Content -notmatch '<html>storefront</html>') { throw 'Storefront HTML routing regressed.' }
    foreach ($path in @('/health', '/api/orders/health', '/api/orders/health?sample=test')) {
        $health = Invoke-RestMethod -Uri "$baseUrl$path" -TimeoutSec 2
        if ($health.status -ne 'ok') { throw "Health route failed: $path" }
    }
    $products = Invoke-RestMethod -Uri "$baseUrl/api/products?sample=test" -TimeoutSec 2
    if ($products[0].id -ne 1) { throw 'Catalog root routing regressed.' }
    $product = Invoke-RestMethod -Uri "$baseUrl/api/products/1?sample=test" -TimeoutSec 2
    if ($product.id -ne 1) { throw 'Catalog subpath routing regressed.' }
    $order = Invoke-WebRequest -UseBasicParsing -Uri "$baseUrl/api/orders" -Method Post `
        -ContentType 'application/json' -Body '{"synthetic":true}' -TimeoutSec 2
    if ($order.StatusCode -ne 201) { throw 'Order submission root routing regressed.' }
    Write-Host 'Storefront nginx routing tests passed, including order-health and order POST.'
}
finally {
    try {
        if ($nginx -and -not $nginx.HasExited) {
            try { Invoke-NginxControl -Arguments @('-s', 'quit') }
            finally {
                if (-not $nginx.WaitForExit(5000)) { Stop-Process -Id $nginx.Id }
            }
        }
    }
    finally {
        if ($fixture) { Stop-Job -Job $fixture; Remove-Job -Job $fixture -Force }
        foreach ($file in @('nginx.conf', 'nginx.pid', 'error.log', 'logs\error.log', 'html\index.html')) {
            $path = Join-Path $runPath $file
            if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path }
        }
        foreach ($directory in @('html', 'logs', 'client_temp', 'proxy_temp', 'fastcgi_temp', 'uwsgi_temp', 'scgi_temp')) {
            $path = Join-Path $runPath $directory
            if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path }
        }
        if (Test-Path -LiteralPath $runPath) { Remove-Item -LiteralPath $runPath }
    }
}
