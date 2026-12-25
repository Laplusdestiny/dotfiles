<#
.SYNOPSIS
    Links the dotfiles into the Windows user profile.
.DESCRIPTION
    Reads dotfiles/link.windows.conf ("file name<TAB>destination") and creates a
    symbolic link for each entry. An existing file or link is renamed to
    "<name>.<yyyyMMdd-HHmmss>.bak" first. If anything fails, all changes made by
    the run are undone.

    Creating links needs Developer Mode (Settings > System > For developers) or
    a shell started as administrator.
.PARAMETER Check
    Only show the current state. Nothing is changed.
.EXAMPLE
    .\scripts\install.ps1 -Check
.EXAMPLE
    .\scripts\install.ps1
.EXAMPLE
    powershell -ExecutionPolicy Bypass -File scripts\install.ps1 -Check

    Use this form when the execution policy blocks the script.
#>
[CmdletBinding()]
param([switch]$Check)

# Keep this file ASCII only: Windows PowerShell 5.1 misreads UTF-8 without a BOM.

$ErrorActionPreference = 'Stop'
$dotfilesDir = Join-Path (Split-Path -Parent $PSScriptRoot) 'dotfiles'
$configFile = Join-Path $dotfilesDir 'link.windows.conf'

# Returns the parsed mapping. Problems are stored per entry so that -Check can show them.
function Read-Mapping {
    if (-not [IO.File]::Exists($configFile)) { throw "$configFile not found" }
    $number = 0
    foreach ($line in [IO.File]::ReadAllLines($configFile, [Text.Encoding]::UTF8)) {
        $number++
        if ($line.Trim() -eq '' -or $line.StartsWith('#')) { continue }
        $file, $dest = $line.Split([char[]]"`t", 2)
        $entry = [pscustomobject]@{ File = $file.Trim(); Source = ''; Dest = "$dest".Trim(); Problem = '' }
        if (-not $entry.File -or -not $entry.Dest) {
            $entry.Problem = "line ${number}: expected 'file name<TAB>destination'"
            $entry
            continue
        }
        $entry.Source = Join-Path $dotfilesDir $entry.File
        $expanded = [Environment]::ExpandEnvironmentVariables($entry.Dest)
        $expanded = $expanded.Replace('\', [IO.Path]::DirectorySeparatorChar)
        if ($expanded -match '%[^%\\/]+%') { $entry.Problem = "line ${number}: $($Matches[0]) is not defined" }
        elseif (-not [IO.Path]::IsPathRooted($expanded)) { $entry.Problem = "line ${number}: destination is not an absolute path" }
        else {
            $entry.Dest = [IO.Path]::GetFullPath($expanded)
            if (-not [IO.File]::Exists($entry.Source)) { $entry.Problem = "source file not found: $($entry.Source)" }
        }
        $entry
    }
}

# Unlike Test-Path, this also finds links whose target is missing
function Get-Entry([string]$path) {
    Get-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
}

function Get-LinkTarget($item) {
    if ($item.LinkType -ne 'SymbolicLink') { return $null }
    $target = @($item.Target)[0]
    if (-not [IO.Path]::IsPathRooted($target)) { $target = Join-Path (Split-Path -Parent $item.FullName) $target }
    return [IO.Path]::GetFullPath($target)
}

function Test-Linked($entry) {
    $item = Get-Entry $entry.Dest
    return [bool]($item -and (Get-LinkTarget $item) -eq [IO.Path]::GetFullPath($entry.Source))
}

function New-Symlink([string]$path, [string]$target) {
    if ($PSVersionTable.PSEdition -ne 'Desktop') {
        [void](New-Item -ItemType SymbolicLink -Path $path -Target $target)
        return
    }
    # New-Item in Windows PowerShell 5.1 insists on administrator rights even in
    # Developer Mode, so call the Windows API with the "allow unprivileged" flag (2).
    if (-not ('DotfilesSymlink' -as [type])) {
        Add-Type -TypeDefinition @'
using System.ComponentModel;
using System.Runtime.InteropServices;
public static class DotfilesSymlink {
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.U1)]
    static extern bool CreateSymbolicLinkW(string link, string target, uint flags);
    public static void Create(string link, string target) {
        if (CreateSymbolicLinkW(link, target, 2)) return;
        int error = Marshal.GetLastWin32Error();
        if (error == 87) { // ERROR_INVALID_PARAMETER: Windows without that flag
            if (CreateSymbolicLinkW(link, target, 0)) return;
            error = Marshal.GetLastWin32Error();
        }
        throw new Win32Exception(error);
    }
}
'@
    }
    [DotfilesSymlink]::Create($path, $target)
}

