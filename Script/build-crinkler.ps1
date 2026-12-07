param(
    [string]$CrinklerPath,
    [switch]$BuildTinyImport,
    [switch]$EnableFloatPrintf,
    [string]$OutputDirectory
)

$ErrorActionPreference = 'Stop'

$projectRoot = Split-Path -Parent $PSScriptRoot
$sourceDir = Join-Path $projectRoot 'src'
$objectDir = Join-Path $projectRoot 'build\crinkler-x86'
$outputDir = if ([string]::IsNullOrWhiteSpace($OutputDirectory)) {
    Join-Path $projectRoot 'dist'
} elseif ([IO.Path]::IsPathRooted($OutputDirectory)) {
    $OutputDirectory
} else {
    Join-Path $projectRoot $OutputDirectory
}
$programFilesX86 = ${env:ProgramFiles(x86)}

if ([string]::IsNullOrWhiteSpace($CrinklerPath)) {
    $crinklerCommand = Get-Command Crinkler.exe -ErrorAction SilentlyContinue
    if ($null -ne $crinklerCommand) {
        $CrinklerPath = $crinklerCommand.Source
    } else {
        $siblingCrinkler = Join-Path (Split-Path -Parent $projectRoot) 'Crinkler\releases\crinkler30b\Win32\Crinkler.exe'
        if (Test-Path $siblingCrinkler) {
            $CrinklerPath = $siblingCrinkler
        } else {
            throw 'Pass -CrinklerPath or add Crinkler.exe to PATH.'
        }
    }
}
if (-not (Test-Path $CrinklerPath)) {
    throw "Crinkler executable not found: $CrinklerPath"
}

$sdkLibRoot = Join-Path $programFilesX86 'Windows Kits\10\Lib'
$sdkDirs = Get-ChildItem $sdkLibRoot -Directory | Where-Object {
    Test-Path (Join-Path $_.FullName 'um\x86\WS2_32.Lib')
}
$sdkDir = $sdkDirs | Sort-Object { [version]$_.Name } -Descending | Select-Object -First 1
if ($null -eq $sdkDir) {
    throw 'Could not find the Windows SDK x86 import libraries.'
}
$umLibDir = Join-Path $sdkDir.FullName 'um\x86'

$vsRoot = Join-Path $programFilesX86 'Microsoft Visual Studio\2022'
$vcLibDirs = foreach ($edition in Get-ChildItem $vsRoot -Directory) {
    $toolsRoot = Join-Path $edition.FullName 'VC\Tools\MSVC'
    if (Test-Path $toolsRoot) {
        Get-ChildItem $toolsRoot -Directory | ForEach-Object {
            Join-Path $_.FullName 'lib\x86'
        }
    }
}
$vcLibDir = $vcLibDirs | Where-Object { Test-Path (Join-Path $_ 'libcmt.lib') } | Select-Object -First 1
if ($null -eq $vcLibDir) {
    throw 'Could not find the Visual C++ x86 libcmt.lib runtime helper library.'
}

$compiler = Get-Command clang-cl -ErrorAction Stop
New-Item -ItemType Directory -Path $objectDir, $outputDir -Force | Out-Null

$defines = @(
    '-DMG_ENABLE_IPV6=0'
    '-DMG_ENABLE_SSI=0'
    '-DMG_ENABLE_LOG=0'
    '-DMG_ENABLE_MD5=0'
    '-DMG_ENABLE_HEALTH=0'
    '-DMG_ENABLE_MDASH=0'
    '-DMG_ENABLE_TCPIP=0'
    '-DMG_ENABLE_LWIP=0'
    '-DMG_ENABLE_FREERTOS_TCP=0'
    '-DMG_ENABLE_RL=0'
    '-DMG_ENABLE_FREERTOS=0'
    '-DMG_ENABLE_FATFS=0'
    '-DMG_ENABLE_LFS=0'
    '-DMG_ENABLE_POSIX_FS=1'
    '-DMG_TLS=MG_TLS_NONE'
    '-DMG_OTA=MG_OTA_NONE'
    '-DMG_CRINKLER=1'
)

