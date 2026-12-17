function Set-CefBuildEnvironment([string]$Directory, [string]$Target) {
    if ($Target -cnotin @('linux-x64', 'linux-arm64', 'windows-x64', 'windows-arm64', 'macos-x64', 'macos-arm64')) {
        throw "Unsupported target: $Target"
    }
    $platform, $arch = $Target.Split('-')
    $hostPlatform = if ($IsWindows) { 'windows' } elseif ($IsMacOS) { 'macos' } else { 'linux' }
    if ($platform -cne $hostPlatform) { throw "$Target must be built on $platform, not $hostPlatform" }
    # Chromium's bindgen rejects an inherited TARGET environment variable.
    if (Test-Path Env:TARGET) { Remove-Item Env:TARGET }
    $depotTools = Join-Path $Directory 'depot_tools'
    $env:PATH = "$depotTools$([IO.Path]::PathSeparator)$env:PATH"
    $env:GN_OUT_CONFIGS = "Release_GN_$arch"
    $env:CEF_ARCHIVE_FORMAT = 'tar.gz'
    $env:DEPOT_TOOLS_UPDATE = '0'
    $gn = @('is_official_build=true', 'use_thin_lto=false', 'chrome_pgo_phase=0', 'symbol_level=0')
    # The proprietary codecs (H.264, AAC, HEVC) that CEF's official builds leave
    # out; see Assert-CefCodecs.
    $gn += 'proprietary_codecs=true', 'ffmpeg_branding=Chrome'
    # With a cache-only REAPI backend, Siso reuses earlier results of the steps
    # Chromium marks remote; see scripts/build.ps1. Otherwise ninja builds.
    $gn += if ($env:CEF_SISO_REAPI_ADDRESS) { @('use_siso=true', 'use_remoteexec=true') } else { @('use_siso=false') }
    if ($platform -eq 'linux') {
        $gn += 'use_sysroot=true', 'is_cfi=false'
        if ($arch -eq 'arm64') { $env:CEF_INSTALL_SYSROOT = 'arm64' }
    } else {
        if ($platform -eq 'windows' -and -not (Set-CefWinToolchain (Join-Path $Directory 'chromium' 'src'))) {
            $env:DEPOT_TOOLS_WIN_TOOLCHAIN = '0'
        }
        if ($arch -eq 'arm64') { $env:CEF_ENABLE_ARM64 = '1' } else { $env:CEF_ENABLE_AMD64 = '1' }
    }
    $env:GN_DEFINES = $gn -join ' '
}

# FFmpeg sources that only its "Chrome" branding compiles (its
# ffmpeg_generated.gni): the H.264 and AAC decoders.
$CefCodecSources = @('libavcodec/h264dec.c', 'libavcodec/aac/aacdec_float.c')

# Checks, once CEF's gclient_hook.py has generated the build files in $Out, that
# they enable the proprietary codecs and that FFmpeg's build compiles their
# decoders, so a build without them fails before it starts.
function Assert-CefCodecs([string]$Out) {
    $argsGn = Join-Path $Out 'args.gn'
    if (-not (Test-Path -LiteralPath $argsGn)) { throw "No $argsGn" }
    $text = Get-Content -Raw -LiteralPath $argsGn
    if ($text -notmatch '(?m)^\s*proprietary_codecs\s*=\s*true\s*$') { throw "$argsGn lacks proprietary_codecs = true" }
    if ($text -notmatch '(?m)^\s*ffmpeg_branding\s*=\s*"Chrome"\s*$') { throw "$argsGn lacks ffmpeg_branding = ""Chrome""" }
    $ffmpeg = Join-Path $Out 'obj' 'third_party' 'ffmpeg'
    $files = if (Test-Path -LiteralPath $ffmpeg) { @(Get-ChildItem -LiteralPath $ffmpeg -Recurse -File -Filter '*.ninja') } else { @() }
    foreach ($source in $CefCodecSources) {
        if (-not ($files | Select-String -SimpleMatch -List "third_party/ffmpeg/$source")) {
            throw "The build files of FFmpeg do not compile $source; the proprietary decoders would be missing"
        }
        Write-Host "Configured: $source"
    }
}

# With CEF_WIN_TOOLCHAIN set to the hash of a toolchain package that
# scripts/windows-toolchain.ps1 made, in the directory
# DEPOT_TOOLS_WIN_TOOLCHAIN_BASE_URL names, Chromium builds with that hermetic
# toolchain instead of the installed Visual Studio: GYP_MSVS_HASH_<hash>
# is how build/vs_toolchain.py lets third parties map the toolchain Chromium
# pins to their own. It needs the Chromium checkout, so it only applies once
# one exists; until then the toolchain hook of the sync does nothing.
function Set-CefWinToolchain([string]$Src) {
    if (-not $env:CEF_WIN_TOOLCHAIN) { return $false }
    $script = Join-Path $Src 'build' 'vs_toolchain.py'
    if (-not (Test-Path -LiteralPath $script)) { return $false }
    $match = Select-String -LiteralPath $script -Pattern "^TOOLCHAIN_HASH = '([0-9a-f]+)'$"
    if (-not $match) { throw "No TOOLCHAIN_HASH in $script" }
    Set-Item -Path "Env:GYP_MSVS_HASH_$($match.Matches[0].Groups[1].Value)" -Value $env:CEF_WIN_TOOLCHAIN
    $env:DEPOT_TOOLS_WIN_TOOLCHAIN = '1'
    return $true
}

