<#
.SYNOPSIS
    Cleanly uninstalls laptop-power-switcher and restores default settings.

.DESCRIPTION
    1. Removes the Task Scheduler Event ID 105 task.
    2. Removes the Desktop recovery shortcut.
    3. Restores Plugged-In (Max Performance) settings via switch.ps1 (unless -SkipRestore).
    4. Optionally removes generated log and state files (if -RemoveLogs is passed).

    Compatible with Windows PowerShell 5.1 and PowerShell 7+.

.PARAMETER TaskName
    Name of the Task Scheduler entry to remove. Defaults to 'LaptopPowerSwitcher'.

.PARAMETER ShortcutName
    File name of the Desktop recovery shortcut (without .lnk).

.PARAMETER SkipRestore
    Unregisters the task and removes the shortcut without running switch.ps1 -Mode PluggedIn.

.PARAMETER RemoveLogs
    Also deletes generated CSV, text logs, and state.json inside the logs directory.

.PARAMETER DryRun
    Previews uninstall actions without removing anything or changing hardware states.
#>

[CmdletBinding()]
param(
    [Parameter()]
    [string]$TaskName = 'LaptopPowerSwitcher',

    [Parameter()]
    [string]$ShortcutName = 'Restore Laptop Power (Plugged-In)',

    [Parameter()]
    [switch]$SkipRestore,

    [Parameter()]
    [switch]$RemoveLogs,

    [Parameter()]
    [switch]$DryRun
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$scriptRoot = $PSScriptRoot
if ([string]::IsNullOrWhiteSpace($scriptRoot)) {
    $scriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
}

$switchScriptPath = Join-Path $scriptRoot 'switch.ps1'

function Test-UninstallElevated {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

Write-Host ''
Write-Host '=== laptop-power-switcher Uninstall ===' -ForegroundColor White
if ($DryRun) {
    Write-Host '  Mode: DRY-RUN (no changes will be made)' -ForegroundColor Cyan
}

if (-not $DryRun -and -not (Test-UninstallElevated)) {
    Write-Host ''
    Write-Host '  [ERROR] Please run uninstall.ps1 in an Administrator PowerShell window.' -ForegroundColor Red
    exit 1
}

# --- Step 1: Remove Scheduled Task ---
Write-Host ''
Write-Host '[1/5] Removing Task Scheduler task...' -ForegroundColor White
$existingTask = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
if ($existingTask) {
    if ($DryRun) {
        Write-Host "  [DRY-RUN] Would unregister scheduled task '$TaskName'." -ForegroundColor Cyan
    }
    else {
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
        Write-Host "  Removed scheduled task '$TaskName'." -ForegroundColor Green
    }
}
else {
    Write-Host "  Scheduled task '$TaskName' not found (already removed)." -ForegroundColor DarkGray
}

# --- Step 2: Re-enable Competing ASUS Tasks (if disabled) ---
Write-Host ''
Write-Host '[2/5] Checking competing ASUS tasks to re-enable...' -ForegroundColor White
$competingTasks = @(
    [PSCustomObject]@{ Path = '\';      Name = 'ASUSSmartDisplayControl'; Label = '\ASUSSmartDisplayControl' },
    [PSCustomObject]@{ Path = '\ASUS\'; Name = 'AcPowerNotification';     Label = '\ASUS\AcPowerNotification' }
)
foreach ($ct in $competingTasks) {
    $taskObj = Get-ScheduledTask -TaskPath $ct.Path -TaskName $ct.Name -ErrorAction SilentlyContinue
    if (-not $taskObj) {
        Write-Host "  $($ct.Label) not found (skipped)." -ForegroundColor DarkGray
    }
    elseif ($taskObj.State -ne 'Disabled') {
        Write-Host "  $($ct.Label) is already enabled (State=$($taskObj.State))." -ForegroundColor DarkGray
    }
    elseif ($DryRun) {
        Write-Host "  [DRY-RUN] Would re-enable $($ct.Label)." -ForegroundColor Cyan
    }
    else {
        try {
            Enable-ScheduledTask -TaskPath $ct.Path -TaskName $ct.Name -ErrorAction Stop | Out-Null
            Write-Host "  Re-enabled $($ct.Label)." -ForegroundColor Green
        }
        catch {
            Write-Host "  [WARNING] Failed to re-enable $($ct.Label): $($_.Exception.Message)" -ForegroundColor Yellow
        }
    }
}

# --- Step 3: Remove Desktop Recovery Shortcut ---
Write-Host ''
Write-Host '[3/5] Removing Desktop recovery shortcut...' -ForegroundColor White
$desktopPath = [Environment]::GetFolderPath('Desktop')
if ([string]::IsNullOrWhiteSpace($desktopPath) -and -not [string]::IsNullOrWhiteSpace($env:USERPROFILE)) {
    $desktopPath = Join-Path $env:USERPROFILE 'Desktop'
}
$shortcutPath = if (-not [string]::IsNullOrWhiteSpace($desktopPath)) {
    Join-Path $desktopPath "$ShortcutName.lnk"
}
else {
    ''
}
if ([string]::IsNullOrWhiteSpace($shortcutPath)) {
    Write-Host '  [WARNING] Could not resolve Desktop folder path; skipped shortcut removal.' -ForegroundColor Yellow
}
else {
    $shortcutExists = $false
    try {
        $shortcutExists = Test-Path -Path $shortcutPath -ErrorAction Stop
    }
    catch {
        Write-Host "  [WARNING] Cannot access shortcut path '$shortcutPath': $($_.Exception.Message)" -ForegroundColor Yellow
    }

    if ($shortcutExists) {
        if ($DryRun) {
            Write-Host "  [DRY-RUN] Would delete shortcut '$shortcutPath'." -ForegroundColor Cyan
        }
        else {
            Remove-Item -Path $shortcutPath -Force
            Write-Host "  Removed shortcut '$shortcutPath'." -ForegroundColor Green
        }
    }
    else {
        Write-Host "  Shortcut '$shortcutPath' not found (already removed or inaccessible)." -ForegroundColor DarkGray
    }
}

# --- Step 3: Restore Default / Plugged-In Settings ---
Write-Host ''
Write-Host '[4/5] Restoring default Plugged-In settings...' -ForegroundColor White
if ($SkipRestore) {
    Write-Host '  Skipped (-SkipRestore specified).' -ForegroundColor DarkGray
}
elseif (Test-Path -Path $switchScriptPath) {
    if ($DryRun) {
        Write-Host '  [DRY-RUN] Would run: switch.ps1 -Mode PluggedIn -DryRun' -ForegroundColor Cyan
        & $switchScriptPath -Mode PluggedIn -DryRun
    }
    else {
        & $switchScriptPath -Mode PluggedIn
    }
}
else {
    Write-Host "  [WARNING] switch.ps1 not found at '$switchScriptPath'; skipped restoring settings." -ForegroundColor Yellow
}

# --- Step 4: Optional Log Cleanup ---
Write-Host ''
Write-Host '[5/5] Cleaning up generated logs...' -ForegroundColor White
if ($RemoveLogs) {
    $logDir = Join-Path $scriptRoot 'logs'
    if (Test-Path -Path $logDir) {
        $filesToRemove = @(Get-ChildItem -Path $logDir -File | Where-Object { $_.Name -ne '.gitkeep' })
        if ($filesToRemove.Count -eq 0) {
            Write-Host '  No generated log files found.' -ForegroundColor DarkGray
        }
        else {
            foreach ($file in $filesToRemove) {
                if ($DryRun) {
                    Write-Host "  [DRY-RUN] Would delete '$($file.FullName)'." -ForegroundColor Cyan
                }
                else {
                    Remove-Item -Path $file.FullName -Force
                    Write-Host "  Deleted '$($file.Name)'." -ForegroundColor Green
                }
            }
        }
    }
}
else {
    Write-Host '  Kept logs\ directory (pass -RemoveLogs to delete CSV/log/state files).' -ForegroundColor DarkGray
}

Write-Host ''
Write-Host 'Uninstall complete.' -ForegroundColor Green
Write-Host ''
