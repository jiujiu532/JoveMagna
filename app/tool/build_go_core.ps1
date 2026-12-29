# 编译 Android arm64-v8a 与 x86_64 内嵌 Go 核心库（libjovecomic_core.so）
param(
    [string]$NdkDir = "D:\APP\Work\Android\Sdk\ndk\28.2.13676358",
    [string]$OutJniLibs = ""
)

$ErrorActionPreference = "Stop"
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$appRoot = Split-Path -Parent $scriptDir
$repoRoot = Split-Path -Parent $appRoot
if (-not $OutJniLibs) {
    $OutJniLibs = Join-Path $appRoot "android\app\src\main\jniLibs"
}

$ndkBin = Join-Path $NdkDir "toolchains\llvm\prebuilt\windows-x86_64\bin"
$targets = @(
    @{ Abi = "arm64-v8a"; GoArch = "arm64"; CC = (Join-Path $ndkBin "aarch64-linux-android24-clang.cmd") },
    @{ Abi = "x86_64";    GoArch = "amd64"; CC = (Join-Path $ndkBin "x86_64-linux-android24-clang.cmd") }
)

Push-Location -LiteralPath $repoRoot
try {
    foreach ($t in $targets) {
        if (-not (Test-Path -LiteralPath $t.CC)) {
            throw "NDK compiler not found: $($t.CC)"
        }
        $destDir = Join-Path $OutJniLibs $t.Abi
        New-Item -ItemType Directory -Force -Path $destDir | Out-Null
        $outSo = Join-Path $destDir "libjovecomic_core.so"
        $outH = Join-Path $destDir "libjovecomic_core.h"

        $env:GOOS = "android"
        $env:GOARCH = $t.GoArch
        $env:CGO_ENABLED = "1"
        $env:CC = $t.CC

        Write-Output "[build_go_core] Building $($t.Abi) -> $outSo"
        go build -buildmode=c-shared -trimpath -ldflags="-s -w" -o $outSo ./cmd/jovecomic_mobile
        if ($LASTEXITCODE -ne 0) {
            throw "go build failed for $($t.Abi)"
        }
        if (Test-Path -LiteralPath $outH) {
            Remove-Item -LiteralPath $outH -Force
        }
        $sizeMiB = "{0:N2} MiB" -f ((Get-Item -LiteralPath $outSo).Length / 1MB)
        Write-Output "[build_go_core] OK $($t.Abi): $sizeMiB"
    }
} finally {
    Remove-Item Env:GOOS -ErrorAction SilentlyContinue
    Remove-Item Env:GOARCH -ErrorAction SilentlyContinue
    Remove-Item Env:CGO_ENABLED -ErrorAction SilentlyContinue
    Remove-Item Env:CC -ErrorAction SilentlyContinue
    Pop-Location
}