# Installs the hermetic toolchain (see Set-CefWinToolchain) into the checkout
# with Chromium's own toolchain hook.
function Install-CefWinToolchain([string]$Src) {
    if (-not $IsWindows -or -not (Set-CefWinToolchain $Src)) { return }
    & python (Join-Path $Src 'build' 'vs_toolchain.py') update --force
    if ($LASTEXITCODE -ne 0) { throw "Installing the Windows toolchain failed: $LASTEXITCODE" }
}

# With a cache-only REAPI backend, Chromium's Siso config and GN need a
# rewrapper config on macOS and Windows hosts, which Google only ships to its
# own builders; siso/rewrapper_<os>.cfg stands in for it. GN checks that it
# exists, so it must be in place before build files are generated.
function Install-CefSisoConfig([string]$Src, [string]$Platform) {
    if (-not $env:CEF_SISO_REAPI_ADDRESS -or $Platform -notin 'macos', 'windows') { return }
    $dir = Join-Path $Src 'buildtools' 'reclient_cfgs' 'chromium-browser-clang'
    $name = @{ macos = 'rewrapper_mac.cfg'; windows = 'rewrapper_windows.cfg' }[$Platform]
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot '..' 'siso' $name) -Destination $dir -Force
}

# Applies this distribution's patches to the CEF and Chromium checkouts.
function Install-DistroPatches([string]$Src, [string]$Cef) {
    $trees = @(
        @{ Path = $Cef; Patches = @('isolated-clipboard.patch', 'remote-devices-cef.patch') }
        @{ Path = $Src; Patches = @('remote-devices-chromium.patch', 'in-process-audio-shutdown.patch', 'missing-build-deps.patch') }
    )
    if (-not $IsWindows) { $trees[1].Patches += 'disable-chromium-shutdown-signals.patch' }
    foreach ($tree in $trees) {
        foreach ($name in $tree.Patches) {
            $patch = Join-Path $CefRoot 'patches' $name
            & git -C $tree.Path apply --check $patch
            if ($LASTEXITCODE -ne 0) { throw "Patch check failed: $name" }
            & git -C $tree.Path apply $patch
            if ($LASTEXITCODE -ne 0) { throw "Patch application failed: $name" }
        }
    }
}

# Official Chromium compile jobs can each take about 2 GiB, so the job count is
# ninja's default of CPUs + 2, but at most one job per 2 GiB of memory: a runner
# or machine with less memory than that would swap until it stops responding.
$CefBytesPerNinjaJob = 2GB

function Get-CefNinjaJobs([long]$MemoryBytes, [int]$ProcessorCount) {
    if ($env:CEF_NINJA_JOBS) {
        $jobs = 0
        if (-not [int]::TryParse($env:CEF_NINJA_JOBS, [ref]$jobs) -or $jobs -lt 1) {
            throw "CEF_NINJA_JOBS must be a positive integer: $env:CEF_NINJA_JOBS"
        }
        return $jobs
    }
    $byMemory = [Math]::Floor($MemoryBytes / $CefBytesPerNinjaJob)
    return [int][Math]::Max(1, [Math]::Min($ProcessorCount + 2, $byMemory))
}

function Get-CefMemoryReport {
    try {
        if ($IsMacOS) {
            $free = (& memory_pressure -Q 2>$null | Select-String 'free percentage') -replace '^.*:\s*', ''
            $swap = (& sysctl -n vm.swapusage 2>$null) -join ' '
            return "memory free $free; swap $swap"
        }
        if ($IsLinux) {
            $info = @{}
            foreach ($line in Get-Content -LiteralPath /proc/meminfo) {
                if ($line -match '^(\w+):\s+(\d+) kB') { $info[$Matches[1]] = [long]$Matches[2] * 1KB }
            }
            $swapUsed = $info.SwapTotal - $info.SwapFree
            return 'memory available {0:N1} of {1:N1} GiB; swap used {2:N1} of {3:N1} GiB' -f
                ($info.MemAvailable / 1GB), ($info.MemTotal / 1GB), ($swapUsed / 1GB), ($info.SwapTotal / 1GB)
        }
        $os = Get-CimInstance Win32_OperatingSystem
        return 'memory free {0:N1} of {1:N1} GiB; commit free {2:N1} of {3:N1} GiB' -f
            ($os.FreePhysicalMemory * 1KB / 1GB), ($os.TotalVisibleMemorySize * 1KB / 1GB),
            ($os.FreeVirtualMemory * 1KB / 1GB), ($os.TotalVirtualMemorySize * 1KB / 1GB)
    } catch {
        return "memory report unavailable: $($_.Exception.Message)"
    }
}

function Get-CefDiskReport([string]$Directory) {
    try {
        if ($IsWindows) {
            $drive = Get-PSDrive -Name ([IO.Path]::GetPathRoot($Directory).Substring(0, 1))
            return 'disk free {0:N1} of {1:N1} GiB' -f ($drive.Free / 1GB), (($drive.Free + $drive.Used) / 1GB)
        }
        $fields = (& df -Pk $Directory | Select-Object -Last 1) -split '\s+'
        return 'disk free {0:N1} of {1:N1} GiB' -f ([long]$fields[3] * 1KB / 1GB), ([long]$fields[1] * 1KB / 1GB)
    } catch {
        return "disk report unavailable: $($_.Exception.Message)"
    }
}
