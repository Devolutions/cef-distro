param(
    [Parameter(Mandatory)][string]$Directory,
    [Parameter(Mandatory)][ValidateSet('linux-x64', 'linux-arm64', 'windows-x64', 'windows-arm64', 'macos-x64', 'macos-arm64')][string]$Target
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'build-env.ps1')
$Directory = (Resolve-Path -LiteralPath $Directory).ProviderPath
Set-CefBuildEnvironment $Directory $Target
$platform, $arch = $Target.Split('-')
$src = Join-Path $Directory 'chromium' 'src'
$ninjaName = if ($IsWindows) { 'ninja.exe' } else { 'ninja' }
$ninja = Join-Path $src 'third_party' 'ninja' $ninjaName
$targets = switch ($platform) {
    'linux' { @('cefsimple', 'chrome_sandbox') }
    'windows' { @('cefclient', 'bootstrap', 'bootstrapc') }
    'macos' { @('cefclient') }
}
Assert-CefCodecs (Join-Path $src 'out' "Release_GN_$arch")
$memoryBytes = [GC]::GetGCMemoryInfo().TotalAvailableMemoryBytes
$processorCount = [Environment]::ProcessorCount
$jobs = Get-CefNinjaJobs $memoryBytes $processorCount
Write-Host ('Ninja jobs: {0} ({1} CPUs, {2:N1} GiB memory; {3})' -f
    $jobs, $processorCount, ($memoryBytes / 1GB), "$(Get-CefMemoryReport); $(Get-CefDiskReport $Directory)")
# CEF's generated API versions header has no build edge to every source that
# includes it, such as libcef_static_unittested's: with most steps answered
# from the Siso cache, arm64 builds reached those sources before the header
# existed. A first pass builds it, and the second everything else.
$passes = @(, @('cef:make_api_versions_header')) + @(, $targets)
$name = if ($env:CEF_SISO_REAPI_ADDRESS) { 'Siso' } else { 'Ninja' }
$tool = $ninja
if ($env:CEF_SISO_REAPI_ADDRESS) {
    # Siso against a cache-only REAPI backend: every step Chromium's Siso config
    # marks remote is looked up by its full action digest (command line plus
    # the digest of every input). A hit downloads the recorded outputs; a miss
    # runs locally (remote execution is off) and uploads its result.
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot '..' 'siso' 'backend.star') `
        -Destination (Join-Path $src 'build' 'config' 'siso' 'backend_config' 'backend.star') -Force
    $env:SISO_LIMITS = 'startlocal=0'
    $sisoName = if ($IsWindows) { 'siso.exe' } else { 'siso' }
    $tool = Join-Path $src 'third_party' 'siso' 'cipd' $sisoName
}
foreach ($passTargets in $passes) {
    $arguments = @('-C', "out/Release_GN_$arch", '-j', "$jobs") + $passTargets
    if ($env:CEF_SISO_REAPI_ADDRESS) {
        $arguments = @('ninja', '-C', "out/Release_GN_$arch", '-local_jobs', "$jobs",
            "-reapi_address=$env:CEF_SISO_REAPI_ADDRESS", '-reapi_insecure', '-reapi_instance=', '-project=',
            '-re_exec_enable=false', '-re_cache_enable_write') + $passTargets
    }
    Write-Host "+ $tool $($arguments -join ' ')"
    $start = [Diagnostics.ProcessStartInfo]::new()
    $start.FileName = $tool
    $start.WorkingDirectory = $src
    $start.UseShellExecute = $false
    foreach ($argument in $arguments) { [void]$start.ArgumentList.Add($argument) }
    $process = [Diagnostics.Process]::Start($start)
    try {
        # Wait in slices so memory pressure is visible in the log while ninja runs.
        while (-not $process.WaitForExit(600000)) {
            Write-Host "[$([DateTimeOffset]::UtcNow.ToString('u'))] $(Get-CefMemoryReport); $(Get-CefDiskReport $Directory)"
        }
        if ($process.ExitCode -ne 0) {
            throw "$name failed with exit code $($process.ExitCode)"
        }
    } finally {
        $process.Dispose()
    }
}
Write-Host 'Build complete.'
