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
$memoryBytes = [GC]::GetGCMemoryInfo().TotalAvailableMemoryBytes
$processorCount = [Environment]::ProcessorCount
$jobs = Get-CefNinjaJobs $memoryBytes $processorCount
Write-Host ('Ninja jobs: {0} ({1} CPUs, {2:N1} GiB memory; {3})' -f
    $jobs, $processorCount, ($memoryBytes / 1GB), "$(Get-CefMemoryReport); $(Get-CefDiskReport $Directory)")
$arguments = @('-C', "out/Release_GN_$arch", '-j', "$jobs") + $targets
Write-Host "+ $ninja $($arguments -join ' ')"
$start = [Diagnostics.ProcessStartInfo]::new()
$start.FileName = $ninja
$start.WorkingDirectory = $src
$start.UseShellExecute = $false
foreach ($argument in $arguments) { [void]$start.ArgumentList.Add($argument) }
$process = [Diagnostics.Process]::Start($start)
try {
    # Wait in slices so memory pressure is visible in the log while ninja runs.
    while (-not $process.WaitForExit(600000)) {
        Write-Host "[$([DateTimeOffset]::UtcNow.ToString('u'))] $(Get-CefMemoryReport); $(Get-CefDiskReport $Directory)"
    }
    if ($process.ExitCode -ne 0) { throw "Ninja failed with exit code $($process.ExitCode)" }
    Write-Host 'Build complete.'
} finally {
    $process.Dispose()
}
