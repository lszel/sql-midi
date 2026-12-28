$ErrorActionPreference = 'Stop'
$client = "$env:LOCALAPPDATA\pg-midi\pgsql\bin\psql.exe"
if (!(Test-Path $client)) { $client = (Get-Command psql.exe -ErrorAction Stop).Source }
& $client -X -w -h 127.0.0.1 -p 5433 -U postgres -d midi @args
if ($LASTEXITCODE) { throw "psql failed ($LASTEXITCODE)" }
