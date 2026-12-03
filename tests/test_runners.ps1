$ErrorActionPreference = 'Stop'
$script = Join-Path (Split-Path $PSScriptRoot -Parent) 'scripts' 'runners.ps1'
$all = '["linux-x64","linux-arm64","windows-x64","windows-arm64","macos-x64","macos-arm64"]'

function Assert-Equal($Actual, $Expected) {
    if ($Actual -cne $Expected) { throw "Expected $Expected, got $Actual" }
}

$warp = & $script -Runners warpbuild -Targets $all | ConvertFrom-Json
Assert-Equal $warp.'linux-x64' '{"group":"warpbuild","labels":"warp-ubuntu-latest-x64-16x"}'
Assert-Equal $warp.'linux-arm64' '{"group":"warpbuild","labels":"warp-ubuntu-latest-x64-32x"}'
Assert-Equal $warp.'windows-x64' '{"group":"warpbuild","labels":"warp-windows-2025-vs2026-x64-16x"}'
Assert-Equal $warp.'windows-arm64' '{"group":"warpbuild","labels":"warp-windows-2025-vs2026-x64-32x"}'
Assert-Equal $warp.'macos-x64' '{"group":"warpbuild","labels":"warp-macos-26-arm64-12x"}'
Assert-Equal $warp.'macos-arm64' '{"group":"warpbuild","labels":"warp-macos-26-arm64-12x"}'

$github = & $script -Runners github -Targets $all | ConvertFrom-Json
Assert-Equal $github.'linux-arm64' '"ubuntu-latest-16-cores"'
Assert-Equal $github.'windows-x64' '"windows-latest-16-cores"'
Assert-Equal $github.'macos-arm64' '"macos-26-xlarge"'

Assert-Equal (@((& $script -Runners github -Targets '["windows-arm64"]' | ConvertFrom-Json).PSObject.Properties.Name) -join ',') 'windows-arm64'

foreach ($runners in 'github_free', 'warpbuild_16x', 'Warpbuild') {
    try { & $script -Runners $runners -Targets '["linux-x64"]'; throw 'no error' } catch {
        if ($_.Exception.Message -ne "Unsupported runners: $runners") { throw "Expected rejection of $runners, got '$($_.Exception.Message)'" }
    }
}
Write-Host 'runners tests passed'
