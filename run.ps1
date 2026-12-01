[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [ValidateSet("play", "shaders", "warm", "config")]
    [string]$Mode = "play",

    [string]$GameDir,
    [string]$Exe,

    [ValidateSet("series-x", "series-s")]
    [string]$Console = "series-x",

    [ValidateSet("release", "diag")]
    [string]$Profile = "release",

    [switch]$Build,
    [switch]$NoWarm,

    [Parameter(ValueFromRemainingArguments = $true)]
    [string[]]$TitleArgs
)

$ErrorActionPreference = "Stop"
$Root = Split-Path -Parent $MyInvocation.MyCommand.Path
$Target = "x86_64-pc-windows-msvc"

if ($Profile -eq "diag") {
    $Binary = Join-Path $Root "target\$Target\diag\victory.exe"
} else {
    $Binary = Join-Path $Root "target\$Target\release\victory.exe"
}

if ($Build -or -not (Test-Path $Binary)) {
    Write-Host "Building VIctory first..."
    & (Join-Path $Root "setup.ps1") -Profile $Profile
    if ($LASTEXITCODE -ne 0) { throw "setup.ps1 failed." }
}
if (-not (Test-Path $Binary)) {
    throw "VIctory was not built at $Binary. Run .\setup.ps1 first."
}

# Native Windows uses D3D12 directly. No Vulkan ICD override or Wine prefix is
# needed; the NVIDIA XMem path imports committed pagefile sections as D3D12 heaps.
$env:VICTORY_GPU_BACKEND = "nvidia-copy"
$env:VICTORY_D3D12_DRED = "light"
$env:VICTORY_BVH_BUILDER = "1"
$env:VICTORY_BVH_IN_PLACE = "0"
$env:VICTORY_BVH_HARDWARE = "0"

$DxcDir = Join-Path $Root "deps\dxc"
$DxcCompiler = Join-Path $DxcDir "dxcompiler.dll"
$DxcValidator = Join-Path $DxcDir "dxil.dll"
if ((Test-Path $DxcCompiler) -and (Test-Path $DxcValidator)) {
    $env:VICTORY_DXC = $DxcDir
    $env:VICTORY_DXIL = $DxcValidator
    $env:Path = "$DxcDir;$env:Path"
}

if ($GameDir) {
    if (-not (Test-Path $GameDir -PathType Container)) {
        throw "Game directory does not exist: $GameDir"
    }
    $GameDir = (Resolve-Path $GameDir).Path
    $env:VICTORY_GAME_DIR = $GameDir
} elseif ($env:VICTORY_GAME_DIR) {
    $GameDir = $env:VICTORY_GAME_DIR
} else {
    Push-Location $Root
    try {
        $ConfigOutput = (& $Binary config 2>&1 | Out-String)
    } finally {
        Pop-Location
    }
    $GameMatch = [regex]::Match($ConfigOutput, "(?m)^game_dir\s*:\s*(.+?)\s*$")
    if ($GameMatch.Success) {
        $ConfiguredPath = $GameMatch.Groups[1].Value -replace "\s+\(does not exist\)$", ""
        if ($ConfiguredPath -ne "(not set)" -and (Test-Path $ConfiguredPath -PathType Container)) {
            $GameDir = (Resolve-Path $ConfiguredPath).Path
        }
    }
}

if ($NoWarm) {
    $env:VICTORY_WARM = "0"
}

Push-Location $Root
try {
    switch ($Mode) {
        "config" {
            & $Binary config
        }
        "shaders" {
            if ($GameDir) {
                & $Binary shaders $GameDir
            } else {
                & $Binary shaders
            }
        }
        "warm" {
            & $Binary warm --used
        }
        "play" {
            if ($Exe) {
                if (-not (Test-Path $Exe -PathType Leaf)) {
                    throw "Title executable does not exist: $Exe"
                }
                $TitleExe = (Resolve-Path $Exe).Path
            } else {
                if (-not $GameDir) {
                    throw "Set game_dir in victory.toml, set VICTORY_GAME_DIR, or pass -GameDir."
                }
                $TitleExe = Join-Path $GameDir "game_scarlett_master.exe"
            }
            if (-not (Test-Path $TitleExe -PathType Leaf)) {
                throw "Title executable not found: $TitleExe. Pass -Exe to select a different executable."
            }

            $Arguments = @("run", $TitleExe, "--execute", "--console", $Console)
            if ($TitleArgs) {
                $Arguments += "--"
                $Arguments += $TitleArgs
            }
            Write-Host "Backend: NVIDIA XMem / native Windows D3D12"
            Write-Host "Title:   $TitleExe"
            & $Binary @Arguments
        }
    }

    if ($LASTEXITCODE -ne 0) {
        throw "VIctory exited with code $LASTEXITCODE."
    }
} finally {
    Pop-Location
}
