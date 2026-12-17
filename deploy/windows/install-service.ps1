# Post-MVP Extension Slot: Windows Server Service Registration Template for LunaCast
# Verified primary production targets are Linux and macOS; adapt once MSVC native CI is enabled.
#Requires -RunAsAdministrator

param(
    [string]$BinaryPath = "C:\Program Files\LunaCast\lunacast.exe",
    [string]$SecretsDir = "C:\ProgramData\LunaCast\secrets",
    [int]$NodeId = 1,
    [int]$Workers = 1,
    [string]$ListenUdp = "0.0.0.0:4433",
    [string]$RevocationFile = "C:\ProgramData\LunaCast\state\revocations.log",
    [string]$AdminHttp = "127.0.0.1:8080",
    [string]$PublicUri = "https://meet.example.com:4433/moq",
    [string]$AllowedOrigins = "https://meet.example.com"
)

$ErrorActionPreference = "Stop"

if (-not (Test-Path $BinaryPath)) {
    throw "LunaCast binary not found at $BinaryPath"
}

$clusterSecretFile = Join-Path $SecretsDir "cluster-secret"
$certSeedFile      = Join-Path $SecretsDir "cert-seed"
$adminTokenFile    = Join-Path $SecretsDir "admin-token"
$metricsTokenFile  = Join-Path $SecretsDir "metrics-token"
$verificationKey   = Join-Path $SecretsDir "auth-jwt-ed25519-pub"

foreach ($f in @($clusterSecretFile, $certSeedFile, $adminTokenFile, $metricsTokenFile, $verificationKey, $RevocationFile)) {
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
    "--revocation-file=$RevocationFile",
    "--auto-room-catalog=true",
    "--ws-listen=127.0.0.1:8443",
    "--auth-issuer=$AllowedOrigins",
    "--auth-audience=$PublicUri",
    "--auth-required-root=room",
    "--max-rooms-per-node=32",
    "--max-participants-per-room=32",
    "--max-client-connections=256",
    "--max-publish-ops-per-track=120",
    "--max-ingress-bps=12000000",
    "--enable-debug-http=false",
    "--auth-jwt-ed25519-pub-file=$verificationKey",
    "--metrics-token-file=$metricsTokenFile",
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
