$ErrorActionPreference = "Stop"

$RootDir = Split-Path -Parent $PSScriptRoot
$EngineDir = Join-Path $RootDir "engine"
$BinDir = Join-Path $RootDir "bin"
$OutPath = Join-Path $BinDir "qaero-engine.exe"

$Version = if ($env:QAERO_VERSION) { $env:QAERO_VERSION } else { "0.1.0-dev" }
$Commit = if ($env:QAERO_COMMIT) {
  $env:QAERO_COMMIT
} else {
  try {
    (git -C $RootDir rev-parse --short HEAD 2>$null).Trim()
  } catch {
    "unknown"
  }
}
if (-not $Commit) { $Commit = "unknown" }
$BuildDate = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")

New-Item -ItemType Directory -Force -Path $BinDir | Out-Null

$LdFlags = "-s -w -X qaero.nvim/engine/internal/app.Version=$Version -X qaero.nvim/engine/internal/app.Commit=$Commit -X qaero.nvim/engine/internal/app.BuildDate=$BuildDate"

Write-Host "Building $OutPath..."
Push-Location $EngineDir
try {
  $env:CGO_ENABLED = "0"
  & go build -trimpath -ldflags $LdFlags -o $OutPath ./cmd/qaero-engine
  if ($LASTEXITCODE -ne 0) {
    exit $LASTEXITCODE
  }
} finally {
  Pop-Location
}

Write-Host "Built $OutPath"
