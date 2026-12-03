# Resolves a Build patched CEF runners option into each target's runs-on value.
#
# warpbuild is the Devolutions warpbuild runner group: Linux on
# warp-ubuntu-latest-x64-<n>x (Ubuntu 24.04) as RDM uses, and Windows on
# warp-windows-2025-vs2026-x64-<n>x (Windows Server 2025 with Visual Studio
# 2026, which Chromium 156 builds with and the Siso cache packages). The
# arm64 targets cross-compile there and also build an x64 copy of much of
# Chromium for the build's own tools, so they run on 32 vCPUs and the x64
# targets on 16, which finishes them all about when macOS does. Both macOS
# targets build on WarpBuild's Apple Silicon warp-macos-26-arm64-12x (12 vCPU,
# 28 GB); its 6x has too little disk for a CEF tree.
#
# github is the Devolutions org's larger GitHub-hosted runners RDM uses:
# ubuntu-latest-16-cores, windows-latest-16-cores and macos-26-xlarge.
#
# Every target builds in one job on either, well within six hours.
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Runners,
    [Parameter(Mandatory)][string]$Targets
)
$ErrorActionPreference = 'Stop'

if ($Runners -cnotin 'warpbuild', 'github') { throw "Unsupported runners: $Runners" }
$plan = [ordered]@{}
foreach ($target in @(ConvertFrom-Json -InputObject $Targets)) {
    $os, $arch = $target.Split('-')
    $runner = if ($Runners -ceq 'warpbuild') {
        $size = if ($arch -eq 'arm64') { 32 } else { 16 }
        $label = @{ linux = "warp-ubuntu-latest-x64-${size}x"; windows = "warp-windows-2025-vs2026-x64-${size}x"; macos = 'warp-macos-26-arm64-12x' }[$os]
        [ordered]@{ group = 'warpbuild'; labels = $label }
    } else {
        @{ linux = 'ubuntu-latest-16-cores'; windows = 'windows-latest-16-cores'; macos = 'macos-26-xlarge' }[$os]
    }
    $plan[$target] = ConvertTo-Json -InputObject $runner -Compress
}
$plan | ConvertTo-Json -Compress
