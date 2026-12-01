$ErrorActionPreference = 'Stop'
$script = Join-Path (Split-Path $PSScriptRoot -Parent) 'scripts' 'targets.ps1'
$all = '["linux-x64","linux-arm64","windows-x64","windows-arm64","macos-x64","macos-arm64"]'

function Assert-Equal($Actual, $Expected) {
    if ($Actual -cne $Expected) { throw "Expected $Expected, got $Actual" }
}

# A JSON list, as a calling workflow passes it, comes back in canonical order.
Assert-Equal (& $script -Targets $all) $all
Assert-Equal (& $script -Targets '["macos-arm64","windows-x64","windows-x64"]') '["windows-x64","macos-arm64"]'

# The dispatch form's boxes: every ticked platform for every ticked architecture.
Assert-Equal (& $script) $all
Assert-Equal (& $script -Linux true -Windows true -MacOS true -X64 true -Arm64 true) $all
Assert-Equal (& $script -MacOS false) '["linux-x64","linux-arm64","windows-x64","windows-arm64"]'
Assert-Equal (& $script -X64 false) '["linux-arm64","windows-arm64","macos-arm64"]'
Assert-Equal (& $script -Linux false -MacOS false -Arm64 false) '["windows-x64"]'

foreach ($case in @(
        @{ Arguments = @{ Targets = '[]' }; Expected = 'No targets selected' },
        @{ Arguments = @{ Targets = '["linux-x86"]' }; Expected = 'Unsupported target: linux-x86' },
        @{ Arguments = @{ X64 = 'false'; Arm64 = 'false' }; Expected = 'No targets selected' },
        @{ Arguments = @{ Linux = 'yes' }; Expected = 'Invalid linux value: yes' })) {
    $arguments = $case.Arguments
    try { & $script @arguments; throw 'no error' } catch {
        if ($_.Exception.Message -ne $case.Expected) { throw "Expected '$($case.Expected)', got '$($_.Exception.Message)'" }
    }
}
Write-Host 'targets tests passed'
