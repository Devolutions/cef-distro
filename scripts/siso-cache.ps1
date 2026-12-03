# Runs the job's Siso cache on Windows, where bazel-remote (scripts/siso-cache.sh)
# has no build: Buildbarn bb-storage, a cache-only REAPI server, bound to
# localhost so only this job reaches it (no TLS or auth). Its storage is a few
# fixed-size files in a directory the workflow restores from and saves to the
# WarpBuild cache; once they fill, bb-storage drops the least recently used
# entries.
#
# Usage: siso-cache.ps1 start <dir> <restored: true|false>
#        siso-cache.ps1 stop <dir>
[CmdletBinding()]
param(
    [Parameter(Mandatory, Position = 0)][ValidateSet('start', 'stop')][string]$Mode,
    [Parameter(Mandatory, Position = 1)][string]$Directory,
    [Parameter(Position = 2)][string]$Restored = 'false'
)
$ErrorActionPreference = 'Stop'

$work = Join-Path $env:RUNNER_TEMP 'bb-storage'
$server = Join-Path $work 'bb_storage.exe'
$pidFile = Join-Path $work 'bb_storage.pid'
$address = '127.0.0.1:9092'

function Write-CacheSize {
    $bytes = (Get-ChildItem -LiteralPath $Directory -Recurse -File | Measure-Object Length -Sum).Sum
    Write-Host ('{0}: {1:N1} GiB' -f $Directory, ($bytes / 1GB))
}

function Write-ServerLog {
    Get-ChildItem -LiteralPath $work -Filter '*.log' | Where-Object Length -gt 0 | ForEach-Object {
        Write-Host "== $($_.Name)"
        Get-Content -LiteralPath $_.FullName -Tail 30 | Out-Host
    }
}

if ($Mode -eq 'stop') {
    if (-not (Test-Path -LiteralPath $pidFile)) { return }
    $process = Get-Process -Id (Get-Content -LiteralPath $pidFile) -ErrorAction SilentlyContinue
    if ($process) {
        # bb-storage records which entries its files hold 5 s after the last
        # write (minimumEpochInterval below), and Windows has no signal to ask it
        # to stop cleanly, so wait that out and then end it.
        Start-Sleep -Seconds 15
        Stop-Process -Id $process.Id -Force
        $process.WaitForExit(60000) | Out-Null
    }
    Write-CacheSize
    Write-ServerLog
    return
}

New-Item -ItemType Directory -Force -Path $Directory, $work | Out-Null
if ($Restored -ne 'true') {
    Write-Host '::notice::Starting from an empty Siso cache'
    Get-ChildItem -LiteralPath $Directory -Force | Remove-Item -Recurse -Force
}
Write-CacheSize
# The release Buildbarn's own bb-deployments pins.
Invoke-WebRequest -Uri 'https://github.com/buildbarn/bb-storage/releases/download/20261102T091443Z-ca3d8b4/bb_storage.windows_amd64.exe' `
    -OutFile $server -TimeoutSec 300
if ((Get-FileHash -LiteralPath $server -Algorithm SHA256).Hash -ne 'A5CD44F923BBE52936B9E1DD76DA9EF83C277BCC6D990FA935D4D5C85356F343') {
    throw 'bb-storage checksum mismatch'
}

$data = $Directory -replace '\\', '/'
function Get-LocalStore([string]$Name, [long]$KeyMapBytes, [long]$BlockBytes, [int]$NewBlocks, [string]$Extra) {
    New-Item -ItemType Directory -Force -Path "$data/$Name/persistent_state" | Out-Null
    @"
{ 'local': {
    keyLocationMap: { onBlockDevice: { file: { path: '$data/$Name/key_location_map', sizeBytes: $KeyMapBytes } },
      maximumGetAttempts: 16, maximumPutAttempts: 64 },
    oldBlocks: 8, currentBlocks: 24, newBlocks: $NewBlocks,
    blocksOnBlockDevice: { source: { file: { path: '$data/$Name/blocks', sizeBytes: $BlockBytes } }, spareBlocks: 3 },
    persistent: { stateDirectoryPath: '$data/$Name/persistent_state', minimumEpochInterval: '5s' },
    $Extra
} }
"@
}
# A CEF build's outputs take about 6 to 9 GB uncompressed (the Linux and macOS
# caches save as about 2 GB compressed), so 12 GB holds one version and much of
# the next. bb-storage creates these files at their full size.
$cas = Get-LocalStore 'cas' 256MB 12GB 3 'chunkingParameters: { minChunkSizeBytes: 256 * 1024, horizonSizeBytes: 8 * 256 * 1024 },'
$casMap = Get-LocalStore 'cas-chunks' 8MB 64MB 1 ''
$ac = Get-LocalStore 'ac' 16MB 512MB 1 ''
$fsac = Get-LocalStore 'fsac' 1MB 20MB 1 ''
$config = Join-Path $work 'storage.jsonnet'
@"
{
  grpcServers: [{ listenAddresses: ['$address'], authenticationPolicy: { allow: {} } }],
  maximumMessageSizeBytes: 16 * 1024 * 1024,
  contentAddressableStorageServer: {
    contentAddressableStorage: { chunkStorage: $cas, chunkMappingStorage: $casMap },
    getAuthorizer: { allow: {} }, putAuthorizer: { allow: {} }, findMissingAuthorizer: { allow: {} },
    maximumChunkCount: 100000,
  },
  actionCache: { backend: $ac, getAuthorizer: { allow: {} }, putAuthorizer: { allow: {} } },
  fileSystemAccessCache: { backend: $fsac, getAuthorizer: { allow: {} }, putAuthorizer: { allow: {} } },
}
"@ | Set-Content -LiteralPath $config

$process = Start-Process -FilePath $server -ArgumentList "`"$config`"" -PassThru -WindowStyle Hidden `
    -RedirectStandardOutput (Join-Path $work 'stdout.log') -RedirectStandardError (Join-Path $work 'stderr.log')
Set-Content -LiteralPath $pidFile -Value $process.Id
$host_, $port = $address.Split(':')
$started = [Diagnostics.Stopwatch]::StartNew()
while ($true) {
    if ($process.HasExited) { Write-ServerLog; throw "bb-storage exited with code $($process.ExitCode)" }
    try {
        [Net.Sockets.TcpClient]::new($host_, [int]$port).Dispose()
        break
    } catch {
        if ($started.Elapsed.TotalMinutes -gt 5) { Write-ServerLog; throw 'bb-storage did not start listening' }
        Start-Sleep -Milliseconds 500
    }
}
Write-Host ('bb-storage listening on {0} after {1:N1} s' -f $address, $started.Elapsed.TotalSeconds)
"CEF_SISO_REAPI_ADDRESS=$address" >> $env:GITHUB_ENV
