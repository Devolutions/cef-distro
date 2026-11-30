# Resolves a Build patched CEF runners option into each target's runs-on value
# and the stage timing for those runners.
#
# github_free is the GitHub free tier's hosted runners: six-hour jobs, so
# stages build 280 minutes by default. warpbuild_<n>x are the <n>-vCPU x64
# runners of the Devolutions warpbuild runner group, on the same images as the
# hosted ones (the arm64 targets cross-compile there too). Their jobs are not
# held to six hours, so a stage builds 600 minutes by default and most targets
# finish in one. WarpBuild macOS runners are Apple Silicon in 6 and 12 vCPU
# sizes only, and the 6 vCPU one has 120 GB of disk, too little for a Chromium
# tree, so every warpbuild option builds macOS on the 12 vCPU runner.
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Runners,
    [Parameter(Mandatory)][string]$Targets,
    # Empty for the default of the runners option.
    [string]$StageMinutes = ''
)
$ErrorActionPreference = 'Stop'

function Get-Runner([string]$Target) {
    if ($Runners -ceq 'github_free') {
        return @{ linux = 'ubuntu-24.04'; windows = 'windows-2025'; macos = 'macos-26' }[$Target.Split('-')[0]]
    }
    if ($Runners -cmatch '^warpbuild_(8|16|32)x$') {
        $size = $Matches[1]
        $label = @{
            linux = "warp-ubuntu-2404-x64-${size}x"
            windows = "warp-windows-2025-x64-${size}x"
            macos = 'warp-macos-26-arm64-12x'
        }[$Target.Split('-')[0]]
        return [ordered]@{ group = 'warpbuild'; labels = $label }
    }
    throw "Unsupported runners: $Runners"
}

$hosted = $Runners -ceq 'github_free'
if ($StageMinutes -eq '') { $StageMinutes = if ($hosted) { '280' } else { '600' } }
if ($StageMinutes -notmatch '^[1-9][0-9]{0,3}$') { throw "Invalid stage minutes: $StageMinutes" }
# After the deadline a stage still saves its tree, or packages the build and
# saves its seed. Hosted jobs cannot run past six hours.
$timeout = if ($hosted) { 355 } else { [int]$StageMinutes + 90 }
$map = [ordered]@{}
foreach ($target in @(ConvertFrom-Json -InputObject $Targets)) {
    $map[$target] = ConvertTo-Json -InputObject (Get-Runner $target) -Compress
}
[ordered]@{
    runners = $map
    stage_minutes = $StageMinutes
    timeout_minutes = "$timeout"
} | ConvertTo-Json -Compress
