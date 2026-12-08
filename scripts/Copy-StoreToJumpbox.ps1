[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$SubscriptionId,
    [Parameter(Mandatory)][string]$ResourceGroup,
    [Parameter(Mandatory)][string]$VmName,
    [ValidatePattern('^C:\\Lab\\[a-zA-Z0-9_-]+$')]
    [string]$DestinationDirectory = ('C:\Lab\chaos-store-' + [DateTime]::UtcNow.ToString('yyyyMMddTHHmmss'))
)

$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
$temporaryBase = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString('N'))
$archivePath = $temporaryBase + '.zip'
$scriptPath = $temporaryBase + '.ps1'
try {
    # Only source files are transferred; never include .azure, credentials or kubeconfig.
    Compress-Archive -LiteralPath @((Join-Path $root 'scripts'), (Join-Path $root 'k8s')) -DestinationPath $archivePath
    $bytes = [IO.File]::ReadAllBytes($archivePath)
    if ($bytes.Length -gt 150000) { throw 'Source bundle exceeds the reviewed Run Command size limit (150 KB).' }
    $encoded = [Convert]::ToBase64String($bytes)
    $hash = (Get-FileHash -LiteralPath $archivePath -Algorithm SHA256).Hash
    $remoteScript = @'
$ErrorActionPreference = 'Stop'
$destination = '__DESTINATION__'
if (Test-Path -LiteralPath $destination) { throw 'Destination already exists. Choose a new snapshot directory.' }
$zip = Join-Path $env:TEMP ('chaos-store-' + [guid]::NewGuid().ToString('N') + '.zip')
try {
    [IO.File]::WriteAllBytes($zip, [Convert]::FromBase64String('__ARCHIVE__'))
    if ((Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash -ne '__HASH__') { throw 'Source bundle checksum mismatch.' }
    New-Item -ItemType Directory -Path $destination | Out-Null
    Expand-Archive -LiteralPath $zip -DestinationPath $destination
    Write-Output "STORE_SNAPSHOT_READY:$destination"
}
finally {
    if (Test-Path -LiteralPath $zip) { Remove-Item -LiteralPath $zip }
}
'@
    $remoteScript = $remoteScript.Replace('__DESTINATION__', $DestinationDirectory).Replace('__ARCHIVE__', $encoded).Replace('__HASH__', $hash)
    [IO.File]::WriteAllText($scriptPath, $remoteScript, [Text.Encoding]::ASCII)
    $resultText = & az vm run-command invoke --subscription $SubscriptionId --resource-group $ResourceGroup `
        --name $VmName --command-id RunPowerShellScript --scripts "@$scriptPath" --output json --only-show-errors
    if ($LASTEXITCODE -ne 0) { throw 'Source transfer Run Command failed.' }
    $result = $resultText -join "`n" | ConvertFrom-Json
    $messages = @($result.value | ForEach-Object { $_.message }) -join "`n"
    if (-not $messages.Contains("STORE_SNAPSHOT_READY:$DestinationDirectory")) {
        throw "The VM did not confirm source extraction: $messages"
    }
    Write-Host "Source snapshot copied to $DestinationDirectory on $VmName."
    Write-Host 'No application was deployed. Continue in an interactive Bastion session using your own Entra identity.'
}
finally {
    foreach ($path in @($archivePath, $scriptPath)) {
        if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path }
    }
}
