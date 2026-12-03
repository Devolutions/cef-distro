# Packages the runner's Visual Studio as the hermetic toolchain Chromium builds
# with when DEPOT_TOOLS_WIN_TOOLCHAIN=1 (build/vs_toolchain.py), which the Siso
# cache needs on Windows: Chromium's Siso config only caches clang-cl compiles
# when build/win_toolchain.json names a packaged toolchain, since the headers
# and libraries then sit inside the checkout and become inputs of each step.
#
# Usage: windows-toolchain.ps1 -Mode key
#          Prints the WarpBuild cache key of the package this runner makes: its
#          Visual Studio and newest MSVC toolset, the Windows SDK and depot_tools.
#        windows-toolchain.ps1 -Mode package -Output <dir>
#          Packages it with depot_tools' package_from_installed.py into
#          <dir>\<hash>.zip, as Chromium's toolchain packages are made.
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidateSet('key', 'package')][string]$Mode,
    [string]$Output
)
$ErrorActionPreference = 'Stop'

# build/vs_toolchain.py SDK_VERSION; scripts/windows-sdk.ps1 installs it.
$sdkVersion = '10.0.28000.0'
$pins = Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot '..' 'pins.json') | ConvertFrom-Json
$vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
# package_from_installed.py packages the Visual Studio 2026 install vswhere finds.
$vs = & $vswhere -prerelease -products * -version '[18.0,19.0)' -format json | ConvertFrom-Json | Select-Object -First 1
if (-not $vs) { throw 'No Visual Studio 2026 installation found' }
$msvc = foreach ($component in 'Tools', 'Redist') {
    , @(Get-ChildItem (Join-Path $vs.installationPath 'VC' $component 'MSVC') -Directory -Filter '14.*' |
        Sort-Object { [version]$_.Name } -Descending)
}

if ($Mode -eq 'key') {
    "wintc-$($vs.installationVersion)-$($msvc[0][0].Name)-$sdkVersion-$($pins.depot_tools_commit.Substring(0, 12))"
    return
}

if (-not $Output) { throw '-Output is required to package' }
New-Item -ItemType Directory -Force -Path $Output | Out-Null
$work = Join-Path ([IO.Path]::GetTempPath()) 'cef-wintc'
if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force }
New-Item -ItemType Directory -Path $work | Out-Null
$depotTools = Join-Path $work 'depot_tools'
& git clone --quiet https://chromium.googlesource.com/chromium/tools/depot_tools.git $depotTools
if ($LASTEXITCODE -ne 0) { throw 'Cloning depot_tools failed' }
& git -C $depotTools checkout --quiet $pins.depot_tools_commit
if ($LASTEXITCODE -ne 0) { throw 'Checking out depot_tools failed' }

# The packager needs exactly one MSVC toolset and redist, and the image has
# several; set the older ones aside (Chromium builds with the newest) and put
# them back afterwards.
$aside = Join-Path $work 'msvc-aside'
$moved = @()
try {
    foreach ($versions in $msvc) {
        Write-Host "Packaging $($versions[0].FullName); setting aside $(($versions | Select-Object -Skip 1).Name -join ', ')"
        foreach ($old in $versions | Select-Object -Skip 1) {
            $to = Join-Path $aside $old.Parent.Parent.Name $old.Name
            New-Item -ItemType Directory -Force -Path (Split-Path $to) | Out-Null
            Move-Item -LiteralPath $old.FullName -Destination $to
            $moved += [pscustomobject]@{ From = $to; To = $old.FullName }
        }
    }
    Push-Location $work
    try {
        $time = Measure-Command {
            & python (Join-Path $depotTools 'win_toolchain' 'package_from_installed.py') 2026 -w $sdkVersion | Out-Host
            if ($LASTEXITCODE -ne 0) { throw "package_from_installed.py failed: $LASTEXITCODE" }
        }
    } finally {
        Pop-Location
    }
} finally {
    foreach ($m in $moved) { Move-Item -LiteralPath $m.From -Destination $m.To }
}
$zip = Get-ChildItem -LiteralPath $work -Filter '*.zip' | Select-Object -First 1
if (-not $zip) { throw 'package_from_installed.py made no package' }
Move-Item -LiteralPath $zip.FullName -Destination $Output -Force
Remove-Item -LiteralPath $work -Recurse -Force
Write-Host ('Packaged {0}: {1:N2} GB in {2:N1} min' -f $zip.Name, ($zip.Length / 1GB), $time.TotalMinutes)
