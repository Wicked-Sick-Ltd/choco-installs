Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Parent $PSScriptRoot
$testScript = Join-Path $repoRoot 'tests/test_node_install_path.py'

& python3 $testScript
if ($LASTEXITCODE -ne 0) {
    throw "test_node_install_path.py failed with exit code $LASTEXITCODE"
}
