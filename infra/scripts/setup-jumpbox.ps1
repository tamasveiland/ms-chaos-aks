$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$toolsPath = 'C:\Tools'
New-Item -ItemType Directory -Path $toolsPath -Force | Out-Null

$cliPath = 'C:\Program Files\Microsoft SDKs\Azure\CLI2\wbin\az.cmd'
if (-not (Test-Path $cliPath)) {
    $installer = Join-Path $env:TEMP 'AzureCLI.msi'
    Invoke-WebRequest 'https://aka.ms/installazurecliwindowsx64' -OutFile $installer -UseBasicParsing
    $process = Start-Process msiexec.exe -ArgumentList "/i `"$installer`" /quiet /norestart" -Wait -PassThru
    if ($process.ExitCode -notin @(0, 3010)) {
        throw "Azure CLI installation failed with exit code $($process.ExitCode)."
    }
    Remove-Item -LiteralPath $installer
}

function Get-VerifiedDownload {
    param([string]$Uri, [string]$Destination)

    Invoke-WebRequest $Uri -OutFile $Destination -UseBasicParsing
    $checksumContent = (Invoke-WebRequest "$Uri.sha256" -UseBasicParsing).Content
    if ($checksumContent -is [byte[]]) {
        $checksumContent = [Text.Encoding]::UTF8.GetString($checksumContent)
    }
    $checksum = ($checksumContent.Trim() -split '\s+')[0]
    if ($checksum -notmatch '^[a-fA-F0-9]{64}$') {
        throw "Invalid checksum published for $Uri."
    }
    if ((Get-FileHash -LiteralPath $Destination -Algorithm SHA256).Hash -ne $checksum) {
        throw "Checksum verification failed for $Uri."
    }
}

$kubectlVersion = (Invoke-WebRequest 'https://dl.k8s.io/release/stable.txt' -UseBasicParsing).Content.Trim()
if ($kubectlVersion -notmatch '^v\d+\.\d+\.\d+$') { throw 'Invalid kubectl release version.' }
Get-VerifiedDownload "https://dl.k8s.io/release/$kubectlVersion/bin/windows/amd64/kubectl.exe" "$toolsPath\kubectl.exe"

$kubeloginRelease = Invoke-RestMethod 'https://api.github.com/repos/Azure/kubelogin/releases/latest'
$asset = @($kubeloginRelease.assets | Where-Object { $_.name -eq 'kubelogin-win-amd64.zip' })
if ($asset.Count -ne 1) { throw 'Could not identify the Windows amd64 kubelogin release.' }
$downloadDirectory = Join-Path $env:TEMP "aks-management-tools-$([guid]::NewGuid())"
New-Item -ItemType Directory -Path $downloadDirectory | Out-Null
try {
    $archive = Join-Path $downloadDirectory 'kubelogin.zip'
    Get-VerifiedDownload $asset[0].browser_download_url $archive
    Expand-Archive -LiteralPath $archive -DestinationPath $downloadDirectory
    $binary = @(Get-ChildItem -LiteralPath $downloadDirectory -Recurse -Filter kubelogin.exe)
    if ($binary.Count -ne 1) { throw 'Unexpected kubelogin archive contents.' }
    Copy-Item -LiteralPath $binary[0].FullName -Destination "$toolsPath\kubelogin.exe" -Force
}
finally {
    Remove-Item -LiteralPath $downloadDirectory -Recurse -Force
}

$machinePath = [Environment]::GetEnvironmentVariable('Path', 'Machine')
if ($toolsPath -notin ($machinePath -split ';')) {
    [Environment]::SetEnvironmentVariable('Path', "$machinePath;$toolsPath", 'Machine')
}

& $cliPath version
if ($LASTEXITCODE -ne 0) { throw 'Azure CLI verification failed.' }
& "$toolsPath\kubectl.exe" version --client
if ($LASTEXITCODE -ne 0) { throw 'kubectl verification failed.' }
& "$toolsPath\kubelogin.exe" --version
if ($LASTEXITCODE -ne 0) { throw 'kubelogin verification failed.' }
