$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
$buildScript = Join-Path $repo 'scripts' 'build.ps1'
. (Join-Path $repo 'scripts' 'build-env.ps1')
$previousJobs = $env:CEF_NINJA_JOBS
try {
    $env:CEF_NINJA_JOBS = $null
    foreach ($case in @(
        @{ Memory = 14GB; Cpus = 6; Expected = 7 },   # GitHub macos-26-xlarge: memory-bound
        @{ Memory = 64GB; Cpus = 16; Expected = 18 }, # WarpBuild 16x: CPUs + 2
        @{ Memory = 28GB; Cpus = 12; Expected = 14 },
        @{ Memory = 1GB; Cpus = 8; Expected = 1 }
    )) {
        $actual = Get-CefNinjaJobs $case.Memory $case.Cpus
        if ($actual -ne $case.Expected) {
            throw "Ninja jobs for $($case.Memory / 1GB) GiB and $($case.Cpus) CPUs: expected $($case.Expected), got $actual"
        }
    }
    $env:CEF_NINJA_JOBS = '9'
    if ((Get-CefNinjaJobs 7GB 3) -ne 9) { throw 'CEF_NINJA_JOBS override was ignored' }
    foreach ($invalid in @('0', '-1', 'many')) {
        $env:CEF_NINJA_JOBS = $invalid
        $rejected = $false
        try { Get-CefNinjaJobs 7GB 3 | Out-Null } catch {
            if ($_.Exception.Message -notlike '*must be a positive integer*') { throw }
            $rejected = $true
        }
        if (-not $rejected) { throw "Accepted CEF_NINJA_JOBS=$invalid" }
    }
} finally {
    $env:CEF_NINJA_JOBS = $previousJobs
}
$memoryReport = Get-CefMemoryReport
if ($memoryReport -like 'memory report unavailable*') { throw "Memory report failed: $memoryReport" }
$ninjaCommand = Get-Command ninja -CommandType Application -ErrorAction Stop | Select-Object -First 1
$ninjaSource = $ninjaCommand.Source
if ($IsWindows -and $env:ChocolateyInstall) {
    $chocolateyNinja = Join-Path $env:ChocolateyInstall 'lib' 'ninja' 'tools' 'ninja.exe'
    if (Test-Path -LiteralPath $chocolateyNinja) { $ninjaSource = $chocolateyNinja }
}
$temp = Join-Path ([IO.Path]::GetTempPath()) "cef-build-test-$([guid]::NewGuid())"
$src = Join-Path $temp 'chromium' 'src'
$ninjaDirectory = Join-Path $src 'third_party' 'ninja'
$outputDirectory = Join-Path $src 'out' 'Release_GN_x64'
New-Item -ItemType Directory -Force -Path $ninjaDirectory, $outputDirectory | Out-Null
$ninjaName = if ($IsWindows) { 'ninja.exe' } else { 'ninja' }
Copy-Item -LiteralPath $ninjaSource -Destination (Join-Path $ninjaDirectory $ninjaName)
$previousTarget = $env:TARGET
$platform = if ($IsWindows) { 'windows' } elseif ($IsMacOS) { 'macos' } else { 'linux' }
$targets = if ($IsWindows) { 'cefclient bootstrap bootstrapc' } elseif ($IsMacOS) { 'cefclient' } else { 'cefsimple chrome_sandbox' }
try {
    $env:TARGET = 'inherited-target'
    # The codec check reads what CEF's gclient_hook.py generates: args.gn and
    # FFmpeg's ninja files. Each missing piece must stop the build before ninja runs.
    $ffmpegDirectory = Join-Path $outputDirectory 'obj' 'third_party' 'ffmpeg'
    New-Item -ItemType Directory -Force -Path $ffmpegDirectory | Out-Null
    $argsGn = Join-Path $outputDirectory 'args.gn'
    $ffmpegNinja = Join-Path $ffmpegDirectory 'ffmpeg_internal.ninja'
    $goodArgs = "is_official_build=true`nproprietary_codecs=true`nffmpeg_branding=`"Chrome`"`n"
    $goodNinja = "build obj/third_party/ffmpeg/ffmpeg_internal/h264dec.o: cc ../../third_party/ffmpeg/libavcodec/h264dec.c`n" +
        "build obj/third_party/ffmpeg/ffmpeg_internal/aacdec_float.o: cc ../../third_party/ffmpeg/libavcodec/aac/aacdec_float.c`n"
    "rule unreachable`n  command = pwsh -NoProfile -Command `"exit 29`"`nbuild cef`$:make_api_versions_header: unreachable`n" |
        Set-Content -Encoding ascii -LiteralPath (Join-Path $outputDirectory 'build.ninja')
    foreach ($case in @(
        @{ Args = $null; Ninja = $goodNinja; Message = '*No *args.gn*' }
        @{ Args = "proprietary_codecs=true`n"; Ninja = $goodNinja; Message = '*lacks ffmpeg_branding*' }
        @{ Args = "proprietary_codecs=false`nffmpeg_branding=`"Chrome`"`n"; Ninja = $goodNinja; Message = '*lacks proprietary_codecs*' }
        @{ Args = $goodArgs; Ninja = ($goodNinja -split "`n")[0]; Message = '*do not compile libavcodec/aac/aacdec_float.c*' }
    )) {
        Remove-Item -LiteralPath $argsGn -ErrorAction SilentlyContinue
        if ($case.Args) { Set-Content -NoNewline -Encoding ascii -LiteralPath $argsGn -Value $case.Args }
        Set-Content -NoNewline -Encoding ascii -LiteralPath $ffmpegNinja -Value $case.Ninja
        $rejected = $false
        try { & $buildScript -Directory $temp -Target "$platform-x64" } catch {
            if ($_.Exception.Message -notlike $case.Message) { throw }
            $rejected = $true
        }
        if (-not $rejected) { throw "The codec check accepted a build expected to fail with $($case.Message)" }
    }
    Set-Content -NoNewline -Encoding ascii -LiteralPath $argsGn -Value $goodArgs
    Set-Content -NoNewline -Encoding ascii -LiteralPath $ffmpegNinja -Value $goodNinja
    # The header rule leaves a marker that the main targets' rule requires, with
    # no edge between them, so the build passes only if the header pass runs
    # first. Neither rule may see an inherited TARGET.
    @"
rule header
  command = pwsh -NoProfile -Command "if (Test-Path Env:TARGET) { exit 19 }; New-Item -ItemType File header-built | Out-Null"
rule check_environment
  command = pwsh -NoProfile -Command "if (Test-Path Env:TARGET) { exit 19 }; if (-not (Test-Path header-built)) { exit 23 }"
build header_pass: header
build checked: check_environment
build cef`$:make_api_versions_header: phony header_pass
build $targets`: phony checked
"@ | Set-Content -Encoding ascii -LiteralPath (Join-Path $outputDirectory 'build.ninja')
    & $buildScript -Directory $temp -Target "$platform-x64"
    if (-not (Test-Path -LiteralPath (Join-Path $outputDirectory 'header-built'))) {
        throw 'The API versions header pass did not run'
    }
    @"
rule fail
  command = pwsh -NoProfile -Command "exit 17"
build failed: fail
build cef`$:make_api_versions_header: phony failed
build $targets`: phony failed
"@ | Set-Content -Encoding ascii -LiteralPath (Join-Path $outputDirectory 'build.ninja')
    try {
        & $buildScript -Directory $temp -Target "$platform-x64"
        throw 'Expected a ninja failure'
    } catch {
        if ($_.Exception.Message -notlike '*Ninja failed with exit code*') { throw }
    }
    Write-Host 'PowerShell codec check, ninja header pass, completion and failure checks passed.'
} finally {
    $env:TARGET = $previousTarget
    Remove-Item -LiteralPath $temp -Recurse -Force
}
