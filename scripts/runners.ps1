# Resolves a Build patched CEF runners option into each target's runs-on value
# and stage timing.
#
# github_free is the GitHub free tier's hosted runners: six-hour jobs, so
# stages build 280 minutes by default, and ninja jobs are limited by memory
# for the 7 GB macOS runner. github_large is the Devolutions org's larger
# GitHub-hosted runners RDM uses (ubuntu-latest-16-cores, windows-latest-16-cores,
# macos-26-xlarge), still six-hour jobs, with ninja's default job count.
# warpbuild_<n>x are the <n>-vCPU x64
# runners of the Devolutions warpbuild runner group: warp-ubuntu-latest-x64-<n>x
# (Ubuntu 24.04) as RDM uses, and warp-windows-2025-x64-<n>x (Windows Server 2025
# with Visual Studio 2022, matching the hosted windows-2025; warp-windows-latest
# is Server 2022); the arm64 targets cross-compile there too. Both macOS targets build on WarpBuild's Apple Silicon
# warp-macos-26-arm64-12x (12 vCPU, 28 GB) whatever the size, since its 6x has
# too little disk for a CEF tree. warpbuild_balanced builds the arm64 Linux and
# Windows targets, which compile a second, x64 copy of much of Chromium for the
# build's own tools, on 32x and the x64 ones on 16x, so they all finish about
# when macos-x64 does on the 12x. WarpBuild jobs are not held to six hours, so a
# stage builds 600 minutes by default and most targets finish in one.
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Runners,
    [Parameter(Mandatory)][string]$Targets,
    # Empty for the default of each target's runner.
    [string]$StageMinutes = ''
)
$ErrorActionPreference = 'Stop'

if ($Runners -cnotmatch '^(github_free|github_large|warpbuild_((8|16|32)x|balanced))$') { throw "Unsupported runners: $Runners" }
$warpSize = $Matches[2]
if ($StageMinutes -ne '' -and $StageMinutes -notmatch '^[1-9][0-9]{0,3}$') { throw "Invalid stage minutes: $StageMinutes" }

$plan = [ordered]@{}
foreach ($target in @(ConvertFrom-Json -InputObject $Targets)) {
    $os, $arch = $target.Split('-')
    $size = if ($warpSize -ceq 'balanced') { if ($arch -eq 'arm64') { '32' } else { '16' } } else { $warpSize -replace 'x$' }
    $label = if ($warpSize) {
        @{ linux = "warp-ubuntu-latest-x64-${size}x"; windows = "warp-windows-2025-x64-${size}x"; macos = 'warp-macos-26-arm64-12x' }[$os]
    }
    if ($label) {
        $runner = [ordered]@{ group = 'warpbuild'; labels = $label }
        $minutes = if ($StageMinutes) { $StageMinutes } else { '600' }
        # After the deadline a stage still saves its tree, or packages the
        # build and saves its seed.
        $timeout = [int]$minutes + 90
    } else {
        $runner = if ($Runners -ceq 'github_large') {
            @{ linux = 'ubuntu-latest-16-cores'; windows = 'windows-latest-16-cores'; macos = 'macos-26-xlarge' }[$os]
        } else {
            @{ linux = 'ubuntu-24.04'; windows = 'windows-2025'; macos = 'macos-26' }[$os]
        }
        $minutes = if ($StageMinutes) { $StageMinutes } else { '280' }
        # Hosted jobs cannot run past six hours.
        $timeout = 355
    }
    $plan[$target] = [ordered]@{
        runner = ConvertTo-Json -InputObject $runner -Compress
        # Only the free hosted runners are short of memory for ninja's default.
        ninja_memory_limit = if ($runner -in 'ubuntu-24.04', 'windows-2025', 'macos-26') { 'true' } else { 'false' }
        stage_minutes = $minutes
        timeout_minutes = "$timeout"
    }
}
$plan | ConvertTo-Json -Compress
