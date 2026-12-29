# Build NetBird Windows client, Wails3 UI, NSIS installer and MSI on VM400.
#
# Runs as a Jenkins Pipeline step on the `windows` node (VM400, C:\jenkins).
# All toolchains are downloaded once into -ToolchainsDir (default
# C:\jenkins\toolchains) and reused; nothing is installed system-wide.
# The signing step runs later on the Jenkins controller with the OpenBao key;
# this script only produces unsigned build artifacts.
param(
    [Parameter(Mandatory = $true)][string]$Version,
    [Parameter(Mandatory = $true)][string]$Commit,
    [Parameter(Mandatory = $true)][string]$BuildDate,
    [string]$BuildNumber = "0",
    [string]$ArtifactsDir = "dist\jenkins\artifacts",
    [string]$ToolchainsDir = "C:\jenkins\toolchains",
    [string]$RepoRoot = ""
)

$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

if (-not $RepoRoot) { $RepoRoot = (Get-Location).Path }
$RepoRoot = (Resolve-Path $RepoRoot).Path
Set-Location $RepoRoot

function Write-Step([string]$Message) {
    Write-Host "==> $Message"
}

function Download-File([string]$Url, [string]$Dest, [string]$Sha256 = "") {
    $dir = Split-Path -Parent $Dest
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    if (Test-Path $Dest) {
        if (-not $Sha256) { return }
        $have = (Get-FileHash -Algorithm SHA256 -Path $Dest).Hash.ToLowerInvariant()
        if ($have -eq $Sha256.ToLowerInvariant()) { return }
        Remove-Item -Force $Dest
    }
    $tmp = "$Dest.part"
    if (Test-Path $tmp) { Remove-Item -Force $tmp }
    Write-Host "Downloading $Url"
    & curl.exe -fL --retry 3 --retry-delay 5 -o $tmp $Url
    if ($LASTEXITCODE -ne 0) { throw "Download failed ($LASTEXITCODE): $Url" }
    if ($Sha256) {
        $got = (Get-FileHash -Algorithm SHA256 -Path $tmp).Hash.ToLowerInvariant()
        if ($got -ne $Sha256.ToLowerInvariant()) {
            Remove-Item -Force $tmp
            throw "SHA256 mismatch for $Url (got $got expected $Sha256)"
        }
    } elseif ((Get-Item $tmp).Length -lt 100000) {
        Remove-Item -Force $tmp
        throw "Downloaded file is unexpectedly small: $Url"
    }
    Move-Item -Force $tmp $Dest
}

function Expand-ArchiveTo([string]$Archive, [string]$Dest) {
    if (Test-Path $Dest) { Remove-Item -Recurse -Force $Dest }
    New-Item -ItemType Directory -Force -Path $Dest | Out-Null
    $sevenZip = "C:\Program Files\7-Zip\7z.exe"
    if (Test-Path $sevenZip) {
        & $sevenZip x -y "-o$Dest" $Archive | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "7z extraction failed ($LASTEXITCODE): $Archive" }
    } else {
        Expand-Archive -Path $Archive -DestinationPath $Dest -Force
    }
}

Write-Step "NetBird Windows build ${Version} (commit ${Commit}, build date ${BuildDate})"

$DownloadsDir = Join-Path $ToolchainsDir "downloads"
$ToolBin = Join-Path $ToolchainsDir "bin"
New-Item -ItemType Directory -Force -Path $DownloadsDir, $ToolBin | Out-Null

