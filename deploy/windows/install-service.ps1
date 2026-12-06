# Post-MVP Extension Slot: Windows Server Service Registration Template for LunaCast
# Verified primary production targets are Linux and macOS; adapt once MSVC native CI is enabled.
#Requires -RunAsAdministrator

param(
    [string]$BinaryPath = "C:\Program Files\LunaCast\lunacast.exe",
    [string]$SecretsDir = "C:\ProgramData\LunaCast\secrets",
    [int]$NodeId = 1,
    [int]$Workers = 4,
    [string]$ListenUdp = "0.0.0.0:4433",
    [string]$MeshListenUdp = "0.0.0.0:4434",
    [string]$AdminHttp = "127.0.0.1:8080",
    [string]$PublicUri = "https://edge1.example.com:4433/moq",
    [string]$AllowedOrigins = "https://meet.example.com"
)

$ErrorActionPreference = "Stop"

if (-not (Test-Path $BinaryPath)) {
    throw "LunaCast binary not found at $BinaryPath"
}

$clusterSecretFile = Join-Path $SecretsDir "cluster-secret"
$certSeedFile      = Join-Path $SecretsDir "cert-seed"
$adminTokenFile    = Join-Path $SecretsDir "admin-token"

foreach ($f in @($clusterSecretFile, $certSeedFile, $adminTokenFile)) {
    if (-not (Test-Path $f)) {
        throw "Required secret file missing: $f (do NOT pass plaintext secrets on CLI argv)"
    }
}

$argsList = @(
    "--role=standalone",
    "--dispatch=pure",
    "--node-id=$NodeId",
    "--workers=$Workers",
    "--listen=$ListenUdp",
    "--mesh-listen=$MeshListenUdp",
    "--admin-http=$AdminHttp",
    "--public-uri=$PublicUri",
    "--cluster=standalone",
    "--allowed-origins=$AllowedOrigins",
    "--require-origin=true",
    "--drain-grace-ms=30000",
    "--cluster-secret-file=$clusterSecretFile",
    "--cert-seed-file=$certSeedFile",
    "--admin-token-file=$adminTokenFile"
) -join " "

Write-Host "Registering LunaCast Windows Service (Post-MVP pure-MoonBit mode)..."
sc.exe create LunaCast binPath= "`"$BinaryPath`" $argsList" start= auto DisplayName= "LunaCast MOQT Relay & SFU"
sc.exe description LunaCast "LunaCast MOQT draft-23 Relay & SFU (pure-MoonBit --dispatch=pure)"
Write-Host "Service registered. Start via: Start-Service LunaCast"
