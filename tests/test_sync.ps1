$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
. (Join-Path $repo 'scripts' 'candidate.ps1')
$sync = Join-Path $repo 'scripts' 'sync.ps1'
$realGit = (Get-Command git -CommandType Application | Select-Object -First 1).Source
$temp = Join-Path ([IO.Path]::GetTempPath()) "cef-sync-test-$([guid]::NewGuid())"
New-Item -ItemType Directory -Path $temp | Out-Null
$global:CefSyncEvents = [Collections.Generic.List[string]]::new()

function global:git {
    $global:LASTEXITCODE = 0
    if ($args[0] -eq 'hash-object') {
        if ($args[-1] -like '*automate-git.py') { return $CefPins.automate_git_blob }
        & $realGit @args
    } elseif ($args[0] -eq 'clone') {
        New-Item -ItemType Directory -Force -Path $args[-1] | Out-Null
        $global:CefSyncEvents.Add('clone')
    } elseif ($args[2] -eq 'rev-parse') {
        if ($args[1] -like '*depot_tools') { return $CefPins.depot_tools_commit }
        if ($args[1] -like '*cef') { return $CefPins.cef_commit }
        return $CefPins.chromium_commit
    } elseif ($args[2] -eq 'apply') {
        if ($args -cnotcontains '--check') { $global:CefSyncEvents.Add([IO.Path]::GetFileName($args[-1])) }
    } elseif ($args[2] -eq 'checkout') {
        $global:CefSyncEvents.Add('checkout')
    } else { throw "Unexpected git invocation: $args" }
}
function global:Invoke-WebRequest {
    param($Uri, $TimeoutSec, $OutFile)
    if ($OutFile) {
        [IO.File]::WriteAllText($OutFile, 'mock automate script')
    } else {
        [pscustomobject]@{ Content = @"
{
  'chromium_checkout': 'refs/tags/$($CefPins.chromium_tag)',
  'depot_tools_checkout': '$($CefPins.depot_tools_commit)',
}
"@ }
    }
}
function global:python {
    $global:LASTEXITCODE = 0
    if ($args[0] -like '*automate-git.py') {
        $dir = $args[2]
        New-Item -ItemType Directory -Force -Path (Join-Path $dir 'chromium' 'src' 'cef') | Out-Null
        $global:CefSyncEvents.Add('automate')
    } else { $global:CefSyncEvents.Add('hook') }
}
function global:cmd { $global:LASTEXITCODE = 0; $global:CefSyncEvents.Add('bootstrap') }
function global:bash { $global:LASTEXITCODE = 0; $global:CefSyncEvents.Add('bootstrap') }

try {
    $platform = if ($IsWindows) { 'windows' } elseif ($IsMacOS) { 'macos' } else { 'linux' }
    $marker = Join-Path $temp 'keep'
    [IO.File]::WriteAllText($marker, 'unchanged')
    try {
        & $sync -Directory $temp -Target "$platform-x64"
        throw 'Expected existing-directory rejection'
    } catch {
        if ($_.Exception.Message -notlike '*must not already exist*') { throw }
    }
    if ([IO.File]::ReadAllText($marker) -cne 'unchanged') { throw 'Existing directory was modified' }
    $build = Join-Path $temp 'new-build'
    & $sync -Directory $build -Target "$platform-arm64"
    $expected = @('clone', 'checkout', 'bootstrap', 'automate',
        'isolated-clipboard.patch', 'remote-devices-cef.patch',
        'remote-devices-chromium.patch', 'in-process-audio-shutdown.patch', 'missing-build-deps.patch')
    if ($platform -ne 'windows') { $expected += 'disable-chromium-shutdown-signals.patch' }
    $expected += 'hook'
    if (($global:CefSyncEvents -join ',') -cne ($expected -join ',') -or
        $env:GN_OUT_CONFIGS -cne 'Release_GN_arm64' -or
        $env:GN_DEFINES -notlike '*is_official_build=true*' -or
        $env:GN_DEFINES -notlike '*proprietary_codecs=true ffmpeg_branding=Chrome*' -or
        $env:GN_DEFINES -notlike '*use_siso=false*' -or $env:GN_DEFINES -like '*use_remoteexec*') {
        throw "Unexpected synchronization sequence: $($global:CefSyncEvents -join ',')"
    }
    # A cache-only REAPI backend switches the build to Siso with Chromium's remote steps.
    . (Join-Path (Split-Path $PSScriptRoot -Parent) 'scripts' 'build-env.ps1')
    $sisoSrc = Join-Path $temp 'siso-src'
    $cfgDir = Join-Path $sisoSrc 'buildtools' 'reclient_cfgs' 'chromium-browser-clang'
    Install-CefSisoConfig $sisoSrc 'macos'
    if (Test-Path -LiteralPath $sisoSrc) { throw 'A rewrapper config was installed without the Siso cache' }
    $env:CEF_SISO_REAPI_ADDRESS = 'localhost:9092'
    try {
        Set-CefBuildEnvironment $build "$platform-x64"
        if ($env:GN_DEFINES -notlike '*use_siso=true use_remoteexec=true*' -or $env:GN_DEFINES -like '*use_siso=false*') {
            throw "Unexpected Siso GN_DEFINES: $env:GN_DEFINES"
        }
        # Only macOS and Windows need a stand-in rewrapper config (see siso/rewrapper_*.cfg).
        Install-CefSisoConfig $sisoSrc 'linux'
        if (Test-Path -LiteralPath $sisoSrc) { throw 'A rewrapper config was installed for linux' }
        foreach ($os in @{ macos = 'rewrapper_mac.cfg'; windows = 'rewrapper_windows.cfg' }.GetEnumerator()) {
            Install-CefSisoConfig $sisoSrc $os.Key
            $lines = @(Get-Content -LiteralPath (Join-Path $cfgDir $os.Value))
            if (-not ($lines -cmatch '^platform=\S*OSFamily=') -or $lines -cnotcontains 'remote_wrapper=') {
                throw "Unexpected $($os.Value): $($lines -join '; ')"
            }
        }
    } finally {
        Remove-Item Env:CEF_SISO_REAPI_ADDRESS
    }
    # A packaged Windows toolchain maps the hash Chromium pins to its own, once
    # the checkout exists to read that hash from.
    $toolchainSrc = Join-Path $temp 'toolchain-src'
    if (Set-CefWinToolchain $toolchainSrc) { throw 'Hermetic toolchain used without CEF_WIN_TOOLCHAIN' }
    $env:CEF_WIN_TOOLCHAIN = '0123456789abcdef'
    try {
        if (Set-CefWinToolchain $toolchainSrc) { throw 'Hermetic toolchain used before the checkout exists' }
        New-Item -ItemType Directory -Path (Join-Path $toolchainSrc 'build') | Out-Null
        Set-Content -LiteralPath (Join-Path $toolchainSrc 'build' 'vs_toolchain.py') -Value @(
            "TOOLCHAIN_HASH = 'a1b2c3d4e5'", "SDK_VERSION = '10.0.28000.0'")
        if (-not (Set-CefWinToolchain $toolchainSrc) -or $env:DEPOT_TOOLS_WIN_TOOLCHAIN -cne '1' -or
            $env:GYP_MSVS_HASH_a1b2c3d4e5 -cne '0123456789abcdef') {
            throw 'The packaged Windows toolchain was not selected'
        }
    } finally {
        Remove-Item Env:CEF_WIN_TOOLCHAIN, Env:GYP_MSVS_HASH_a1b2c3d4e5, Env:DEPOT_TOOLS_WIN_TOOLCHAIN -ErrorAction SilentlyContinue
    }
    Write-Host 'PowerShell synchronization checks passed.'
} finally {
    foreach ($name in @('git', 'Invoke-WebRequest', 'python', 'cmd', 'bash')) {
        Remove-Item "Function:\$name" -ErrorAction SilentlyContinue
    }
    Remove-Variable CefSyncEvents -Scope Global -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $temp -Recurse -Force
}
