# Deletes the seed-<target> artifacts older than the one just uploaded. An
# incremental build only ever updates the newest seed, and each seed is about
# 13 GB kept for 30 days, so older ones only cost storage. Seeds newer than the
# kept one (from a build that finished meanwhile) are left alone.
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Target,
    # The artifact ID of the seed just uploaded.
    [Parameter(Mandatory)][long]$Keep,
    # The repository's artifacts as JSON instead of the GitHub API (tests).
    [string]$ArtifactsJson,
    # List what would be deleted without deleting it.
    [switch]$DryRun
)
$ErrorActionPreference = 'Stop'

$name = "seed-$Target"
$artifacts = if ($ArtifactsJson) {
    @(ConvertFrom-Json -InputObject $ArtifactsJson)
} else {
    @(gh api --paginate "repos/$env:GITHUB_REPOSITORY/actions/artifacts?name=$name&per_page=100" --jq '.artifacts[]' |
        ForEach-Object { ConvertFrom-Json -InputObject $_ })
    if ($LASTEXITCODE -ne 0) { throw "Listing $name artifacts failed" }
}
$artifacts = @($artifacts | Where-Object { $_.name -ceq $name })
$kept = $artifacts | Where-Object { $_.id -eq $Keep }
if (-not $kept) { throw "Seed artifact $Keep is not a $name artifact" }

$older = @($artifacts | Where-Object {
        $_.id -ne $Keep -and -not $_.expired -and
        # ConvertFrom-Json may already have made these DateTime values.
        [DateTimeOffset]$_.created_at -lt [DateTimeOffset]$kept.created_at
    } | Sort-Object created_at)
foreach ($artifact in $older) {
    Write-Host "Deleting $name $($artifact.id) from run $($artifact.workflow_run.id) ($([Math]::Round($artifact.size_in_bytes / 1GB, 1)) GiB, $($artifact.created_at))"
    if (-not $DryRun) {
        gh api -X DELETE "repos/$env:GITHUB_REPOSITORY/actions/artifacts/$($artifact.id)" | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "Deleting $name artifact $($artifact.id) failed" }
    }
}
@($older | ForEach-Object { $_.id })
