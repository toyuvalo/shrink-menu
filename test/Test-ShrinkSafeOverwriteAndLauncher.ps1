# Test-ShrinkSafeOverwriteAndLauncher.ps1
# Unit tests for:
#   1. Complete-ShrinkOverwrite (safe copy/replace-verify; move failure / 0-byte preserves original)
#   2. ShrinkMenuLauncher.cs unique GUID batch list filenames
#   3. install.ps1 copies shrink.ps1 next to ShrinkMenu.exe
#   4. Version parity across shrink.ps1, ShrinkMenu.iss, ShrinkMenuLauncher.cs
# Run: powershell -NoProfile -ExecutionPolicy Bypass -File test\Test-ShrinkSafeOverwriteAndLauncher.ps1
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot

$passed = 0
$failed = 0
function Assert-True {
    param([bool]$Cond, [string]$Msg)
    if ($Cond) {
        Write-Host "PASS $Msg"
        $script:passed++
    } else {
        Write-Host "FAIL $Msg"
        $script:failed++
    }
}

# Load Complete-ShrinkOverwrite from shrink.ps1 via AST (script itself opens WinForms)
$shrinkPath = Join-Path $root 'shrink.ps1'
$ast = [System.Management.Automation.Language.Parser]::ParseFile($shrinkPath, [ref]$null, [ref]$null)
$fn = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Complete-ShrinkOverwrite' }, $true) | Select-Object -First 1
Assert-True ($null -ne $fn) "Complete-ShrinkOverwrite function exists in shrink.ps1"
if ($fn) { . ([scriptblock]::Create($fn.Extent.Text)) }

$shrinkText = [System.IO.File]::ReadAllText($shrinkPath)
Assert-True ($shrinkText -notmatch 'Remove-Item\s+-LiteralPath\s+\$job\.OutPath') "shrink.ps1 never deletes `$job.OutPath before replacement"

$tmpRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("shrink-test-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $tmpRoot -Force | Out-Null
try {
    # Test 1: Cross-directory successful overwrite replaces target and cleans up temp/backup
    $srcDir = Join-Path $tmpRoot 'src_vol'
    $dstDir = Join-Path $tmpRoot 'dst_vol'
    New-Item -ItemType Directory -Path $srcDir, $dstDir -Force | Out-Null

    $origFile = Join-Path $dstDir 'photo.jpg'
    $tmpFile  = Join-Path $srcDir 'shrunk.jpg'
    [System.IO.File]::WriteAllText($origFile, 'ORIGINAL-BYTES-12345')
    [System.IO.File]::WriteAllText($tmpFile, 'SHRUNK-BYTES')

    $ok = Complete-ShrinkOverwrite -TmpPath $tmpFile -OutPath $origFile
    Assert-True ($ok -eq $true) "Cross-dir overwrite returns true"
    Assert-True ([System.IO.File]::ReadAllText($origFile) -eq 'SHRUNK-BYTES') "Cross-dir overwrite writes new bytes"
    Assert-True (-not (Test-Path -LiteralPath $tmpFile)) "Cross-dir overwrite cleans up source temp file"
    $leftovers = @(Get-ChildItem -LiteralPath $dstDir -Force | Where-Object { $_.Name -ne 'photo.jpg' })
    Assert-True ($leftovers.Count -eq 0) "Cross-dir overwrite leaves no staging/backup leftovers"

    # Test 2: Zero-byte temp file is rejected and original is untouched
    $orig2 = Join-Path $dstDir 'keep_zero.mp4'
    $zeroTmp = Join-Path $srcDir 'empty.mp4'
    [System.IO.File]::WriteAllText($orig2, 'IMPORTANT-VIDEO-DATA')
    [System.IO.File]::WriteAllBytes($zeroTmp, [byte[]]@())

    $ok2 = Complete-ShrinkOverwrite -TmpPath $zeroTmp -OutPath $orig2
    Assert-True ($ok2 -eq $false) "Zero-byte temp file rejected"
    Assert-True ((Test-Path -LiteralPath $orig2) -and ([System.IO.File]::ReadAllText($orig2) -eq 'IMPORTANT-VIDEO-DATA')) "Zero-byte temp preserves original bytes"

    # Test 3: Copy failure (simulated cross-volume transfer error) preserves original completely
    $orig3 = Join-Path $dstDir 'keep_copy_fail.mp3'
    $tmp3  = Join-Path $srcDir 'shrunk3.mp3'
    [System.IO.File]::WriteAllText($orig3, 'ORIGINAL-AUDIO-DATA')
    [System.IO.File]::WriteAllText($tmp3, 'NEW-AUDIO')

    $copyFailResult = & {
        function Copy-Item { throw [System.IO.IOException]::new("simulated cross-volume disk full") }
        Complete-ShrinkOverwrite -TmpPath $tmp3 -OutPath $orig3
    }
    Assert-True ($copyFailResult -eq $false) "Transfer/copy failure returns false"
    Assert-True ((Test-Path -LiteralPath $orig3) -and ([System.IO.File]::ReadAllText($orig3) -eq 'ORIGINAL-AUDIO-DATA')) "Transfer/copy failure preserves original untouched"

    # Test 4: Locked destination file causes atomic replace failure while preserving original
    $orig4 = Join-Path $dstDir 'locked.png'
    $tmp4  = Join-Path $srcDir 'shrunk4.png'
    [System.IO.File]::WriteAllText($orig4, 'LOCKED-ORIGINAL-PNG')
    [System.IO.File]::WriteAllText($tmp4, 'NEW-PNG')
    $lockStream = [System.IO.File]::Open($orig4, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
    try {
        $ok4 = Complete-ShrinkOverwrite -TmpPath $tmp4 -OutPath $orig4
    } finally {
        $lockStream.Dispose()
    }
    Assert-True ($ok4 -eq $false) "Locked destination replace failure returns false"
    Assert-True ((Test-Path -LiteralPath $orig4) -and ([System.IO.File]::ReadAllText($orig4) -eq 'LOCKED-ORIGINAL-PNG')) "Locked destination preserves original bytes"
    $stageLeft = @(Get-ChildItem -LiteralPath $dstDir -Force -Filter '.shrink_*')
    Assert-True ($stageLeft.Count -eq 0) "Failed replace cleans up temporary stage/backup files"

    # Test 5: Launcher compiles with csc.exe and generates unique GUID batch filenames
    $launcherCs = Join-Path $root 'launcher\ShrinkMenuLauncher.cs'
    $csc = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
    if (-not (Test-Path $csc)) { $csc = Join-Path $env:WINDIR 'Microsoft.NET\Framework\v4.0.30319\csc.exe' }
    $testExe = Join-Path $tmpRoot 'ShrinkMenuTest.exe'
    & $csc /nologo /target:winexe /optimize+ /r:Microsoft.CSharp.dll "/out:$testExe" $launcherCs
    Assert-True (($LASTEXITCODE -eq 0) -and (Test-Path -LiteralPath $testExe)) "ShrinkMenuLauncher.cs compiles cleanly"

    $asmBytes = [System.IO.File]::ReadAllBytes($testExe)
    $asm = [System.Reflection.Assembly]::Load($asmBytes)
    $launcherType = $asm.GetType('ShrinkMenuLauncher')
    $makeList = $launcherType.GetMethod('MakeListFilePath', [System.Reflection.BindingFlags]'Static,NonPublic,Public')
    Assert-True ($null -ne $makeList) "ShrinkMenuLauncher.MakeListFilePath exists"
    if ($makeList) {
        $p1 = $makeList.Invoke($null, [object[]]@([string]$tmpRoot))
        $p2 = $makeList.Invoke($null, [object[]]@([string]$tmpRoot))
        Assert-True ($p1 -ne $p2) "Two MakeListFilePath calls produce distinct filenames ($p1 vs $p2)"
        Assert-True ([IO.Path]::GetFileName($p1) -match '^shrink_menu_[0-9a-f]{32}\.txt$') "Batch filename uses 32-hex GUID pattern"
        Assert-True ([IO.Path]::GetFileName($p1) -ne 'shrink_menu_batch.txt') "Does not use colliding fixed shrink_menu_batch.txt"
    }

    # Test 6: install.ps1 copies shrink.ps1 into launcher folder
    $installText = [System.IO.File]::ReadAllText((Join-Path $root 'install.ps1'))
    Assert-True ($installText -match 'Copy-Item\b[^\r\n]*\$scriptPath[^\r\n]*Split-Path[^\r\n]*\$launcherPath') "install.ps1 copies shrink.ps1 next to ShrinkMenu.exe"

    # Test 7: Version parity across shrink.ps1, ShrinkMenu.iss, ShrinkMenuLauncher.cs
    $issText = [System.IO.File]::ReadAllText((Join-Path $root 'installer\ShrinkMenu.iss'))
    $csText  = [System.IO.File]::ReadAllText($launcherCs)
    $vPs  = ([regex]::Match($shrinkText, '\$scriptVersion\s*=\s*"([^"]+)"')).Groups[1].Value
    $vIss = ([regex]::Match($issText, '#define AppVersion "([^"]+)"')).Groups[1].Value
    $vCs  = ([regex]::Match($csText, 'AssemblyVersion\("(\d+\.\d+\.\d+)\.0"\)')).Groups[1].Value
    Assert-True (($vPs -ne '') -and ($vPs -eq $vIss) -and ($vPs -eq $vCs)) "Version matches across shrink.ps1 ($vPs), ShrinkMenu.iss ($vIss), ShrinkMenuLauncher.cs ($vCs)"
} finally {
    if (Test-Path -LiteralPath $tmpRoot) {
        Remove-Item -LiteralPath $tmpRoot -Recurse -Force
    }
}

Write-Host "Summary: $passed passed, $failed failed"
if ($failed -gt 0) { exit 1 }
exit 0
