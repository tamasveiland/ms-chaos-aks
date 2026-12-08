[CmdletBinding()]
param(
    [switch]$Preview
)

$ErrorActionPreference = 'Stop'
$previousPassword = $env:JUMPBOX_ADMIN_PASSWORD
try {
    # Windows requires a local password even when Entra ID is the normal sign-in.
    # Keep a generated recovery password in process memory, never in the azd .env file.
    if (-not $env:JUMPBOX_ADMIN_PASSWORD) {
        $bytes = [byte[]]::new(32)
        $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
        try {
            $rng.GetBytes($bytes)
        }
        finally {
            $rng.Dispose()
        }
        $env:JUMPBOX_ADMIN_PASSWORD = 'Aa1!' + [Convert]::ToBase64String($bytes)
    }
    $arguments = @('provision', '--no-prompt', '--cwd', (Split-Path $PSScriptRoot -Parent))
    if ($Preview) { $arguments += '--preview' }
    & azd @arguments
    if ($LASTEXITCODE -ne 0) { throw "azd provision failed with exit code $LASTEXITCODE." }
}
finally {
    $env:JUMPBOX_ADMIN_PASSWORD = $previousPassword
}