# --- Go 1.26.12 (>= go.mod toolchain go1.26.10) ---
$goZip = Join-Path $DownloadsDir "go1.26.12.windows-amd64.zip"
Download-File "https://go.dev/dl/go1.26.12.windows-amd64.zip" $goZip "9c7ccefaccc9865cc5493fb02f6eddc053d45acbc6e86f30ab6c400613d7fcf4"
$goParent = Join-Path $ToolchainsDir "go1.26.12"
$goRoot = Join-Path $goParent "go"
$goExe = Join-Path $goRoot "bin\go.exe"
if (-not (Test-Path $goExe)) {
    Write-Step "Extracting Go 1.26.12"
    Expand-ArchiveTo $goZip $goParent
}
if (-not (Test-Path $goExe)) { throw "Go toolchain missing after extraction: $goExe" }
$env:GOROOT = $goRoot
$env:GOPATH = Join-Path $ToolchainsDir "gopath"
$env:GOMODCACHE = Join-Path $env:GOPATH "pkg\mod"
$env:GOCACHE = Join-Path $ToolchainsDir "gocache"
$env:GOBIN = $ToolBin
$env:GOTOOLCHAIN = "local"
$env:GOFLAGS = "-buildvcs=false"
$env:Path = "$($goRoot)\bin;$ToolBin;$($env:Path)"
& $goExe version
if ($LASTEXITCODE -ne 0) { throw "Go toolchain is not executable" }

# --- Node.js 22.24.0 and pnpm 11.4.0 ---
$nodeZip = Join-Path $DownloadsDir "node-v22.24.0-win-x64.zip"
Download-File "https://nodejs.org/dist/v22.24.0/node-v22.24.0-win-x64.zip" $nodeZip "4263b6f719b291ceec663d4416100e745429f3981e76eb97d362409e635e3366"
$nodeParent = Join-Path $ToolchainsDir "node-v22.24.0"
$nodeDir = Join-Path $nodeParent "node-v22.24.0-win-x64"
$nodeExe = Join-Path $nodeDir "node.exe"
if (-not (Test-Path $nodeExe)) {
    Write-Step "Extracting Node.js 22.24.0"
    Expand-ArchiveTo $nodeZip $nodeParent
}
if (-not (Test-Path $nodeExe)) { throw "Node.js missing after extraction: $nodeExe" }
$env:Path = "$nodeDir;$($env:Path)"
$env:npm_config_cache = Join-Path $ToolchainsDir "npm-cache"

$pnpmPrefix = Join-Path $ToolchainsDir "pnpm-11.4.0"
$pnpmBin = Join-Path $pnpmPrefix "node_modules\.bin"
$pnpmCmd = Join-Path $pnpmBin "pnpm.cmd"
if (-not (Test-Path $pnpmCmd)) {
    Write-Step "Installing pnpm 11.4.0 into toolchain cache"
    & (Join-Path $nodeDir "npm.cmd") install --prefix $pnpmPrefix "pnpm@11.4.0" --no-audit --no-fund
    if ($LASTEXITCODE -ne 0) { throw "pnpm install failed" }
}
if (-not (Test-Path $pnpmCmd)) { throw "pnpm missing after install: $pnpmCmd" }
$env:Path = "$pnpmBin;$($env:Path)"
Write-Host ("pnpm " + (& $pnpmCmd --version))
if ($LASTEXITCODE -ne 0) { throw "pnpm is not executable" }

# --- Wails3 CLI (built from the repository's pinned/replaced module) ---
$wailsExe = Join-Path $ToolBin "wails3.exe"
$goMod = Join-Path $RepoRoot "go.mod"
$needWails = -not (Test-Path $wailsExe)
if (-not $needWails) {
    if ((Get-Item $goMod).LastWriteTimeUtc -gt (Get-Item $wailsExe).LastWriteTimeUtc) { $needWails = $true }
}
if ($needWails) {
    Write-Step "Installing wails3 CLI"
    & $goExe install "github.com/wailsapp/wails/v3/cmd/wails3@v3.0.0-beta.3"
    if ($LASTEXITCODE -ne 0) { throw "wails3 CLI install failed" }
}
if (-not (Test-Path $wailsExe)) { throw "wails3 CLI missing after install: $wailsExe" }

# --- goversioninfo ---
$goversioninfoExe = Join-Path $ToolBin "goversioninfo.exe"
if (-not (Test-Path $goversioninfoExe)) {
    Write-Step "Installing goversioninfo"
    & $goExe install "github.com/josephspurrier/goversioninfo/cmd/goversioninfo@b66839b"
    if ($LASTEXITCODE -ne 0) { throw "goversioninfo install failed" }
}
if (-not (Test-Path $goversioninfoExe)) { throw "goversioninfo missing: $goversioninfoExe" }

