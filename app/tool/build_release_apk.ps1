# 正式端 Android Release APK 构建脚本（通过纯 ASCII 暂存目录规避 Windows 中文路径 AOT 限制）
$ErrorActionPreference = "Stop"

$AppDir = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
$RepoRoot = (Resolve-Path (Join-Path $AppDir "..")).Path
$OutDir = Join-Path $RepoRoot "build-check\jovecomic-r2"
$Pubspec = Get-Content -LiteralPath (Join-Path $AppDir "pubspec.yaml") -Encoding UTF8 -Raw
if ($Pubspec -notmatch '(?m)^version:\s*(\d+\.\d+\.\d+)\+\d+\s*$') {
    throw "Expected version: major.minor.patch+build in pubspec.yaml"
}
$OutApk = Join-Path $OutDir "JoveComic-$($Matches[1])-arm64-x64.apk"

# 1. 确保两套 ABI 的 Go 核心库均已就绪
$ArmSo = Join-Path $AppDir "android\app\src\main\jniLibs\arm64-v8a\libjovecomic_core.so"
$X64So = Join-Path $AppDir "android\app\src\main\jniLibs\x86_64\libjovecomic_core.so"
if (-not (Test-Path $ArmSo) -or -not (Test-Path $X64So)) {
    Write-Host "[build_release_apk] Missing native Go .so, invoking build_go_core.ps1..."
    & powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot "build_go_core.ps1")
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
}

# 2. 暂存到纯 ASCII 路径
$StageDir = Join-Path $env:TEMP ("joveapp_release_" + [System.Guid]::NewGuid().ToString("N").Substring(0, 8))
New-Item -ItemType Directory -Force -Path $StageDir | Out-Null

try {
    Write-Host "[build_release_apk] Staging to $StageDir ..."
    $robocopyArgs = @(
        $AppDir, $StageDir, "/E",
        "/XD", "build", ".dart_tool", ".gradle", ".idea", "android\.gradle", "android\build",
        "/XF", "*.iml", "local.properties",
        "/NFL", "/NDL", "/NJH", "/NJS", "/NC", "/NS"
    )
    $ErrorActionPreference = "Continue"
    & robocopy @robocopyArgs | Out-Null
    $rc = $LASTEXITCODE
    $ErrorActionPreference = "Stop"
    if ($rc -ge 8) {
        throw "robocopy failed with exit code $rc"
    }

    Push-Location $StageDir
    try {
        Write-Host "[build_release_apk] flutter pub get --offline ..."
        & flutter pub get --offline
        if ($LASTEXITCODE -ne 0) { throw "flutter pub get failed ($LASTEXITCODE)" }

        Write-Host "[build_release_apk] flutter build apk --config-only ..."
        & flutter build apk --config-only --no-pub --release --target-platform=android-arm64,android-x64
        if ($LASTEXITCODE -ne 0) { throw "flutter build --config-only failed ($LASTEXITCODE)" }

        # 查找本机已缓存的 Gradle 9.5.0
        $GradleBat = Get-ChildItem -Path "D:\Cache\gradle\wrapper\dists\gradle-9.5.0-all" -Filter "gradle.bat" -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $GradleBat) {
            $GradleBat = Get-ChildItem -Path "$env:USERPROFILE\.gradle\wrapper\dists" -Filter "gradle.bat" -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1
        }
        if (-not $GradleBat) {
            throw "gradle.bat not found in Gradle cache"
        }

        Write-Host "[build_release_apk] Running $($GradleBat.FullName) --offline :app:assembleRelease ..."
        Push-Location (Join-Path $StageDir "android")
        try {
            $ErrorActionPreference = "Continue"
            & $GradleBat.FullName --offline :app:assembleRelease "-Ptarget-platform=android-arm64,android-x64"
            $gradleExit = $LASTEXITCODE
            $ErrorActionPreference = "Stop"
            if ($gradleExit -ne 0) {
                throw "Gradle assembleRelease failed with exit code $gradleExit"
            }
        } finally {
            Pop-Location
        }

        $BuiltApk = Join-Path $StageDir "build\app\outputs\flutter-apk\app-release.apk"
        if (-not (Test-Path $BuiltApk)) {
            $BuiltApk = Join-Path $StageDir "android\app\build\outputs\flutter-apk\app-release.apk"
        }
        if (-not (Test-Path $BuiltApk)) {
            throw "Expected app-release.apk not found after Gradle build"
        }

        New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
        Copy-Item -Force $BuiltApk $OutApk
        $sizeMb = [Math]::Round((Get-Item $OutApk).Length / 1MB, 2)
        Write-Host "[build_release_apk] SUCCESS -> $OutApk ($sizeMb MiB)"
    } finally {
        Pop-Location
    }
} finally {
    if (Test-Path $StageDir) {
        Remove-Item -Recurse -Force $StageDir -ErrorAction SilentlyContinue
    }
}
