param(
    [string]$Version = "",
    [switch]$Lite,
    [switch]$FrameworkDependent,
    [switch]$NoPacks,
    [switch]$IncludeLite,
    [switch]$SkipRust,
    [switch]$Zip,
    [switch]$Installer
)

$ErrorActionPreference = "Stop"

# Ensure Cargo is on PATH even when launched from GUI IDEs
$CargoBin = Join-Path $env:USERPROFILE ".cargo\bin"
if ((Test-Path $CargoBin) -and -not ($env:PATH -split ';' | Where-Object { $_ -ieq $CargoBin })) {
    $env:PATH = "$CargoBin;$env:PATH"
}

$RootDir = (Resolve-Path (Join-Path $PSScriptRoot "..\..")).Path
if ([string]::IsNullOrWhiteSpace($Version)) {
    if (-not [string]::IsNullOrWhiteSpace($env:APP_VERSION)) {
        $Version = $env:APP_VERSION
    } else {
        $VersionFile = Join-Path $RootDir "VERSION"
        if (-not (Test-Path $VersionFile)) {
            throw "Missing root VERSION file at: $VersionFile"
        }
        $Version = (Get-Content -Path $VersionFile -Raw).Trim()
    }
}

$CleanVersion = $Version.TrimStart('v', 'V')
# Normalize semantic version for MSBuild AssemblyVersion/FileVersion (strip any -beta/+meta suffix)
$NumericVersion = ($CleanVersion -split '[-+]')[0]
if ($NumericVersion -match '^\d+\.\d+\.\d+$') {
    $FourPartVersion = "$NumericVersion.0"
} elseif ($NumericVersion -match '^\d+\.\d+\.\d+\.\d+$') {
    $FourPartVersion = $NumericVersion
} else {
    throw "Invalid semantic version in VERSION / -Version: $CleanVersion"
}

function Invoke-Python {
    param([string[]]$Arguments)
    if (Get-Command python -ErrorAction SilentlyContinue) {
        & python @Arguments
    } elseif (Get-Command py -ErrorAction SilentlyContinue) {
        & py -3 @Arguments
    } else {
        throw "Python 3 is required for this build step."
    }
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
}

$IsLite = $Lite -or $FrameworkDependent
$SkipPacks = $IsLite -or $NoPacks

$Csproj = Join-Path $PSScriptRoot "PinClip.Windows\PinClip.Windows.csproj"
$DistDir = Join-Path $PSScriptRoot "dist"
$StageSuffix = if ($IsLite) { "-lite" } else { "" }
$StageDir = Join-Path $DistDir "PinClip-$CleanVersion-windows-x64$StageSuffix"
$FfiDll = Join-Path $RootDir "target\release\pinclip_ffi.dll"
$RecorderExe = Join-Path $RootDir "target\release\pinclip-recorder.exe"
$PackWorkerExe = Join-Path $RootDir "target\release\PinClip-PackWorker.exe"
$PrivacyPackOut = Join-Path $RootDir "target\privacy-pack\privacy-ner-windows-x64"
$PrivacyPackZip = Join-Path $DistDir "pinclip-privacy-ner-$CleanVersion-windows-x64.zip"
$OcrPackOut = Join-Path $RootDir "target\privacy-pack\ocr-ppocr-windows-x64"
$OcrPackZip = Join-Path $DistDir "pinclip-ocr-ppocr-$CleanVersion-windows-x64.zip"

# 1. Sync generated shared resources
$GenScript = Join-Path $RootDir "shared\gen-resources.py"
if (Test-Path $GenScript) {
    if (Get-Command python -ErrorAction SilentlyContinue) {
        & python $GenScript
        if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
    } elseif (Get-Command py -ErrorAction SilentlyContinue) {
        & py -3 $GenScript
        if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
    }
}

# 2. Build Rust pinclip-ffi, pinclip-recorder & pinclip-pack-worker in Release mode
if (-not $SkipRust) {
    Write-Host "==> [1/4] Building pinclip-ffi, pinclip-recorder & pinclip-pack-worker (Release, x86_64-pc-windows-msvc)..." -ForegroundColor Cyan
    & cargo build --manifest-path (Join-Path $RootDir "Cargo.toml") -p pinclip-ffi -p pinclip-recorder -p pinclip-pack-worker --release
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
}