$defines += if ($EnableFloatPrintf) {
    '-DMG_ENABLE_FLOAT_PRINTF=1'
} else {
    '-DMG_ENABLE_FLOAT_PRINTF=0'
}

foreach ($unit in @('main', 'mongoose')) {
    $compileArgs = @(
        '--target=i686-pc-windows-msvc'
        '/nologo'
        '/c'
        '/O1'
        '/clang:-Oz'
        '/GS-'
        '/Zl'
        '/MT'
        '/TC'
        '/std:c11'
    ) + $defines + @(
        "/I$sourceDir"
        (Join-Path $sourceDir "$unit.c")
        "/Fo:$(Join-Path $objectDir "$unit.obj")"
    )
    & $compiler.Source @compileArgs
    if ($LASTEXITCODE -ne 0) {
        throw "Clang failed to compile $unit.c with exit code $LASTEXITCODE"
    }
}

$resourceCompiler = (Get-Command windres -ErrorAction Stop).Source
& $resourceCompiler -DMG_CRINKLER=1 -I $sourceDir -F pe-i386 -O coff -i (Join-Path $sourceDir 'tray.rc') -o (Join-Path $objectDir 'tray.obj')
if ($LASTEXITCODE -ne 0) { throw "windres failed to create Crinkler resources with exit code $LASTEXITCODE" }
& $resourceCompiler -I $sourceDir -F pe-i386 -O res -i (Join-Path $sourceDir 'tray.rc') -o (Join-Path $objectDir 'tray.res')
if ($LASTEXITCODE -ne 0) { throw "windres failed to compile tray resources with exit code $LASTEXITCODE" }

$resourceBytes = [IO.File]::ReadAllBytes((Join-Path $objectDir 'tray.res'))
function Read-ResourceIdentifier([byte[]]$bytes, [ref]$offset) {
    $value = [BitConverter]::ToUInt16($bytes, $offset.Value)
    $offset.Value += 2
    if ($value -eq 65535) {
        $value = [BitConverter]::ToUInt16($bytes, $offset.Value)
        $offset.Value += 2
        return [int]$value
    }
    if ($value -eq 0) { return '' }
    $name = [Text.StringBuilder]::new()
    while ($value -ne 0) {
        [void]$name.Append([char]$value)
        $value = [BitConverter]::ToUInt16($bytes, $offset.Value)
        $offset.Value += 2
    }
    return $name.ToString()
}

$dialogTemplate = $null
$offset = 0
while ($offset -lt $resourceBytes.Length) {
    if ($resourceBytes.Length - $offset -lt 8) { throw 'Malformed Windows resource file.' }
    $recordStart = $offset
    $dataSize = [BitConverter]::ToUInt32($resourceBytes, $offset)
    $headerSize = [BitConverter]::ToUInt32($resourceBytes, $offset + 4)
    $identifierOffset = $offset + 8
    $type = Read-ResourceIdentifier $resourceBytes ([ref]$identifierOffset)
    $name = Read-ResourceIdentifier $resourceBytes ([ref]$identifierOffset)
    $dataOffset = $recordStart + $headerSize
    if ($headerSize -lt ($identifierOffset - $recordStart) -or $dataOffset + $dataSize -gt $resourceBytes.Length) {
        throw 'Malformed Windows resource record.'
    }
    if ($type -eq 5 -and $name -eq 300) {
        $dialogTemplate = [byte[]]::new($dataSize)
        [Array]::Copy($resourceBytes, $dataOffset, $dialogTemplate, 0, $dataSize)
        break
    }
    $offset = [int](($dataOffset + $dataSize + 3) -band -4)
}
if ($null -eq $dialogTemplate) { throw 'IDD_SETTINGS was not found in tray.rc resources.' }
$templateLines = for ($i = 0; $i -lt $dialogTemplate.Length; $i += 16) {
    $end = [Math]::Min($i + 15, $dialogTemplate.Length - 1)
    '  ' + (($dialogTemplate[$i..$end] | ForEach-Object { '0x{0:X2}' -f $_ }) -join ', ') + ','
}
$templateSource = "__declspec(align(4)) const unsigned char mg_settings_template[] = {`r`n$($templateLines -join "`r`n")`r`n};`r`nconst unsigned int mg_settings_template_size = $($dialogTemplate.Length);`r`n"
$templateSourceFile = Join-Path $objectDir 'settings-template.c'
[IO.File]::WriteAllText($templateSourceFile, $templateSource, [Text.Encoding]::ASCII)