# --- MinGW toolchains for Wails UI CGO (amd64 via MSYS2 UCRT64, arm64 via llvm-mingw) ---
$ucrtBin = "C:\msys64\ucrt64\bin"
$ucrtGcc = Join-Path $ucrtBin "x86_64-w64-mingw32-gcc.exe"
$ucrtGxx = Join-Path $ucrtBin "x86_64-w64-mingw32-g++.exe"
if (-not (Test-Path $ucrtGcc) -or -not (Test-Path $ucrtGxx)) {
    throw "MSYS2 UCRT64 gcc/g++ not found under $ucrtBin"
}
$llvmZip = Join-Path $DownloadsDir "llvm-mingw-20261215-ucrt-x86_64.zip"
$llvmSha = "3a8a99a53ba23f48e8f9c41214e3170a97aeb1b0b7d9dd2eb4e2c514669a2797"
Download-File "https://github.com/mstorsjo/llvm-mingw/releases/download/20261215/llvm-mingw-20261215-ucrt-x86_64.zip" $llvmZip $llvmSha
$llvmParent = Join-Path $ToolchainsDir "llvm-mingw-20261215"
$llvmBin = Join-Path $llvmParent "llvm-mingw-20261215-ucrt-x86_64\bin"
$llvmClang = Join-Path $llvmBin "aarch64-w64-mingw32-clang.exe"
$llvmClangXx = Join-Path $llvmBin "aarch64-w64-mingw32-clang++.exe"
if (-not (Test-Path $llvmClang) -or -not (Test-Path $llvmClangXx)) {
    Write-Step "Extracting llvm-mingw 20261215"
    Expand-ArchiveTo $llvmZip $llvmParent
}
if (-not (Test-Path $llvmClang) -or -not (Test-Path $llvmClangXx)) {
    throw "llvm-mingw aarch64 clang missing under $llvmBin"
}

# --- NSIS 3.11 + EnVar and ShellExecAsUser plugins ---
$nsisZip = Join-Path $DownloadsDir "nsis-3.11.zip"
Download-File "https://prdownloads.sourceforge.net/nsis/nsis-3.11.zip" $nsisZip "c7d27f780ddb6cffb4730138cd1591e841f4b7edb155856901cdf5f214394fa1"
$nsisParent = Join-Path $ToolchainsDir "nsis"
$nsisDir = Join-Path $nsisParent "nsis-3.11"
$nsisExe = Join-Path $nsisDir "makensis.exe"
if (-not (Test-Path $nsisExe)) {
    Write-Step "Extracting NSIS 3.11"
    Expand-ArchiveTo $nsisZip $nsisParent
}
if (-not (Test-Path $nsisExe)) { throw "NSIS makensis missing: $nsisExe" }

$envarZip = Join-Path $DownloadsDir "EnVar_plugin.zip"
Download-File "https://nsis.sourceforge.io/mediawiki/images/7/7f/EnVar_plugin.zip" $envarZip "e9aa92de351345ed82795251d838f1ae9041ba35af9d381a5780c7843b01f56a"
$shellPlugin7z = Join-Path $DownloadsDir "ShellExecAsUser_amd64-Unicode.7z"
Download-File "https://nsis.sourceforge.io/mediawiki/images/6/68/ShellExecAsUser_amd64-Unicode.7z" $shellPlugin7z "0a55ea25c7330a92cec028eda8afcaf1b1a7092e0dfb77c21c8f654564b4ff9d"
$pluginStage = Join-Path $ToolchainsDir "nsis-plugins"
$envarDll = Join-Path $pluginStage "envar\Plugins\x86-unicode\EnVar.dll"
$shellDll = Join-Path $pluginStage "shell\Plugins\x86-unicode\ShellExecAsUser.dll"
if (-not (Test-Path $envarDll)) {
    Expand-ArchiveTo $envarZip (Join-Path $pluginStage "envar")
}
if (-not (Test-Path $shellDll)) {
    Expand-ArchiveTo $shellPlugin7z (Join-Path $pluginStage "shell")
}
foreach ($pdir in @("x86-unicode", "amd64-unicode")) {
    $dest = Join-Path $nsisDir "Plugins\$pdir"
    New-Item -ItemType Directory -Force -Path $dest | Out-Null
    Copy-Item -Force $envarDll $dest
    Copy-Item -Force $shellDll $dest
}