if (-not (Test-Path $FfiDll)) {
    throw "Expected compiled Rust FFI DLL at: $FfiDll"
}
if (-not (Test-Path $RecorderExe)) {
    throw "Expected compiled Rust recorder helper at: $RecorderExe"
}
if (-not (Test-Path $PackWorkerExe)) {
    throw "Expected compiled Rust pack worker helper at: $PackWorkerExe"
}

# Stop any running PinClip instance inside apps/windows/dist to avoid EXE/DLL file locks
$RunningDist = @(Get-Process -Name "PinClip*" -ErrorAction SilentlyContinue | Where-Object {
    try {
        $_.Path -and $_.Path.StartsWith($DistDir, [System.StringComparison]::OrdinalIgnoreCase)
    } catch {
        $false
    }
})
if ($RunningDist.Count -gt 0) {
    $RunningDist | Stop-Process -Force -ErrorAction SilentlyContinue
    $RunningDist | Wait-Process -Timeout 3 -ErrorAction SilentlyContinue
    Start-Sleep -Milliseconds 300
}

if (-not $SkipPacks) {
    Write-Host "==> [1b/4] Preparing capability packs (privacy-ner & ocr-ppocr, windows-x64)..." -ForegroundColor Cyan
    $PreparePack = Join-Path $RootDir "scripts\prepare_privacy_pack.py"
    if (-not (Test-Path $PreparePack)) { throw "Missing privacy pack builder: $PreparePack" }
    Invoke-Python -Arguments @(
        $PreparePack,
        "--platform", "windows-x64",
        "--out", $PrivacyPackOut,
        "--zip", $PrivacyPackZip,
        "--cache", (Join-Path $RootDir "target\privacy-pack\cache")
    )
    $PrepareOcrPack = Join-Path $RootDir "scripts\prepare_ocr_pack.py"
    if (-not (Test-Path $PrepareOcrPack)) { throw "Missing OCR pack builder: $PrepareOcrPack" }
    Invoke-Python -Arguments @(
        $PrepareOcrPack,
        "--platform", "windows-x64",
        "--out", $OcrPackOut,
        "--zip", $OcrPackZip,
        "--cache", (Join-Path $RootDir "target\privacy-pack\cache")
    )
} else {
    Write-Host "==> [1b/4] Skipping bundled capability packs (-Lite / -NoPacks)..." -ForegroundColor Cyan
}

function Invoke-PinClipPublish {
    param(
        [string]$OutDir,
        [bool]$SelfContainedFlag
    )
    if (Test-Path $OutDir) {
        Remove-Item -Path $OutDir -Recurse -Force
    }
    New-Item -ItemType Directory -Path $OutDir -Force | Out-Null

    $scText = if ($SelfContainedFlag) { "true" } else { "false" }
    Write-Host "==> Publishing PinClip.Windows v$CleanVersion (win-x64, SelfContained=$scText)..." -ForegroundColor Cyan

    $publishArgs = @(
        "publish", $Csproj,
        "-c", "Release",
        "-r", "win-x64",
        "--self-contained", $scText,
        "-p:Platform=x64",
        "-p:PublishSingleFile=true",
        "-p:IncludeNativeLibrariesForSelfExtract=true",
        "-p:IncludeAllContentForSelfExtract=true",
        "-p:EnableCompressionInSingleFile=false",
        "-p:DebugType=none",
        "-p:DebugSymbols=false",
        "-p:Version=$CleanVersion",
        "-p:AssemblyVersion=$FourPartVersion",
        "-p:FileVersion=$FourPartVersion",
        "-o", $OutDir,
        "--nologo"
    )
    & dotnet @publishArgs | Out-Host
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

    $exe = Join-Path $OutDir "PinClip.exe"
    if (-not (Test-Path $exe)) {
        throw "Expected published executable at: $exe"
    }
}

# 3. Publish primary PinClip.Windows build (Release, win-x64)
Write-Host "==> [2/4] Primary Windows build..." -ForegroundColor Cyan
$PrimarySelfContained = -not $IsLite
Invoke-PinClipPublish -OutDir $StageDir -SelfContainedFlag $PrimarySelfContained
$PublishedExe = Join-Path $StageDir "PinClip.exe"

