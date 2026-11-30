$ErrorActionPreference = 'Stop'
$script = Join-Path (Split-Path $PSScriptRoot -Parent) 'scripts' 'runners.ps1'
$all = '["linux-x64","linux-arm64","windows-x64","windows-arm64","macos-x64","macos-arm64"]'

function Assert-Equal($Actual, $Expected) {
    if ($Actual -cne $Expected) { throw "Expected $Expected, got $Actual" }
}

$free = & $script -Runners github_free -Targets $all | ConvertFrom-Json
Assert-Equal $free.stage_minutes '280'
Assert-Equal $free.timeout_minutes '355'
Assert-Equal $free.runners.'linux-arm64' '"ubuntu-24.04"'
Assert-Equal $free.runners.'windows-arm64' '"windows-2025"'
Assert-Equal $free.runners.'macos-x64' '"macos-26"'

$warp = & $script -Runners warpbuild_16x -Targets $all | ConvertFrom-Json
Assert-Equal $warp.stage_minutes '600'
Assert-Equal $warp.timeout_minutes '690'
Assert-Equal $warp.runners.'linux-arm64' '{"group":"warpbuild","labels":"warp-ubuntu-2404-x64-16x"}'
Assert-Equal $warp.runners.'windows-x64' '{"group":"warpbuild","labels":"warp-windows-2025-x64-16x"}'
Assert-Equal $warp.runners.'macos-arm64' '{"group":"warpbuild","labels":"warp-macos-26-arm64-12x"}'

$small = & $script -Runners warpbuild_8x -Targets '["windows-arm64"]' -StageMinutes 30 | ConvertFrom-Json
Assert-Equal $small.stage_minutes '30'
Assert-Equal $small.timeout_minutes '120'
Assert-Equal $small.runners.'windows-arm64' '{"group":"warpbuild","labels":"warp-windows-2025-x64-8x"}'
Assert-Equal (& $script -Runners warpbuild_32x -Targets '["linux-x64"]' | ConvertFrom-Json).runners.'linux-x64' `
    '{"group":"warpbuild","labels":"warp-ubuntu-2404-x64-32x"}'
Assert-Equal (& $script -Runners github_free -Targets '["linux-x64"]' -StageMinutes 30 | ConvertFrom-Json).timeout_minutes '355'

foreach ($case in @(
        @{ Runners = 'warpbuild_4x'; Minutes = ''; Expected = 'Unsupported runners: warpbuild_4x' },
        @{ Runners = 'github_free'; Minutes = '0'; Expected = 'Invalid stage minutes: 0' })) {
    try { & $script -Runners $case.Runners -Targets '["linux-x64"]' -StageMinutes $case.Minutes; throw 'no error' } catch {
        if ($_.Exception.Message -ne $case.Expected) { throw "Expected '$($case.Expected)', got '$($_.Exception.Message)'" }
    }
}
Write-Host 'runners tests passed'