# --- WiX 6.0.2 (local dotnet tool + Util extension) ---
$dotnet = "C:\dotnet\dotnet.exe"
if (-not (Test-Path $dotnet)) {
    $dotnet = (Get-Command dotnet.exe).Source
}
$wixDir = Join-Path $ToolchainsDir "wix-6.0.2"
$wixExe = Join-Path $wixDir "wix.exe"
if (-not (Test-Path $wixExe)) {
    Write-Step "Installing WiX Toolset 6.0.2 into toolchain cache"
    New-Item -ItemType Directory -Force -Path $wixDir | Out-Null
    $env:DOTNET_CLI_TELEMETRY_OPTOUT = "1"
    $env:DOTNET_CLI_HOME = Join-Path $ToolchainsDir "dotnet-home"
    $env:NUGET_PACKAGES = Join-Path $ToolchainsDir "nuget-packages"
    & $dotnet tool install --tool-path $wixDir wix --version 6.0.2
    if ($LASTEXITCODE -ne 0) { throw "WiX tool install failed" }
}
if (-not (Test-Path $wixExe)) { throw "WiX wix.exe missing: $wixExe" }
$env:WIX_EXTENSIONS = Join-Path $ToolchainsDir "wix-extensions"
$utilDll = $null
if (Test-Path $env:WIX_EXTENSIONS) {
    $utilDll = Get-ChildItem -Path $env:WIX_EXTENSIONS -Recurse -Filter "WixToolset.Util.wixext.dll" -ErrorAction SilentlyContinue | Select-Object -First 1
}
if (-not $utilDll) {
    Write-Step "Adding WixToolset.Util.wixext 6.0.2"
    & $wixExe extension add --global "WixToolset.Util.wixext/6.0.2"
    if ($LASTEXITCODE -ne 0) { throw "WiX extension add failed" }
    if (Test-Path $env:WIX_EXTENSIONS) {
        $utilDll = Get-ChildItem -Path $env:WIX_EXTENSIONS -Recurse -Filter "WixToolset.Util.wixext.dll" -ErrorAction SilentlyContinue | Select-Object -First 1
    }
}
if (-not $utilDll) { throw "WixToolset.Util.wixext.dll not found after extension add" }

# --- wintun, Mesa opengl32.dll (amd64 parity with GitHub workflow), WebView2 bootstrapper ---
$wintunZip = Join-Path $DownloadsDir "wintun-0.14.1.zip"
Download-File "https://pkgs.netbird.io/wintun/wintun-0.14.1.zip" $wintunZip "07c256185d6ee3652e09fa55c0b673e2624b565e02c4b9091c79ca7d2f24ef51"
$wintunStage = Join-Path $ToolchainsDir "wintun-0.14.1"
if (-not (Test-Path (Join-Path $wintunStage "wintun\bin\amd64\wintun.dll"))) {
    Write-Step "Extracting wintun 0.14.1"
    Expand-ArchiveTo $wintunZip $wintunStage
}
foreach ($arch in @("amd64", "arm64")) {
    if (-not (Test-Path (Join-Path $wintunStage "wintun\bin\$arch\wintun.dll"))) {
        throw "wintun.dll missing for $arch"
    }
}

