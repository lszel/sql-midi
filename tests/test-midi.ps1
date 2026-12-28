$ErrorActionPreference = 'Stop'
Push-Location (Split-Path $PSScriptRoot -Parent)
try {
    docker compose up -d --wait
    if ($LASTEXITCODE) { throw 'PostgreSQL startup failed' }
    $wav = @'
BEGIN;
INSERT INTO midi_notes
SELECT 'demo',* FROM (VALUES
 (0,1000,60,75,1,1),(0,1000,64,70,1,1),(0,1000,67,70,1,1),(0,2000,36,95,2,2),
 (250,250,72,95,3,3),(500,250,74,95,3,3),(750,500,76,95,3,3),
 (1000,1000,57,75,1,1),(1000,1000,60,70,1,1),(1000,1000,65,70,1,1),
 (1250,500,77,95,3,3),(1750,250,76,95,3,3),
 (2000,1000,43,95,2,2),(2000,1000,59,75,1,1),(2000,1000,62,70,1,1),
 (2000,1000,67,70,1,1),(2000,500,74,95,3,3),(2500,500,71,95,3,3),
 (3000,1000,36,95,2,2),(3000,1000,60,75,1,1),(3000,1000,64,70,1,1),
 (3000,1000,67,70,1,1),(3000,1000,72,95,3,3)) notes;
CALL generate_frequencies('demo');
SELECT encode(midi_wav('demo'),'base64');
ROLLBACK;
'@ | docker compose exec -T db psql -XqAt -U postgres -d midi -v ON_ERROR_STOP=1 -f /midi/sql/midi.sql -f -
    if ($LASTEXITCODE -or !$wav) { throw 'Demo rendering failed' }
    & .\scripts\audio.ps1 -Base64 ($wav -join '')
} finally {
    Pop-Location
}