if (-not $SkipPacks) {
    $PrivacyStage = Join-Path $StageDir "packs\privacy-ner"
    if (Test-Path $PrivacyStage) { Remove-Item -Path $PrivacyStage -Recurse -Force }
    New-Item -ItemType Directory -Path $PrivacyStage -Force | Out-Null
    Copy-Item -Path (Join-Path $PrivacyPackOut "*") -Destination $PrivacyStage -Recurse -Force
    Write-Host "    Bundled privacy-ner pack into $PrivacyStage" -ForegroundColor Green

    $OcrStage = Join-Path $StageDir "packs\ocr-ppocr"
    if (Test-Path $OcrStage) { Remove-Item -Path $OcrStage -Recurse -Force }
    New-Item -ItemType Directory -Path $OcrStage -Force | Out-Null
    Copy-Item -Path (Join-Path $OcrPackOut "*") -Destination $OcrStage -Recurse -Force
    Write-Host "    Bundled ocr-ppocr pack into $OcrStage" -ForegroundColor Green
}

Write-Host "==> [3/4] Published files in ${StageDir}:" -ForegroundColor Green
Get-ChildItem -Path $StageDir | Select-Object Name, @{Name="SizeMB"; Expression={[Math]::Round($_.Length / 1MB, 2)}} | Format-Table -AutoSize

if ($IsLite) {
    $LiteExeOut = Join-Path $DistDir "PinClip-$CleanVersion-windows-x64-lite.exe"
    Copy-Item -Path $PublishedExe -Destination $LiteExeOut -Force
    $LiteSize = [Math]::Round((Get-Item $LiteExeOut).Length / 1MB, 2)
    Write-Host "    Created standalone lite EXE: $LiteExeOut ($LiteSize MB)" -ForegroundColor Green
}

# Optional additional lightweight framework-dependent single-file build
if ($IncludeLite -and -not $IsLite) {
    $LiteStageDir = Join-Path $DistDir "PinClip-$CleanVersion-windows-x64-lite"
    Write-Host "==> [3b] Building lightweight framework-dependent single-file EXE (requires .NET 10 Desktop Runtime)..." -ForegroundColor Cyan
    Invoke-PinClipPublish -OutDir $LiteStageDir -SelfContainedFlag $false
    $LitePublishedExe = Join-Path $LiteStageDir "PinClip.exe"
    $LiteExeOut = Join-Path $DistDir "PinClip-$CleanVersion-windows-x64-lite.exe"
    Copy-Item -Path $LitePublishedExe -Destination $LiteExeOut -Force
    $LiteSize = [Math]::Round((Get-Item $LiteExeOut).Length / 1MB, 2)
    Write-Host "    Created standalone lite EXE: $LiteExeOut ($LiteSize MB)" -ForegroundColor Green
}

# 4a. Optional Portable ZIP
if ($Zip) {
    $ZipPath = Join-Path $DistDir "PinClip-$CleanVersion-windows-x64$StageSuffix.zip"
    if (Test-Path $ZipPath) { Remove-Item -Path $ZipPath -Force }
    Write-Host "==> [4a] Creating portable ZIP: $ZipPath" -ForegroundColor Cyan
    Compress-Archive -Path (Join-Path $StageDir "*") -DestinationPath $ZipPath -CompressionLevel Optimal
    $ZipSize = [Math]::Round((Get-Item $ZipPath).Length / 1MB, 2)
    Write-Host "    Created $ZipPath ($ZipSize MB)" -ForegroundColor Green
}

# 4b. Optional Inno Setup Installer (.exe)
if ($Installer) {
    $IssFile = Join-Path $PSScriptRoot "installer.iss"
    $IsccCandidates = @(
        (Get-Command iscc -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Source -ErrorAction SilentlyContinue),
        "C:\Program Files (x86)\Inno Setup 6\ISCC.exe",
        "C:\Program Files\Inno Setup 6\ISCC.exe"
    ) | Where-Object { $_ -and (Test-Path $_) }

    $Iscc = $IsccCandidates | Select-Object -First 1
    if (-not $Iscc) {
        throw "Inno Setup 6 (ISCC.exe) not found. Install Inno Setup 6 or omit -Installer."
    }

    Write-Host "==> [4b] Building Windows installer via Inno Setup ($Iscc)..." -ForegroundColor Cyan
    & $Iscc "/DAppVersion=$CleanVersion" "/DSourceDir=$StageDir" "/DOutputDir=$DistDir" "/DRepoRoot=$RootDir" $IssFile
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

    $SetupExe = Join-Path $DistDir "PinClip-$CleanVersion-windows-x64-setup.exe"
    if (Test-Path $SetupExe) {
        $SetupSize = [Math]::Round((Get-Item $SetupExe).Length / 1MB, 2)
        Write-Host "    Created $SetupExe ($SetupSize MB)" -ForegroundColor Green
    }
}

Write-Host "==> Windows Release build complete!" -ForegroundColor Green
