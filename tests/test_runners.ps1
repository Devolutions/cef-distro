$ErrorActionPreference = 'Stop'
$script = Join-Path (Split-Path $PSScriptRoot -Parent) 'scripts' 'runners.ps1'
$all = '["linux-x64","linux-arm64","windows-x64","windows-arm64","macos-x64","macos-arm64"]'

function Assert-Equal($Actual, $Expected) {
    if ($Actual -cne $Expected) { throw "Expected $Expected, got $Actual" }
}
function Assert-Target($Plan, $Target, $Runner, $Minutes, $Timeout, $MemoryLimit) {
    Assert-Equal $Plan.$Target.runner $Runner
    Assert-Equal $Plan.$Target.ninja_memory_limit $MemoryLimit
    Assert-Equal $Plan.$Target.stage_minutes $Minutes
    Assert-Equal $Plan.$Target.timeout_minutes $Timeout
}

$free = & $script -Runners github_free -Targets $all | ConvertFrom-Json
Assert-Target $free 'linux-arm64' '"ubuntu-24.04"' '280' '355' 'true'
Assert-Target $free 'windows-arm64' '"windows-2025"' '280' '355' 'true'
Assert-Target $free 'macos-x64' '"macos-26"' '280' '355' 'true'

$large = & $script -Runners github_large -Targets $all | ConvertFrom-Json
Assert-Target $large 'linux-arm64' '"ubuntu-latest-16-cores"' '280' '355' 'false'
Assert-Target $large 'windows-x64' '"windows-latest-16-cores"' '280' '355' 'false'
Assert-Target $large 'macos-arm64' '"macos-26-xlarge"' '280' '355' 'false'

$warp = & $script -Runners warpbuild_16x -Targets $all | ConvertFrom-Json
Assert-Target $warp 'linux-arm64' '{"group":"warpbuild","labels":"warp-ubuntu-latest-x64-16x"}' '600' '690' 'false'
Assert-Target $warp 'windows-x64' '{"group":"warpbuild","labels":"warp-windows-2025-x64-16x"}' '600' '690' 'false'
Assert-Target $warp 'macos-arm64' '{"group":"warpbuild","labels":"warp-macos-26-arm64-12x"}' '600' '690' 'false'

$small = & $script -Runners warpbuild_8x -Targets '["windows-arm64","macos-x64"]' -StageMinutes 30 | ConvertFrom-Json
Assert-Target $small 'windows-arm64' '{"group":"warpbuild","labels":"warp-windows-2025-x64-8x"}' '30' '120' 'false'
Assert-Target $small 'macos-x64' '{"group":"warpbuild","labels":"warp-macos-26-arm64-12x"}' '30' '120' 'false'
Assert-Equal (& $script -Runners warpbuild_32x -Targets '["linux-x64"]' | ConvertFrom-Json).'linux-x64'.runner `
    '{"group":"warpbuild","labels":"warp-ubuntu-latest-x64-32x"}'

$balanced = & $script -Runners warpbuild_balanced -Targets $all | ConvertFrom-Json
Assert-Target $balanced 'linux-x64' '{"group":"warpbuild","labels":"warp-ubuntu-latest-x64-16x"}' '600' '690' 'false'
Assert-Target $balanced 'linux-arm64' '{"group":"warpbuild","labels":"warp-ubuntu-latest-x64-32x"}' '600' '690' 'false'
Assert-Target $balanced 'windows-x64' '{"group":"warpbuild","labels":"warp-windows-2025-x64-16x"}' '600' '690' 'false'
Assert-Target $balanced 'windows-arm64' '{"group":"warpbuild","labels":"warp-windows-2025-x64-32x"}' '600' '690' 'false'
Assert-Target $balanced 'macos-x64' '{"group":"warpbuild","labels":"warp-macos-26-arm64-12x"}' '600' '690' 'false'
Assert-Target $balanced 'macos-arm64' '{"group":"warpbuild","labels":"warp-macos-26-arm64-12x"}' '600' '690' 'false'

foreach ($case in @(
        @{ Runners = 'warpbuild_4x'; Minutes = ''; Expected = 'Unsupported runners: warpbuild_4x' },
        @{ Runners = 'warpbuild_balancedx'; Minutes = ''; Expected = 'Unsupported runners: warpbuild_balancedx' },
        @{ Runners = 'github_free'; Minutes = '0'; Expected = 'Invalid stage minutes: 0' })) {
    try { & $script -Runners $case.Runners -Targets '["linux-x64"]' -StageMinutes $case.Minutes; throw 'no error' } catch {
        if ($_.Exception.Message -ne $case.Expected) { throw "Expected '$($case.Expected)', got '$($_.Exception.Message)'" }
    }
}
Write-Host 'runners tests passed'
