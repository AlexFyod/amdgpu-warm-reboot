#requires -Version 5.1
# Compile with the real Windows SDK and AMD headers. No service or reboot required.
param([string] $SdkArchive)
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$installer = Join-Path $root 'install-amdgpu-warm-reboot-windows.ps1'
$errors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile($installer, [ref]$null, [ref]$errors)
if ($errors) { throw ($errors -join [Environment]::NewLine) }

# Exercise only the two prompt functions, without running any installer actions.
foreach ($statement in $ast.EndBlock.Statements) {
    if ($statement -is [Management.Automation.Language.FunctionDefinitionAst] -and
        $statement.Name -in @('Select-AmdAdapter', 'Read-CrossOSMode')) {
        . ([scriptblock]::Create($statement.Extent.Text))
    }
}
function Read-Host($Prompt) { return $answers.Dequeue() }
$answers = [Collections.Generic.Queue[string]]::new()
$card = '1002-744C-12341043-C8'
$igpu = '1002-164E-00000000-00'
$lines = @("$igpu`tIntegrated", "$card`tRX 7900 XTX")
if ((Select-AmdAdapter @($lines[1]) '') -ne $card) { throw 'Single adapter selection failed.' }
if ((Select-AmdAdapter $lines $igpu) -ne $igpu) { throw 'Explicit adapter selection failed.' }
$answers.Enqueue('0')
$answers.Enqueue('2')
if ((Select-AmdAdapter $lines '') -ne $card) { throw 'Interactive GPU selection failed.' }
$answers.Enqueue('q')
if ($null -ne (Select-AmdAdapter $lines '')) { throw 'GPU cancellation failed.' }
$rejected = $false
try {
    Select-AmdAdapter @($lines[1], $lines[1]) $card
} catch {
    $rejected = $_.Exception.Message -like 'Expected exactly one adapter*'
}
if (!$rejected) { throw 'Ambiguous selection was not rejected.' }
$answers.Enqueue('')
$answers.Enqueue('y')
$answers.Enqueue('q')
if ($false -ne (Read-CrossOSMode)) { throw 'Standard mode should be the default.' }
if ($true -ne (Read-CrossOSMode)) { throw 'Cross-OS mode selection failed.' }
if ($null -ne (Read-CrossOSMode)) { throw 'Mode cancellation failed.' }

$out = Join-Path $PSScriptRoot ('Windows build ' + [IO.Path]::GetRandomFileName())
try {
    & (Join-Path $root 'windows\build.ps1') -OutputDirectory $out -SdkArchive $SdkArchive
    if (!(Test-Path -LiteralPath (Join-Path $out 'GPUPerfAPIDX12-x64.dll'))) {
        throw 'Missing runtime DLL.'
    }
    $exe = Join-Path $out 'amdgpu-warm-reboot.exe'
    & $exe --help
    if ($LASTEXITCODE -ne 0) { throw 'Cannot start utility.' }
    & $exe --list
    if ($LASTEXITCODE -ne 0) { throw 'DXGI discovery failed.' }
} finally {
    if (Test-Path -LiteralPath $out) { Remove-Item -LiteralPath $out -Recurse -Force }
}
