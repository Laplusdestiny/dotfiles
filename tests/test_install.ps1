<#
.SYNOPSIS
    Tests for scripts/install.ps1.
.DESCRIPTION
    Everything runs inside a temporary folder: USERPROFILE and APPDATA are
    pointed there while the tests run, so the real profile is never touched.
    Works on Windows PowerShell 5.1 and PowerShell 7 (Windows / Linux).
    On Windows, creating links needs Developer Mode or an elevated shell.
.EXAMPLE
    powershell -ExecutionPolicy Bypass -File tests\test_install.ps1
#>
$ErrorActionPreference = 'Stop'

$repo = Split-Path -Parent $PSScriptRoot
$tab = "`t"
# A space, brackets and non-ASCII characters, to catch quoting, wildcard and encoding mistakes
$rootName = 'dotfiles test [1] ' + [char]0x65E5 + [char]0x672C + ' ' + [guid]::NewGuid().ToString('N')
$root = Join-Path ([IO.Path]::GetTempPath()) $rootName
$savedProfile = $env:USERPROFILE
$savedAppData = $env:APPDATA
$script:failures = 0
$script:case = 0

function Assert($condition, [string]$what) {
    if ($condition) { Write-Host "  ok   $what" }
    else { Write-Host "  FAIL $what"; $script:failures++ }
}

# A fresh copy of the repository layout and an empty profile for each test
function New-Case([string]$name, [string[]]$mapping) {
    Write-Host $name
    $script:case++
    $dir = Join-Path $root "case$($script:case)"
    $case = @{
        Script  = Join-Path $dir 'repo/scripts/install.ps1'
        Dot     = Join-Path $dir 'repo/dotfiles'
        Profile = Join-Path $dir 'profile'
        AppData = Join-Path $dir 'profile/AppData/Roaming'
    }
    foreach ($d in (Split-Path $case.Script), $case.Dot, $case.Profile) { [void][IO.Directory]::CreateDirectory($d) }
    [IO.File]::Copy((Join-Path $repo 'scripts/install.ps1'), $case.Script)
    foreach ($f in '.gitconfig', 'jujutsu_config.toml', 'link.windows.conf') {
        [IO.File]::Copy((Join-Path $repo "dotfiles/$f"), (Join-Path $case.Dot $f))
    }
    if ($mapping) { [IO.File]::WriteAllLines((Join-Path $case.Dot 'link.windows.conf'), $mapping) }
    $case.Git = Join-Path $case.Profile '.gitconfig'
    $case.Jj = Join-Path $case.AppData 'jj/config.toml'
    $env:USERPROFILE = $case.Profile
    $env:APPDATA = $case.AppData
    return $case
}

function Invoke-Install($case, [switch]$Check) {
    $global:LASTEXITCODE = 0
    $out = & $case.Script -Check:$Check *>&1 | Out-String
    return @{ Code = $global:LASTEXITCODE; Out = $out }
}

function Get-Entry([string]$path) { Get-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue }

function Test-LinkTo([string]$path, [string]$target) {
    $item = Get-Entry $path
    if (-not $item -or $item.LinkType -ne 'SymbolicLink') { return $false }
    return [IO.Path]::GetFullPath(@($item.Target)[0]) -eq [IO.Path]::GetFullPath($target)
}

# New-Item in Windows PowerShell 5.1 refuses a missing target, so use mklink on Windows
function New-DanglingLink([string]$path, [string]$target) {
    if ($env:OS -eq 'Windows_NT') { [void](cmd /c mklink $path $target) }
    else { [void](New-Item -ItemType SymbolicLink -Path $path -Target $target -Force) }
    if (-not (Get-Entry $path)) { throw "could not prepare the test link $path" }
}

function Get-Backups([string]$path) {
    , @([IO.Directory]::GetFileSystemEntries((Split-Path $path)) | Where-Object { (Split-Path $_ -Leaf) -like "$(Split-Path $path -Leaf).*.bak" })
}

