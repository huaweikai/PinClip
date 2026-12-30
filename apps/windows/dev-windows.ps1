param(
    [switch]$Release,
    [switch]$SkipRust,
    [switch]$BuildOnly
)

$ErrorActionPreference = "Stop"

# Ensure Cargo is on PATH even when launched from GUI IDEs
$CargoBin = Join-Path $env:USERPROFILE ".cargo\bin"
if ((Test-Path $CargoBin) -and -not ($env:PATH -split ';' | Where-Object { $_ -ieq $CargoBin })) {
    $env:PATH = "$CargoBin;$env:PATH"
}

$RootDir = (Resolve-Path (Join-Path $PSScriptRoot "..\..")).Path
$Csproj = Join-Path $PSScriptRoot "PinClip.Windows\PinClip.Windows.csproj"
$Config = if ($Release) { "Release" } else { "Debug" }

# Sync generated resources if shared/ changed (0ms no-op when untouched)
$GenScript = Join-Path $RootDir "shared\gen-resources.py"
if (Test-Path $GenScript) {
    if (Get-Command python -ErrorAction SilentlyContinue) {
        & python $GenScript
    } elseif (Get-Command py -ErrorAction SilentlyContinue) {
        & py -3 $GenScript
    }
}

# Stop any previous dev instance running from this workspace to avoid DLL/EXE file locks
$RunningDev = @(Get-Process -Name "PinClip" -ErrorAction SilentlyContinue | Where-Object {
    try {
        $_.Path -and $_.Path.StartsWith($PSScriptRoot, [System.StringComparison]::OrdinalIgnoreCase)
    } catch {
        $false
    }
})
if ($RunningDev.Count -gt 0) {
    $RunningDev | Stop-Process -Force -ErrorAction SilentlyContinue
    $RunningDev | Wait-Process -Timeout 3 -ErrorAction SilentlyContinue
}

if (-not $SkipRust) {
    Write-Host "==> [1/3] Building pinclip-ffi, pinclip-recorder & pinclip-pack-worker ($Config)..." -ForegroundColor Cyan
    $cargoArgs = @("build", "--manifest-path", (Join-Path $RootDir "Cargo.toml"), "-p", "pinclip-ffi", "-p", "pinclip-recorder", "-p", "pinclip-pack-worker")
    if ($Release) {
        $cargoArgs += "--release"
    }
    & cargo @cargoArgs
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
}

Write-Host "==> [2/3] Building PinClip.Windows ($Config)..." -ForegroundColor Cyan
& dotnet build $Csproj -c $Config -p:Platform=x64 --nologo
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

if ($BuildOnly) {
    Write-Host "==> Build complete." -ForegroundColor Green
    exit 0
}

Write-Host "==> [3/3] Launching PinClip ($Config)..." -ForegroundColor Green
$env:RUST_BACKTRACE = "1"
& dotnet run --project $Csproj -c $Config -p:Platform=x64 --no-build
exit $LASTEXITCODE