# Try a link in the temporary folder, so that a missing privilege is found before touching any file
function Assert-CanLink {
    $probe = Join-Path ([IO.Path]::GetTempPath()) ('dotfiles-link-' + [guid]::NewGuid().ToString('N'))
    try { New-Symlink $probe $configFile }
    catch {
        throw ("cannot create symbolic links: $($_.Exception.Message)`n" +
            "Turn on Developer Mode (Settings > System > For developers), or run this from a PowerShell started as administrator.`n" +
            "No files were changed.")
    }
    finally { if (Get-Entry $probe) { [IO.File]::Delete($probe) } }
}

function Move-Entry([string]$from, [string]$to) {
    if ((Get-Entry $from).PSIsContainer) { [IO.Directory]::Move($from, $to) } else { [IO.File]::Move($from, $to) }
}

function Get-BackupPath([string]$path) {
    $base = "$path.$(Get-Date -Format 'yyyyMMdd-HHmmss')"
    $candidate = "$base.bak"
    for ($i = 1; Get-Entry $candidate; $i++) { $candidate = "$base-$i.bak" }
    return $candidate
}

function Show-State($entries) {
    Write-Host "Config file: $configFile"
    foreach ($entry in $entries) {
        $item = if ($entry.Problem) { $null } else { Get-Entry $entry.Dest }
        $state = if ($entry.Problem) { "ERROR: $($entry.Problem)" }
        elseif (-not $item) { 'does not exist (will be created)' }
        elseif (Test-Linked $entry) { 'already linked' }
        elseif ($item.LinkType) { "link to $(@($item.Target)[0]) (will be backed up)" }
        else { 'file or folder exists (will be backed up)' }
        Write-Host ''
        Write-Host "$($entry.File) -> $($entry.Dest)"
        Write-Host "  $state"
    }
    Write-Host ''
    Write-Host 'Nothing was changed. Run without -Check to create the links.'
}

function Undo-Changes($changes) {
    for ($i = $changes.Count - 1; $i -ge 0; $i--) {
        $change = $changes[$i]
        try {
            if (Test-Linked $change.Entry) { [IO.File]::Delete($change.Entry.Dest) }
            if ($change.Backup) {
                Move-Entry $change.Backup $change.Entry.Dest
                Write-Host "Restored: $($change.Entry.Dest)"
            }
        }
        catch {
            Write-Host "Could not restore $($change.Entry.Dest): $($_.Exception.Message)"
            if ($change.Backup) { Write-Host "  The original is at $($change.Backup)" }
        }
    }
}

function Install-Links($entries) {
    $changes = New-Object System.Collections.ArrayList
    try {
        foreach ($entry in $entries) {
            [void][IO.Directory]::CreateDirectory((Split-Path -Parent $entry.Dest))
            $change = [pscustomobject]@{ Entry = $entry; Backup = '' }
            if (Get-Entry $entry.Dest) {
                $backup = Get-BackupPath $entry.Dest
                Move-Entry $entry.Dest $backup
                $change.Backup = $backup
                Write-Host "Backed up: $($entry.Dest) -> $backup"
            }
            [void]$changes.Add($change)
            New-Symlink $entry.Dest $entry.Source
            Write-Host "Linked: $($entry.Dest) -> $($entry.Source)"
        }
    }
    catch {
        Write-Host "Failed, undoing the changes: $($_.Exception.Message)"
        Undo-Changes $changes
        throw
    }
}

try {
    $entries = @(Read-Mapping)
    $problems = @($entries | Where-Object { $_.Problem })
    if ($Check) {
        Show-State $entries
        if ($problems) { exit 1 }
        exit 0
    }
    if ($problems) { throw "$(($problems | ForEach-Object { $_.Problem }) -join "`n")`nNo files were changed." }

    $todo = @($entries | Where-Object { -not (Test-Linked $_) })
    if ($todo) {
        Assert-CanLink
        Install-Links $todo
    }
    Write-Host "Done! ($($todo.Count) linked, $($entries.Count - $todo.Count) already linked)"
    exit 0
}
catch {
    Write-Host "Error: $($_.Exception.Message)"
    exit 1
}