# Every entry below the profile, with its content or link target
function Get-Snapshot($case) {
    (Get-ChildItem -LiteralPath $case.Profile -Recurse -Force | Sort-Object FullName | ForEach-Object {
        $value = if ($_.LinkType) { "-> $(@($_.Target)[0])" } elseif (-not $_.PSIsContainer) { [IO.File]::ReadAllText($_.FullName) }
        "$($_.FullName) $value"
    }) -join "`n"
}

try {
    $c = New-Case 'creates links in an empty profile'
    $r = Invoke-Install $c
    Assert ($r.Code -eq 0) 'exit code 0'
    Assert (Test-LinkTo $c.Git (Join-Path $c.Dot '.gitconfig')) '.gitconfig is linked'
    Assert (Test-LinkTo $c.Jj (Join-Path $c.Dot 'jujutsu_config.toml')) 'jj config is linked, parent folder created'
    Assert ([IO.File]::ReadAllText($c.Git) -eq [IO.File]::ReadAllText((Join-Path $c.Dot '.gitconfig'))) 'content is readable through the link'

    Write-Host 'second run changes nothing'
    $before = Get-Snapshot $c
    $r = Invoke-Install $c
    Assert ($r.Code -eq 0) 'exit code 0'
    Assert ((Get-Snapshot $c) -eq $before) 'nothing changed, no backup made'

    $c = New-Case 'backs up existing files and links'
    [IO.File]::WriteAllText($c.Git, 'mine')
    [void][IO.Directory]::CreateDirectory((Split-Path $c.Jj))
    New-DanglingLink $c.Jj (Join-Path $c.Profile 'missing.toml')
    $r = Invoke-Install $c
    Assert ($r.Code -eq 0) 'exit code 0'
    Assert (Test-LinkTo $c.Git (Join-Path $c.Dot '.gitconfig')) '.gitconfig is linked'
    Assert (Test-LinkTo $c.Jj (Join-Path $c.Dot 'jujutsu_config.toml')) 'dangling link is replaced'
    $b = Get-Backups $c.Git
    Assert ($b.Count -eq 1 -and [IO.File]::ReadAllText($b[0]) -eq 'mine') 'original file is kept in the backup'
    Assert ($b.Count -eq 1 -and $b[0] -match '\.\d{8}-\d{6}\.bak$') 'backup name has a timestamp'
    $b = Get-Backups $c.Jj
    Assert ($b.Count -eq 1 -and (Test-LinkTo $b[0] (Join-Path $c.Profile 'missing.toml'))) 'original link is kept in the backup'

    $c = New-Case 'never overwrites an earlier backup'
    # Occupy every name the script could pick during the next minute
    $now = Get-Date
    foreach ($s in 0..60) { [IO.File]::WriteAllText("$($c.Git).$($now.AddSeconds($s).ToString('yyyyMMdd-HHmmss')).bak", 'old backup') }
    [IO.File]::WriteAllText($c.Git, 'mine')
    $r = Invoke-Install $c
    $b = Get-Backups $c.Git
    $texts = @($b | ForEach-Object { [IO.File]::ReadAllText($_) })
    Assert ($r.Code -eq 0) 'exit code 0'
    Assert (@($texts | Where-Object { $_ -eq 'old backup' }).Count -eq 61) 'earlier backups are intact'
    Assert (@($texts | Where-Object { $_ -eq 'mine' }).Count -eq 1) 'new backup has its own name'

    $c = New-Case '-Check only reports'
    [IO.File]::WriteAllText($c.Git, 'mine')
    $before = Get-Snapshot $c
    $r = Invoke-Install $c -Check
    Assert ($r.Code -eq 0) 'exit code 0'
    Assert ((Get-Snapshot $c) -eq $before) 'nothing changed'
    Assert ($r.Out -match 'backed up' -and $r.Out -match 'will be created') 'reports what would happen'
    [void](Invoke-Install $c)
    $r = Invoke-Install $c -Check
    Assert (([regex]::Matches($r.Out, 'already linked')).Count -eq 2) 'reports correct links'

    $c = New-Case 'reads the mapping file as UTF-8, with CRLF, comments and blank lines' @(
        ('# ' + [char]0x5BFE + [char]0x5FDC + "`r"), "`r", (".gitconfig$tab%USERPROFILE%\" + [char]0x8A2D + [char]0x5B9A + "\.gitconfig`r"))
    $r = Invoke-Install $c
    Assert ($r.Code -eq 0) 'exit code 0'
    Assert (Test-LinkTo (Join-Path $c.Profile ([string][char]0x8A2D + [char]0x5B9A + '/.gitconfig')) (Join-Path $c.Dot '.gitconfig')) 'link is created in a non-ASCII folder'

    $bad = [ordered]@{
        'source file is missing'       = "nothing.conf$tab%USERPROFILE%\nothing.conf"
        'variable is not defined'      = ".gitconfig$tab%DOTFILES_NO_SUCH_VAR%\.gitconfig"
        'line has no tab'              = '.gitconfig %USERPROFILE%\.gitconfig'
        'destination is not absolute'  = ".gitconfig${tab}some\.gitconfig"
    }
    foreach ($name in $bad.Keys) {
        $c = New-Case "stops before any change: $name" @(".gitconfig$tab%USERPROFILE%\.gitconfig", $bad[$name])
        [IO.File]::WriteAllText($c.Git, 'mine')
        $before = Get-Snapshot $c
        $r = Invoke-Install $c
        Assert ($r.Code -eq 1) 'exit code 1'
        Assert ((Get-Snapshot $c) -eq $before) 'nothing changed'
    }

    $c = New-Case 'restores everything when a later entry fails' @(
        ".gitconfig$tab%USERPROFILE%\.gitconfig", "jujutsu_config.toml$tab%USERPROFILE%\blocker\config.toml")
    [IO.File]::WriteAllText($c.Git, 'mine')
    [IO.File]::WriteAllText((Join-Path $c.Profile 'blocker'), 'a file where a folder is needed')
    $before = Get-Snapshot $c
    $r = Invoke-Install $c
    Assert ($r.Code -eq 1) 'exit code 1'
    Assert ((Get-Snapshot $c) -eq $before) 'the first entry is back to its original state'

    # The two cases below replace New-Item, which install.ps1 uses for links on PowerShell 7 only
    if ($PSVersionTable.PSVersion.Major -ge 6) {
        $realNewItem = Get-Command New-Item -CommandType Cmdlet
        $global:linkCalls = 0
        function global:New-Item {
            if ($args -contains 'SymbolicLink' -and ++$global:linkCalls -ge $global:failFrom) { throw 'simulated failure' }
            & $realNewItem @args
        }
        try {
            $c = New-Case 'stops before the backup when links are not allowed'
            [IO.File]::WriteAllText($c.Git, 'mine')
            $before = Get-Snapshot $c
            $global:linkCalls = 0; $global:failFrom = 1
            $r = Invoke-Install $c
            Assert ($r.Code -eq 1) 'exit code 1'
            Assert ((Get-Snapshot $c) -eq $before) 'nothing changed'
            Assert ($r.Out -match 'Developer Mode' -and $r.Out -match 'administrator') 'explains what to do'

            $c = New-Case 'restores the backup when creating the link fails'
            [IO.File]::WriteAllText($c.Git, 'mine')
            $global:linkCalls = 0; $global:failFrom = 2
            $r = Invoke-Install $c
            Assert ($r.Code -eq 1) 'exit code 1'
            Assert ([IO.File]::ReadAllText($c.Git) -eq 'mine' -and -not (Get-Entry $c.Git).LinkType) 'original file is back in place'
            Assert ((Get-Backups $c.Git).Count -eq 0) 'no backup is left behind'
        }
        finally { Remove-Item function:global:New-Item }
    }
    else { Write-Host 'skipped on Windows PowerShell 5.1: simulated link failures' }
}
finally {
    $env:USERPROFILE = $savedProfile
    $env:APPDATA = $savedAppData
    if ([IO.Directory]::Exists($root)) { Remove-Item -LiteralPath $root -Recurse -Force }
}

if ($script:failures) { Write-Host "$($script:failures) check(s) failed"; exit 1 }
Write-Host 'All checks passed'
