$ErrorActionPreference = 'Stop'
$dir = Join-Path $env:APPDATA 'postgresql'
$secret = Join-Path $dir 'sql-midi.password'
$passfile = Join-Path $dir 'pgpass.conf'
New-Item -ItemType Directory -Force -Path $dir | Out-Null
if (!(Test-Path $secret)) {
    $bytes = New-Object byte[] 32
    $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($bytes) } finally { $rng.Dispose() }
    [IO.File]::WriteAllText($secret,[Convert]::ToBase64String($bytes))
}
$password = [IO.File]::ReadAllText($secret)
if ($password -notmatch '^[A-Za-z0-9+/]{43}=$') { throw 'Invalid sql-midi.password' }
$entry = "127.0.0.1:5433:midi:postgres:$password"
if (!(Test-Path $passfile) -or !(Select-String -Path $passfile -SimpleMatch $entry -Quiet)) {
    if ((Test-Path $passfile) -and (Select-String -Path $passfile -Pattern '^127\.0\.0\.1:5433:midi:postgres:' -Quiet)) {
        throw 'Existing pgpass.conf entry conflicts with sql-midi.password'
    }
    [IO.File]::AppendAllText($passfile,"`r`n$entry`r`n")
}
Push-Location (Split-Path $PSScriptRoot -Parent)
try {
    docker compose up -d --wait
    if ($LASTEXITCODE) { throw 'PostgreSQL startup failed' }
    "SET password_encryption='scram-sha-256'; ALTER ROLE postgres PASSWORD '$password';" |
        docker compose exec -T db psql -Xq -U postgres -d midi -v ON_ERROR_STOP=1
    if ($LASTEXITCODE) { throw 'Database password setup failed' }
} finally {
    Pop-Location
}
