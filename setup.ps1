[CmdletBinding()]
param(
    [ValidateSet("release", "diag")]
    [string]$Profile = "release",
    [switch]$CompileTests,
    [switch]$SkipDxc
)

$ErrorActionPreference = "Stop"
$Root = Split-Path -Parent $MyInvocation.MyCommand.Path
$Toolchain = "1.98.1"
$Target = "x86_64-pc-windows-msvc"
$Deps = Join-Path $Root "deps"
$DxcDir = Join-Path $Deps "dxc"

function Require-Command([string]$Name, [string]$InstallHint) {
    if (-not (Get-Command $Name -ErrorAction SilentlyContinue)) {
        throw "$Name was not found. $InstallHint"
    }
}

function Initialize-MsvcEnvironment {
    if ((Get-Command "cl.exe" -ErrorAction SilentlyContinue) -and
        (Get-Command "link.exe" -ErrorAction SilentlyContinue)) {
        return
    }

    $ProgramFilesX86 = [Environment]::GetEnvironmentVariable("ProgramFiles(x86)")
    $VsWhere = Join-Path $ProgramFilesX86 "Microsoft Visual Studio\Installer\vswhere.exe"
    if (-not (Test-Path $VsWhere)) {
        throw "Visual Studio 2022 C++ Build Tools were not found. Install the 'Desktop development with C++' workload and a Windows 10/11 SDK, then rerun setup.ps1."
    }

    $VsPath = & $VsWhere -latest -products "*" -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
    if ($LASTEXITCODE -ne 0 -or -not $VsPath) {
        throw "No Visual Studio installation with the x64 C++ tools was found. Install the 'Desktop development with C++' workload."
    }

    $VsDevCmd = Join-Path $VsPath "Common7\Tools\VsDevCmd.bat"
    if (-not (Test-Path $VsDevCmd)) {
        throw "VsDevCmd.bat was not found under $VsPath."
    }

    $Command = 'call "' + $VsDevCmd + '" -no_logo -arch=x64 -host_arch=x64 >nul && set'
    $EnvironmentLines = & $env:ComSpec /d /s /c $Command
    if ($LASTEXITCODE -ne 0) {
        throw "VsDevCmd.bat failed to initialize the MSVC environment."
    }

    foreach ($Line in $EnvironmentLines) {
        $Separator = $Line.IndexOf("=")
        if ($Separator -le 0) { continue }
        $Name = $Line.Substring(0, $Separator)
        $Value = $Line.Substring($Separator + 1)
        if (-not $Name.StartsWith("=")) {
            [Environment]::SetEnvironmentVariable($Name, $Value, "Process")
        }
    }

    Require-Command "cl.exe" "Install Visual Studio 2022 with the Desktop development with C++ workload."
    Require-Command "link.exe" "Install Visual Studio 2022 with the Desktop development with C++ workload."
}

function Install-DxcRuntime {
    if ($SkipDxc) {
        Write-Host "Skipping the optional DXC runtime download."
        return
    }

    $Compiler = Join-Path $DxcDir "dxcompiler.dll"
    $Validator = Join-Path $DxcDir "dxil.dll"
    if ((Test-Path $Compiler) -and (Test-Path $Validator)) {
        Write-Host "DXC runtime already present."
        return
    }

    $Uri = "https://github.com/microsoft/DirectXShaderCompiler/releases/download/v1.9.2609/dxc_2026_09_29.zip"
    $ExpectedHash = "ad31b1fc8443175d204f77a611fdb3ef2ec42759bdc2f1167368de24a4a7e7f1"
    $Archive = Join-Path $Deps "dxc-windows.zip"
    $Extract = Join-Path $Deps "dxc-extract"

    New-Item -ItemType Directory -Force -Path $Deps | Out-Null
    Write-Host "Downloading the DirectX Shader Compiler runtime..."
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    Invoke-WebRequest -Uri $Uri -OutFile $Archive -UseBasicParsing
    $ActualHash = (Get-FileHash -Path $Archive -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($ActualHash -ne $ExpectedHash) {
        Remove-Item -Force $Archive
        throw "DXC archive SHA256 mismatch. Expected $ExpectedHash, got $ActualHash."
    }

    if (Test-Path $Extract) {
        Remove-Item -Recurse -Force $Extract
    }
    Expand-Archive -Path $Archive -DestinationPath $Extract -Force

    $CompilerSource = Get-ChildItem -Path $Extract -Filter "dxcompiler.dll" -Recurse | Select-Object -First 1
    $ValidatorSource = Get-ChildItem -Path $Extract -Filter "dxil.dll" -Recurse | Select-Object -First 1
    if (-not $CompilerSource -or -not $ValidatorSource) {
        throw "The DXC archive did not contain both dxcompiler.dll and dxil.dll."
    }

    New-Item -ItemType Directory -Force -Path $DxcDir | Out-Null
    Copy-Item $CompilerSource.FullName $Compiler -Force
    Copy-Item $ValidatorSource.FullName $Validator -Force
    Remove-Item -Recurse -Force $Extract
    Remove-Item -Force $Archive
    Write-Host "DXC runtime installed in $DxcDir."
}

Push-Location $Root
try {
    if ($env:OS -ne "Windows_NT") {
        throw "setup.ps1 must be run on Windows."
    }

    Require-Command "rustup.exe" "Install Rust from https://rustup.rs/ and reopen PowerShell."
    Require-Command "cargo.exe" "Install Rust from https://rustup.rs/ and reopen PowerShell."
    Initialize-MsvcEnvironment

    Write-Host "Installing/checking Rust $Toolchain for $Target..."
    & rustup.exe toolchain install $Toolchain --profile minimal --target $Target
    if ($LASTEXITCODE -ne 0) { throw "rustup could not install the required Rust toolchain." }

    Install-DxcRuntime

    if (-not $env:CARGO_TARGET_DIR) {
        $env:CARGO_TARGET_DIR = Join-Path $Root "target"
    }
    $env:RUSTFLAGS = (($env:RUSTFLAGS + " -C target-cpu=x86-64-v3").Trim())

    $BuildArgs = @("+$Toolchain", "build", "--locked", "--target", $Target, "-p", "victory")
    if ($Profile -eq "diag") {
        $BuildArgs += @("--profile", "diag", "--features", "diagnostics")
    } else {
        $BuildArgs += "--release"
    }

    Write-Host "Building VIctory for native Windows x64 ($Profile)..."
    & cargo.exe @BuildArgs
    if ($LASTEXITCODE -ne 0) { throw "The Windows build failed." }

    if ($CompileTests) {
        Write-Host "Compiling workspace tests for native Windows (not executing them)..."
        & cargo.exe "+$Toolchain" test --locked --target $Target --workspace --no-run
        if ($LASTEXITCODE -ne 0) { throw "Windows test compilation failed." }
    }

    if ($Profile -eq "diag") {
        $Binary = Join-Path $Root "target\$Target\diag\victory.exe"
    } else {
        $Binary = Join-Path $Root "target\$Target\release\victory.exe"
    }
    Write-Host ""
    Write-Host "Build complete: $Binary"
    Write-Host "This is a native Windows executable. It does not use Wine, Proton, WSL, or VKD3D-Proton."
} finally {
    Pop-Location
}