$mesa7z = Join-Path $DownloadsDir "MesaForWindows-x64-20.1.8.7z"
Download-File "https://downloads.fdossena.com/Projects/Mesa3D/Builds/MesaForWindows-x64-20.1.8.7z" $mesa7z "71c7cb64ec229a1d6b8d62fa08e1889ed2bd17c0eeede8689daf0f25cb31d6b9"
$mesaStage = Join-Path $ToolchainsDir "mesa-20.1.8.7"
$mesaDll = Join-Path $mesaStage "opengl32.dll"
if (-not (Test-Path $mesaDll)) {
    Write-Step "Extracting Mesa3D opengl32.dll"
    Expand-ArchiveTo $mesa7z $mesaStage
    $foundMesa = Get-ChildItem -Path $mesaStage -Recurse -Filter "opengl32.dll" | Select-Object -First 1
    if (-not $foundMesa) { throw "opengl32.dll not found in Mesa archive" }
    if ($foundMesa.FullName -ne $mesaDll) { Copy-Item -Force $foundMesa.FullName $mesaDll }
}

$webviewCache = Join-Path $DownloadsDir "MicrosoftEdgeWebview2Setup.exe"
if (-not (Test-Path $webviewCache)) {
    Download-File "https://go.microsoft.com/fwlink/p/?LinkId=2124703" $webviewCache
}

# --- Version numbers for Windows resources/installers ---
if ($Version -notmatch '^(\d+)\.(\d+)\.(\d+)') { throw "Unsupported version string: $Version" }
$verMajor = [int]$Matches[1]
$verMinor = [int]$Matches[2]
$verPatch = [int]$Matches[3]
$verBuild = 0
if ($Version -match '\.(\d+)$') {
    $verBuild = [int]$Matches[1]
} elseif ($BuildNumber -match '^\d+$') {
    $verBuild = [int]$BuildNumber
}
if ($verBuild -gt 65535) { $verBuild = $verBuild % 65536 }
$fileVersion = "$verMajor.$verMinor.$verPatch.$verBuild"

# --- Clean previous outputs ---
$artifactsRoot = $ArtifactsDir
if (-not [System.IO.Path]::IsPathRooted($artifactsRoot)) { $artifactsRoot = Join-Path $RepoRoot $artifactsRoot }
if (Test-Path $artifactsRoot) { Remove-Item -Recurse -Force $artifactsRoot }
New-Item -ItemType Directory -Force -Path $artifactsRoot | Out-Null
foreach ($arch in @("amd64", "arm64")) {
    $stage = Join-Path $RepoRoot "dist\netbird_windows_$arch"
    if (Test-Path $stage) { Remove-Item -Recurse -Force $stage }
    New-Item -ItemType Directory -Force -Path $stage | Out-Null
}
Remove-Item -Force -ErrorAction SilentlyContinue (Join-Path $RepoRoot "netbird-installer.exe")
Remove-Item -Force -ErrorAction SilentlyContinue (Join-Path $RepoRoot "client\resources_windows_amd64.syso")
Remove-Item -Force -ErrorAction SilentlyContinue (Join-Path $RepoRoot "client\resources_windows_arm64.syso")
Remove-Item -Force -ErrorAction SilentlyContinue (Join-Path $RepoRoot "client\ui\resources_windows_amd64.syso")
Remove-Item -Force -ErrorAction SilentlyContinue (Join-Path $RepoRoot "client\ui\resources_windows_arm64.syso")
Copy-Item -Force $webviewCache (Join-Path $RepoRoot "client\MicrosoftEdgeWebview2Setup.exe")

# --- Generate .syso version resources ---
Write-Step "Generating Windows version resources"
& $goversioninfoExe -64 -icon "client\ui\build\windows\icon.ico" -manifest "client\manifest.xml" `
    -product-name "NetBird" -copyright "NetBird GmbH" `
    -ver-major $verMajor -ver-minor $verMinor -ver-patch $verPatch -ver-build 0 `
    -file-version $fileVersion -product-version $fileVersion `
    -o "client\resources_windows_amd64.syso"
if ($LASTEXITCODE -ne 0) { throw "goversioninfo client amd64 failed" }
& $goversioninfoExe -arm -64 -icon "client\ui\build\windows\icon.ico" -manifest "client\manifest.xml" `
    -product-name "NetBird" -copyright "NetBird GmbH" `
    -ver-major $verMajor -ver-minor $verMinor -ver-patch $verPatch -ver-build 0 `
    -file-version $fileVersion -product-version $fileVersion `
    -o "client\resources_windows_arm64.syso"
