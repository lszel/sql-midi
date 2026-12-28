param(
    [Parameter(Position=0)][string]$Path,
    [ValidateRange(0,2147483647)][int]$LimitMs = 0,
    [switch]$SkipImport,
    [switch]$ForceRender
)
$ErrorActionPreference = 'Stop'
if (!$PSBoundParameters.ContainsKey('Path')) { $Path = "$PSScriptRoot\examples\DEPECHE MODE.Never let me down again.mid" }
$file = (Get-Item -LiteralPath $Path).FullName
$root = $PSScriptRoot + '\'
if (!$file.StartsWith($root,[StringComparison]::OrdinalIgnoreCase)) {
    throw "Place the MIDI file under $root"
}
$song = '/midi/' + $file.Substring($root.Length).Replace('\','/')
Push-Location $PSScriptRoot
try {
    docker compose up -d --wait
    if ($LASTEXITCODE) { throw 'PostgreSQL startup failed' }
    $client = '-v','ON_ERROR_STOP=1','-v',"song=$song"
    if ($SkipImport -and $ForceRender) { throw 'Choose either SkipImport or ForceRender' }
    $client += '-qAt','-v',"preview=$LimitMs",'-v',"skip=$($SkipImport.IsPresent)",'-v',"force=$($ForceRender.IsPresent)"
    if (!$SkipImport) { $client += '-f','/midi/sql/midi.sql' }
    $wav = docker compose exec -T -e PGOPTIONS=-cclient_min_messages=warning db psql -X -U postgres -d midi @client -f /midi/sql/play.sql
    if ($LASTEXITCODE -or !$wav) { throw "No rendered audio for $song" }
    & .\scripts\audio.ps1 -Base64 ($wav -join '')
} finally {
    Pop-Location
}
