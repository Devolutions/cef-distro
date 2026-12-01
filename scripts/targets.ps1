# Resolves the targets to build or release, as a compact JSON list in the
# canonical order. Either a JSON list of targets (-Targets, from a calling
# workflow) or the platform and architecture boxes of a dispatch form, which
# select every ticked platform for every ticked architecture.
[CmdletBinding(DefaultParameterSetName = 'Boxes')]
param(
    [Parameter(Mandatory, ParameterSetName = 'List')][string]$Targets,
    [Parameter(ParameterSetName = 'Boxes')][string]$Linux = 'true',
    [Parameter(ParameterSetName = 'Boxes')][string]$Windows = 'true',
    [Parameter(ParameterSetName = 'Boxes')][string]$MacOS = 'true',
    [Parameter(ParameterSetName = 'Boxes')][string]$X64 = 'true',
    [Parameter(ParameterSetName = 'Boxes')][string]$Arm64 = 'true'
)
$ErrorActionPreference = 'Stop'

$known = 'linux-x64', 'linux-arm64', 'windows-x64', 'windows-arm64', 'macos-x64', 'macos-arm64'
$requested = if ($PSCmdlet.ParameterSetName -eq 'List') {
    @(ConvertFrom-Json -InputObject $Targets)
} else {
    # Workflow inputs arrive as 'true' or 'false'.
    $boxes = [ordered]@{ linux = $Linux; windows = $Windows; macos = $MacOS; x64 = $X64; arm64 = $Arm64 }
    foreach ($box in $boxes.GetEnumerator()) {
        if ($box.Value -notin 'true', 'false') { throw "Invalid $($box.Key) value: $($box.Value)" }
    }
    @($known | Where-Object {
            $platform, $arch = $_.Split('-')
            $boxes[$platform] -eq 'true' -and $boxes[$arch] -eq 'true'
        })
}
foreach ($target in $requested) {
    if ($target -notin $known) { throw "Unsupported target: $target" }
}
$selected = @($known | Where-Object { $_ -in $requested })
if ($selected.Count -eq 0) { throw 'No targets selected' }
ConvertTo-Json -InputObject $selected -Compress