if ($LASTEXITCODE -ne 0) { throw "goversioninfo client arm64 failed" }
& $goversioninfoExe -64 -icon "client\ui\build\windows\icon.ico" -manifest "client\ui\build\windows\wails.exe.manifest" `
    -product-name "NetBird-UI" -copyright "NetBird GmbH" `
    -ver-major $verMajor -ver-minor $verMinor -ver-patch $verPatch -ver-build 0 `
    -file-version $fileVersion -product-version $fileVersion `
    -o "client\ui\resources_windows_amd64.syso"
if ($LASTEXITCODE -ne 0) { throw "goversioninfo UI amd64 failed" }
& $goversioninfoExe -arm -64 -icon "client\ui\build\windows\icon.ico" -manifest "client\ui\build\windows\wails.exe.manifest" `
    -product-name "NetBird-UI" -copyright "NetBird GmbH" `
    -ver-major $verMajor -ver-minor $verMinor -ver-patch $verPatch -ver-build 0 `
    -file-version $fileVersion -product-version $fileVersion `
    -o "client\ui\resources_windows_arm64.syso"
if ($LASTEXITCODE -ne 0) { throw "goversioninfo UI arm64 failed" }

# --- Wails bindings + frontend ---
Write-Step "Generating Wails3 bindings"
Push-Location (Join-Path $RepoRoot "client\ui")
try {
    & $wailsExe generate bindings -clean=true -ts
    if ($LASTEXITCODE -ne 0) { throw "wails3 generate bindings failed" }
} finally { Pop-Location }

Write-Step "Installing frontend dependencies and building UI bundle"
Push-Location (Join-Path $RepoRoot "client\ui\frontend")
try {
    & $pnpmCmd install --frozen-lockfile
    if ($LASTEXITCODE -ne 0) { throw "pnpm install failed" }
    & $pnpmCmd build
    if ($LASTEXITCODE -ne 0) { throw "pnpm build failed" }
} finally { Pop-Location }

# --- Build Windows client daemons (CGO off) ---
$clientLdflags = "-s -w -X github.com/netbirdio/netbird/version.version=$Version -X main.commit=$Commit -X main.date=$BuildDate -X main.builtBy=jenkins"
$uiLdflags = "$clientLdflags -H windowsgui"
$env:GOOS = "windows"
foreach ($arch in @("amd64", "arm64")) {
    Write-Step "Building Windows client ${arch}"
    $out = Join-Path $RepoRoot "dist\netbird_windows_$arch\netbird.exe"
    $env:GOARCH = $arch
    $env:CGO_ENABLED = "0"
    Push-Location (Join-Path $RepoRoot "client")
    try {
        & $goExe build -trimpath -buildvcs=false -tags load_wgnt_from_rsrc -ldflags $clientLdflags -o $out .
        if ($LASTEXITCODE -ne 0) { throw "Windows client build failed for $arch" }
    } finally { Pop-Location }
}

# --- Build Windows Wails3 UI binaries (CGO on, same CC flags as GoReleaser) ---
foreach ($arch in @("amd64", "arm64")) {
    Write-Step "Building Windows UI ${arch}"
    $out = Join-Path $RepoRoot "dist\netbird_windows_$arch\netbird-ui.exe"
    $env:GOARCH = $arch
    $env:CGO_ENABLED = "1"
    if ($arch -eq "amd64") {
        $env:CC = $ucrtGcc
        $env:CXX = $ucrtGxx
        $env:Path = "$ucrtBin;$($env:Path)"
    } else {
        $env:CC = $llvmClang
        $env:CXX = $llvmClangXx
        $env:Path = "$llvmBin;$($env:Path)"
    }
    Push-Location (Join-Path $RepoRoot "client\ui")
    try {
        & $goExe build -trimpath -buildvcs=false -tags production -ldflags $uiLdflags -o $out .
        if ($LASTEXITCODE -ne 0) { throw "Windows UI build failed for $arch" }
    } finally { Pop-Location }
}