$templateCompileArgs = @(
    '--target=i686-pc-windows-msvc', '/nologo', '/c', '/O1', '/clang:-Oz', '/GS-', '/Zl',
    '/MT', '/TC', '/std:c11', "/Fo:$(Join-Path $objectDir 'settings-template.obj')", $templateSourceFile
)
& $compiler.Source @templateCompileArgs
if ($LASTEXITCODE -ne 0) { throw "Clang failed to compile embedded settings template with exit code $LASTEXITCODE" }

$iconFile = [IO.File]::ReadAllBytes((Join-Path $sourceDir 'systray.ico'))
$iconSize = [BitConverter]::ToUInt32($iconFile, 14)
$iconOffset = [BitConverter]::ToUInt32($iconFile, 18)
if ($iconOffset + $iconSize -gt $iconFile.Length) { throw 'Malformed tray icon file.' }
$iconBytes = [byte[]]::new($iconSize)
[Array]::Copy($iconFile, $iconOffset, $iconBytes, 0, $iconSize)
$iconValues = ($iconBytes | ForEach-Object { '0x{0:X2}' -f $_ }) -join ', '
$iconSource = "__declspec(align(16)) const unsigned char mg_systray_icon[] = {$iconValues};`r`nconst unsigned int mg_systray_icon_size = $($iconBytes.Length);`r`n"
$iconSourceFile = Join-Path $objectDir 'icon-data.c'
[IO.File]::WriteAllText($iconSourceFile, $iconSource, [Text.Encoding]::ASCII)
$iconCompileArgs = @(
    '--target=i686-pc-windows-msvc', '/nologo', '/c', '/O1', '/clang:-Oz', '/GS-', '/Zl',
    '/MT', '/TC', '/std:c11', "/Fo:$(Join-Path $objectDir 'icon-data.obj')", $iconSourceFile
)
& $compiler.Source @iconCompileArgs
if ($LASTEXITCODE -ne 0) { throw "Clang failed to compile embedded tray icon with exit code $LASTEXITCODE" }

$linkInputs = @(
    (Join-Path $objectDir 'main.obj')
    (Join-Path $objectDir 'mongoose.obj')
    (Join-Path $objectDir 'icon-data.obj')
    (Join-Path $objectDir 'settings-template.obj')
    (Join-Path $objectDir 'tray.obj')
    (Join-Path $umLibDir 'WS2_32.Lib')
    (Join-Path $umLibDir 'kernel32.Lib')
    (Join-Path $umLibDir 'User32.Lib')
    (Join-Path $umLibDir 'Shell32.Lib')
    (Join-Path $umLibDir 'Advapi32.Lib')
    (Join-Path $vcLibDir 'libcmt.lib')
)

$variants = @(@{ Name = 'http-server-crinkler-x86.exe'; Extra = @() })
if ($BuildTinyImport) {
    $variants += @{ Name = 'http-server-crinkler-tiny-x86.exe'; Extra = @('/TINYHEADER', '/TINYIMPORT') }
}

foreach ($variant in $variants) {
    $outputFile = Join-Path $outputDir $variant.Name
    $logFile = Join-Path $objectDir ($variant.Name + '.link.log')
    $linkArgs = @(
        '/CRINKLER'
        '/ENTRY:CrinklerEntry'
        '/SUBSYSTEM:WINDOWS'
        '/HASHSIZE:1'
        '/COMPMODE:SLOW'
    ) + $variant.Extra + @('/OUT:' + $outputFile) + $linkInputs
    & $CrinklerPath @linkArgs *> $logFile
    $linkExit = $LASTEXITCODE
    Get-Content $logFile
    if ($linkExit -ne 0) {
        throw "Crinkler failed to build $($variant.Name) with exit code $linkExit. See $logFile"
    }
    Write-Output "Built $outputFile"
}

Copy-Item (Join-Path $projectRoot 'web_root\*') $outputDir -Recurse -Force

