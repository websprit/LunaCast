# Build pure synchronous C ABI library `liblunacast_core` (`ffi/`) on Windows as
# static library (`liblunacast_core.lib`) and shared DLL (`lunacast_core.dll`),
# then compile and run `ffi/c_smoke_test.c` against both artifacts.
$ErrorActionPreference = "Stop"

$RootDir = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
Set-Location $RootDir

Write-Host "=== Building LunaCast Pure Synchronous C ABI Core on Windows (ffi -> liblunacast_core) ==="
moon build --target native --release ffi
if ($LASTEXITCODE -ne 0) { throw "moon build ffi failed with exit code $LASTEXITCODE" }

$OutDir = Join-Path $RootDir "_build\ffi"
$IncludeDir = Join-Path $OutDir "include"
New-Item -ItemType Directory -Force -Path $IncludeDir | Out-Null
Copy-Item -Force (Join-Path $RootDir "ffi\include\lunacast.h") (Join-Path $IncludeDir "lunacast.h")

$FfiBuildDir = Join-Path $RootDir "_build\native\release\build\websprit\lunacast\ffi"
$FfiGenC = Join-Path $FfiBuildDir "ffi.c"
$RawLib = Join-Path $FfiBuildDir "ffi.lib"
$RawArchive = Join-Path $FfiBuildDir "ffi.a"
$MoonHome = if ($env:MOON_TOOLCHAIN_ROOT) { $env:MOON_TOOLCHAIN_ROOT } elseif ($env:MOON_HOME) { $env:MOON_HOME } else { Join-Path $HOME ".moon" }

function Import-MsvcEnv {
    if (Get-Command cl.exe -ErrorAction SilentlyContinue) { return $true }
    $vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
    if (-not (Test-Path $vswhere)) { return $false }
    $vsPath = & $vswhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
    if (-not $vsPath) { return $false }
    $vcvars = Join-Path $vsPath "VC\Auxiliary\Build\vcvars64.bat"
    if (-not (Test-Path $vcvars)) { return $false }
    $envLines = cmd.exe /c "`"$vcvars`" >nul && set"
    foreach ($line in $envLines) {
        if ($line -match "^([^=]+)=(.*)$") {
            [System.Environment]::SetEnvironmentVariable($matches[1], $matches[2], "Process")
        }
    }
    return [bool](Get-Command cl.exe -ErrorAction SilentlyContinue)
}

if (Test-Path $RawLib) {
    $StaticLib = Join-Path $OutDir "liblunacast_core.lib"
    Copy-Item -Force $RawLib $StaticLib
    Write-Host "Built static library: $StaticLib"

    if (-not (Import-MsvcEnv)) {
        throw "MSVC cl.exe not found on PATH or via vswhere.exe"
    }

    # 1. Compile and run static smoke test.
    $SmokeStatic = Join-Path $OutDir "c_smoke_test_static.exe"
    & cl.exe /nologo /O2 /W3 /I"$RootDir\ffi" "$RootDir\ffi\c_smoke_test.c" "$StaticLib" /Fe:"$SmokeStatic" /Fo:"$OutDir\c_smoke_test_static.obj" /link kernel32.lib advapi32.lib dbghelp.lib bcrypt.lib
    if ($LASTEXITCODE -ne 0) { throw "Static smoke test compile failed" }
    & $SmokeStatic
    if ($LASTEXITCODE -ne 0) { throw "Static smoke test execution failed" }

    # 2. Build shared DLL (`lunacast_core.dll`) + import lib and run DLL smoke test.
    $RuntimeSrcs = @(
        (Join-Path $MoonHome "lib\runtime\runtime.c"),
        (Join-Path $MoonHome "lib\runtime\env.c"),
        (Join-Path $MoonHome "lib\runtime\utf.c"),
        (Join-Path $MoonHome "lib\runtime\backtrace.c")
    ) | Where-Object { Test-Path $_ }
    $RuntimeObjs = @(
        (Join-Path $MoonHome "lib\libmoonbitrun.o"),
        (Join-Path $MoonHome "lib\libmoonbitrun.obj"),
        (Join-Path $MoonHome "lib\moonbitrun.lib"),
        (Join-Path $MoonHome "lib\moonbit_simdutf.o"),
        (Join-Path $MoonHome "lib\simdutf.o"),
        (Join-Path $MoonHome "lib\moonbit_simdutf.obj"),
        (Join-Path $MoonHome "lib\simdutf.obj")
    ) | Where-Object { Test-Path $_ }

    if ((Test-Path $FfiGenC) -and ($RuntimeSrcs.Count -gt 0)) {
        $DllPath = Join-Path $OutDir "lunacast_core.dll"
        $DllImplib = Join-Path $OutDir "lunacast_core_dll.lib"
        $DllArgs = @(
            "/nologo", "/O2", "/LD", "/DLC_BUILD_DLL",
            "/I$MoonHome\include",
            "/I$RootDir\ffi",
            $FfiGenC,
            (Join-Path $RootDir "ffi\c_bridge.c")
        ) + $RuntimeSrcs + $RuntimeObjs + @(
            "/Fe:$DllPath",
            "/Fo:$OutDir\",
            "/link", "/IMPLIB:$DllImplib", "kernel32.lib", "advapi32.lib", "dbghelp.lib", "bcrypt.lib"
        )
        & cl.exe @DllArgs
        if ($LASTEXITCODE -ne 0) { throw "DLL build failed" }
        Write-Host "Built shared DLL: $DllPath"

        $SmokeDll = Join-Path $OutDir "c_smoke_test_dll.exe"
        & cl.exe /nologo /O2 /W3 /I"$RootDir\ffi" "$RootDir\ffi\c_smoke_test.c" "$DllImplib" /Fe:"$SmokeDll" /Fo:"$OutDir\c_smoke_test_dll.obj"
        if ($LASTEXITCODE -ne 0) { throw "DLL smoke test compile failed" }
        & $SmokeDll
        if ($LASTEXITCODE -ne 0) { throw "DLL smoke test execution failed" }
    }
} elseif (Test-Path $RawArchive) {
    $StaticLib = Join-Path $OutDir "liblunacast_core.a"
    Copy-Item -Force $RawArchive $StaticLib
    Write-Host "Built static archive: $StaticLib"
    $CcBin = if (Get-Command clang.exe -ErrorAction SilentlyContinue) { "clang.exe" } else { "gcc.exe" }
    $SmokeStatic = Join-Path $OutDir "c_smoke_test_static.exe"
    & $CcBin -O2 -Wall -Wextra -Werror "-I$RootDir\ffi" "$RootDir\ffi\c_smoke_test.c" "$StaticLib" -lm -o "$SmokeStatic"
    if ($LASTEXITCODE -ne 0) { throw "Static smoke test compile failed" }
    & $SmokeStatic
    if ($LASTEXITCODE -ne 0) { throw "Static smoke test execution failed" }
} else {
    throw "Neither $RawLib nor $RawArchive was generated by moon build ffi"
}

Write-Host "WINDOWS_FFI_OK"