# --- Stage installer payloads ---
foreach ($arch in @("amd64", "arm64")) {
    $stage = Join-Path $RepoRoot "dist\netbird_windows_$arch"
    Copy-Item -Force (Join-Path $wintunStage "wintun\bin\$arch\wintun.dll") (Join-Path $stage "wintun.dll")
}
Copy-Item -Force $mesaDll (Join-Path $RepoRoot "dist\netbird_windows_amd64\opengl32.dll")

# --- Build NSIS installers ---
Write-Step "Building NSIS installers"
$env:APPVER = $fileVersion
foreach ($arch in @("amd64", "arm64")) {
    $wdir = if ($arch -eq "amd64") { "x64" } else { "arm64" }
    $outDir = Join-Path $artifactsRoot "windows\$wdir"
    New-Item -ItemType Directory -Force -Path $outDir | Out-Null
    $built = Join-Path $RepoRoot "netbird-installer.exe"
    Remove-Item -Force -ErrorAction SilentlyContinue $built
    Push-Location $RepoRoot
    try {
        & $nsisExe "/V4" "/DARCH=$arch" "client\installer.nsis"
        if ($LASTEXITCODE -ne 0) { throw "makensis failed for $arch" }
    } finally { Pop-Location }
    if (-not (Test-Path $built)) { throw "NSIS installer not produced for $arch" }
    $outExe = Join-Path $outDir "netbird_installer_${Version}_windows_${arch}.exe"
    Move-Item -Force $built $outExe
}

# --- Build MSI installers ---
Write-Step "Building MSI installers"
$env:NETBIRD_VERSION = $Version
foreach ($arch in @("amd64", "arm64")) {
    $wdir = if ($arch -eq "amd64") { "x64" } else { "arm64" }
    $wixArch = if ($arch -eq "amd64") { "x64" } else { "arm64" }
    $outDir = Join-Path $artifactsRoot "windows\$wdir"
    $outMsi = Join-Path $outDir "netbird_installer_${Version}_windows_${arch}.msi"
    Push-Location $RepoRoot
    try {
        & $wixExe build -arch $wixArch -ext $utilDll.FullName -o $outMsi "client\netbird.wxs" `
            -d "ProcessorArchitecture=$wixArch" -d "ArchSuffix=$arch"
        if ($LASTEXITCODE -ne 0) { throw "wix build failed for $arch" }
    } finally { Pop-Location }
    if (-not (Test-Path $outMsi)) { throw "MSI not produced for $arch" }
}

# --- Keep standalone client/UI binaries in the artifact archive too ---
foreach ($arch in @("amd64", "arm64")) {
    $wdir = if ($arch -eq "amd64") { "x64" } else { "arm64" }
    $standalone = Join-Path $artifactsRoot "windows\$wdir\standalone"
    New-Item -ItemType Directory -Force -Path $standalone | Out-Null
    Copy-Item -Force (Join-Path $RepoRoot "dist\netbird_windows_$arch\netbird.exe") (Join-Path $standalone "netbird.exe")
    Copy-Item -Force (Join-Path $RepoRoot "dist\netbird_windows_$arch\netbird-ui.exe") (Join-Path $standalone "netbird-ui.exe")
}

# --- Verify final outputs ---
foreach ($arch in @("amd64", "arm64")) {
    $wdir = if ($arch -eq "amd64") { "x64" } else { "arm64" }
    foreach ($ext in @("exe", "msi")) {
        $f = Join-Path $artifactsRoot "windows\$wdir\netbird_installer_${Version}_windows_${arch}.${ext}"
        if (-not (Test-Path $f)) { throw "Missing Windows installer artifact: $f" }
        if ((Get-Item $f).Length -lt 100000) { throw "Windows installer artifact too small: $f" }
    }
}

Write-Step "Windows build complete: $artifactsRoot\windows"
Get-ChildItem -Path (Join-Path $artifactsRoot "windows") -Recurse -File | ForEach-Object {
    Write-Host ("  {0} ({1} bytes)" -f $_.FullName, $_.Length)
}
