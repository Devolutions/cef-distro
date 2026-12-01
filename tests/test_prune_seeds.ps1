$ErrorActionPreference = 'Stop'
$script = Join-Path (Split-Path $PSScriptRoot -Parent) 'scripts' 'prune-seeds.ps1'

function Assert-Equal($Actual, $Expected) {
    if ($Actual -cne $Expected) { throw "Expected '$Expected', got '$Actual'" }
}
function Artifact($Id, $Name, $Created, $Expired = $false) {
    @{ id = $Id; name = $Name; created_at = $Created; expired = $Expired; size_in_bytes = 13GB; workflow_run = @{ id = $Id * 10 } }
}

$artifacts = ConvertTo-Json -Depth 3 -InputObject @(
    (Artifact 1 'seed-linux-x64' '2026-11-01T00:00:00Z'),
    (Artifact 2 'seed-linux-x64' '2026-11-10T00:00:00Z' $true),
    (Artifact 3 'seed-linux-x64' '2026-11-20T00:00:00Z'),
    (Artifact 4 'seed-linux-x64' '2026-12-01T00:00:00Z'),
    # A build that finished after the kept seed was uploaded keeps its seed.
    (Artifact 5 'seed-linux-x64' '2026-12-02T00:00:00Z'),
    # Other targets and prefix matches are never touched.
    (Artifact 6 'seed-linux-arm64' '2026-11-01T00:00:00Z'),
    (Artifact 7 'seed-linux-x64-old' '2026-11-01T00:00:00Z'))

Assert-Equal ((& $script -Target linux-x64 -Keep 4 -ArtifactsJson $artifacts -DryRun 6>$null) -join ',') '1,3'
Assert-Equal ((& $script -Target linux-x64 -Keep 1 -ArtifactsJson $artifacts -DryRun 6>$null) -join ',') ''
Assert-Equal ((& $script -Target linux-arm64 -Keep 6 -ArtifactsJson $artifacts -DryRun 6>$null) -join ',') ''

try { & $script -Target linux-x64 -Keep 6 -ArtifactsJson $artifacts -DryRun 6>$null; throw 'no error' } catch {
    Assert-Equal $_.Exception.Message 'Seed artifact 6 is not a seed-linux-x64 artifact'
}
Write-Host 'prune seeds tests passed'
