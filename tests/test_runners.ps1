$ErrorActionPreference = 'Stop'
$script = Join-Path (Split-Path $PSScriptRoot -Parent) 'scripts' 'runners.ps1'
$all = '["linux-x64","linux-arm64","windows-x64","windows-arm64","macos-x64","macos-arm64"]'

function Assert-Equal($Actual, $Expected) {
    if ($Actual -cne $Expected) { throw "Expected $Expected, got $Actual" }
}
function Assert-Target($Plan, $Target, $Runner, $Minutes, $Timeout) {
    Assert-Equal $Plan.$Target.runner $Runner
    Assert-Equal $Plan.$Target.stage_minutes $Minutes
    Assert-Equal $Plan.$Target.timeout_minutes $Timeout
}

$free = & $script -Runners github_free -Targets $all | ConvertFrom-Json
Assert-Target $free 'linux-arm64' '"ubuntu-24.04"' '280' '355'
Assert-Target $free 'windows-arm64' '"windows-2025"' '280' '355'
Assert-Target $free 'macos-x64' '"macos-26"' '280' '355'

$warp = & $script -Runners warpbuild_16x -Targets $all | ConvertFrom-Json
Assert-Target $warp 'linux-arm64' '{"group":"warpbuild","labels":"warp-ubuntu-latest-x64-16x"}' '600' '690'
Assert-Target $warp 'windows-x64' '{"group":"warpbuild","labels":"warp-windows-latest-x64-16x"}' '600' '690'
Assert-Target $warp 'macos-arm64' '"macos-26"' '280' '355'

$small = & $script -Runners warpbuild_8x -Targets '["windows-arm64","macos-x64"]' -StageMinutes 30 | ConvertFrom-Json
Assert-Target $small 'windows-arm64' '{"group":"warpbuild","labels":"warp-windows-latest-x64-8x"}' '30' '120'
Assert-Target $small 'macos-x64' '"macos-26"' '30' '355'
Assert-Equal (& $script -Runners warpbuild_32x -Targets '["linux-x64"]' | ConvertFrom-Json).'linux-x64'.runner `
    '{"group":"warpbuild","labels":"warp-ubuntu-latest-x64-32x"}'

foreach ($case in @(
        @{ Runners = 'warpbuild_4x'; Minutes = ''; Expected = 'Unsupported runners: warpbuild_4x' },
        @{ Runners = 'github_free'; Minutes = '0'; Expected = 'Invalid stage minutes: 0' })) {
    try { & $script -Runners $case.Runners -Targets '["linux-x64"]' -StageMinutes $case.Minutes; throw 'no error' } catch {
        if ($_.Exception.Message -ne $case.Expected) { throw "Expected '$($case.Expected)', got '$($_.Exception.Message)'" }
    }
}
Write-Host 'runners tests passed'
