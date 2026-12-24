<#
.SYNOPSIS
    One-click installer for laptop-power-switcher.

.DESCRIPTION
    1. Auto-detects integrated GPU (iGPU) and dedicated GPU (dGPU) InstanceIds
       and writes them into config.json.
    2. Checks available Windows power plans and vendor ACPI/WMI support.
    3. Registers a Windows Task Scheduler task triggered by Kernel-Power
       Event ID 105 (AC charger plugged in / unplugged).
    4. Creates a Desktop recovery shortcut to restore Plugged-In (Max Performance)
       mode in a single double-click.

    Compatible with Windows PowerShell 5.1 and PowerShell 7+.

.PARAMETER TaskName
    Name of the Task Scheduler entry. Defaults to 'LaptopPowerSwitcher'.

.PARAMETER ShortcutName
    File name of the Desktop recovery shortcut (without .lnk).

.PARAMETER DryRun
    Previews hardware detection, task registration, and shortcut creation
    without modifying config.json, Task Scheduler, or the Desktop.

.EXAMPLE
    .\setup.ps1 -DryRun

.EXAMPLE
    .\setup.ps1
#>

[CmdletBinding()]
param(
    [Parameter()]
    [string]$TaskName = 'LaptopPowerSwitcher',

    [Parameter()]
    [string]$ShortcutName = 'Restore Laptop Power (Plugged-In)',

    [Parameter()]
    [switch]$DryRun
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$scriptRoot = $PSScriptRoot
if ([string]::IsNullOrWhiteSpace($scriptRoot)) {
    $scriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
}

$configPath = Join-Path $scriptRoot 'config.json'
$switchScriptPath = Join-Path $scriptRoot 'switch.ps1'

if (-not (Test-Path -Path $configPath)) {
    Write-Error "config.json not found at '$configPath'."
    exit 1
}
if (-not (Test-Path -Path $switchScriptPath)) {
    Write-Error "switch.ps1 not found at '$switchScriptPath'."
    exit 1
}

# Import helper modules for hardware & power plan detection
. (Join-Path $scriptRoot 'modules\power.ps1')
. (Join-Path $scriptRoot 'modules\gpu.ps1')

function Test-SetupElevated {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Write-Utf8NoBomFile {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Content
    )
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($Path, $Content, $utf8NoBom)
}

Write-Host ''
Write-Host '=== laptop-power-switcher Setup ===' -ForegroundColor White
if ($DryRun) {
    Write-Host '  Mode: DRY-RUN (no files, tasks, or shortcuts will be changed)' -ForegroundColor Cyan
}

if (-not $DryRun -and -not (Test-SetupElevated)) {
    Write-Host ''
    Write-Host '  [ERROR] Please run setup.ps1 in an Administrator PowerShell window.' -ForegroundColor Red
    Write-Host '          Task Scheduler registration with Highest privileges requires elevation.' -ForegroundColor Yellow
    exit 1
}

# --- Step 1: Load config.json ---
$config = Get-Content -Path $configPath -Raw -Encoding UTF8 | ConvertFrom-Json

# --- Step 2: Auto-detect iGPU and dGPU InstanceIds ---
Write-Host ''
Write-Host '[1/4] Detecting display adapters (iGPU & dGPU)...' -ForegroundColor White

$configModified = $false
try {
    $gpuScan = Find-GpuAdapters -Config $config

    if ($gpuScan.IntegratedGpu) {
        $igpu = $gpuScan.IntegratedGpu
        Write-Host "  iGPU detected : $($igpu.FriendlyName)" -ForegroundColor Green
        Write-Host "  InstanceId    : $($igpu.InstanceId) (Status=$($igpu.Status))" -ForegroundColor Gray
        $config.hardware.igpu_instance_id = [string]$igpu.InstanceId
        $config.hardware.igpu_friendly_name = [string]$igpu.FriendlyName
        $configModified = $true
    }
    else {
        Write-Host '  [WARNING] Could not auto-detect an integrated GPU. Check hardware.igpu_match_keywords in config.json.' -ForegroundColor Yellow
    }

    if ($gpuScan.DedicatedGpu) {
        $dgpu = $gpuScan.DedicatedGpu
        Write-Host "  dGPU detected : $($dgpu.FriendlyName)" -ForegroundColor Green
        Write-Host "  InstanceId    : $($dgpu.InstanceId) (Status=$($dgpu.Status))" -ForegroundColor Gray
        $config.hardware.dgpu_instance_id = [string]$dgpu.InstanceId
        $config.hardware.dgpu_friendly_name = [string]$dgpu.FriendlyName
        $configModified = $true
    }
    else {
        Write-Host '  [WARNING] Could not auto-detect a dedicated GPU.' -ForegroundColor Yellow
        Write-Host '            If Eco Mode is currently enabled, switch back to Standard Mode and re-run setup.ps1.' -ForegroundColor Yellow
    }
}
catch {
    Write-Host "  [WARNING] GPU enumeration failed: $($_.Exception.Message)" -ForegroundColor Yellow
}

# --- Step 3: Check Power Plans & ACPI/WMI Support ---
Write-Host ''
Write-Host '[2/4] Checking power plans and ACPI/WMI interface...' -ForegroundColor White

try {
    $plans = @(Get-PowerPlans)
    $pluggedPlan = Resolve-PowerPlan -Mode 'PluggedIn' -PowerConfig $config.power -AvailablePlans $plans
    $batteryPlan = Resolve-PowerPlan -Mode 'Battery' -PowerConfig $config.power -AvailablePlans $plans

    if ($pluggedPlan -and $pluggedPlan.Exists) {
        Write-Host "  PluggedIn plan: '$($pluggedPlan.Name)' ($($pluggedPlan.Guid))" -ForegroundColor Green
        if ([string]::IsNullOrWhiteSpace([string]$config.power.plugged_in_plan_guid)) {
            $config.power.plugged_in_plan_guid = $pluggedPlan.Guid
            $configModified = $true
        }
    }
    else {
        Write-Host '  PluggedIn plan: High Performance not listed (normal on Modern Standby; PERFBOOSTMODE will still toggle).' -ForegroundColor Yellow
    }

    if ($batteryPlan -and $batteryPlan.Exists) {
        Write-Host "  Battery plan  : '$($batteryPlan.Name)' ($($batteryPlan.Guid))" -ForegroundColor Green
        if ([string]::IsNullOrWhiteSpace([string]$config.power.battery_plan_guid)) {
            $config.power.battery_plan_guid = $batteryPlan.Guid
            $configModified = $true
        }
    }
    else {
        Write-Host '  Battery plan  : Power Saver not listed (normal on Modern Standby; PERFBOOSTMODE=0 will still apply).' -ForegroundColor Yellow
    }
}
catch {
    Write-Host "  [WARNING] Power plan check failed: $($_.Exception.Message)" -ForegroundColor Yellow
}

$acpiAvailable = Test-AcpiGpuInterfaceAvailable -GpuConfig $config.gpu
if ($acpiAvailable) {
    Write-Host "  ACPI/WMI      : $($config.gpu.acpi_method_namespace)\$($config.gpu.acpi_class_name) found (Eco Mode supported)." -ForegroundColor Green
}
else {
    Write-Host "  ACPI/WMI      : $($config.gpu.acpi_method_namespace)\$($config.gpu.acpi_class_name) not found (will use PnP fallback)." -ForegroundColor Yellow
}

if ($configModified) {
    if ($DryRun) {
        Write-Host "  [DRY-RUN] Would update config.json with detected GPU InstanceIds and power plan GUIDs." -ForegroundColor Cyan
    }
    else {
        $json = $config | ConvertTo-Json -Depth 10
        Write-Utf8NoBomFile -Path $configPath -Content $json
        Write-Host "  Updated config.json successfully." -ForegroundColor Green
    }
}

# --- Step 4: Register Task Scheduler Event ID 105 Trigger ---
Write-Host ''
Write-Host "[3/4] Registering Task Scheduler trigger (Kernel-Power Event ID 105)..." -ForegroundColor White

$currentUser = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
$psExe = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
$psArgs = "-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$switchScriptPath`" -Mode Auto"

# XML-escape dynamic fields so paths with spaces or special characters work reliably
$xmlAuthor   = [System.Security.SecurityElement]::Escape($currentUser)
$xmlUserId   = [System.Security.SecurityElement]::Escape($currentUser)
$xmlCommand  = [System.Security.SecurityElement]::Escape($psExe)
$xmlArgs     = [System.Security.SecurityElement]::Escape($psArgs)
$xmlWorkDir  = [System.Security.SecurityElement]::Escape($scriptRoot)
$xmlTaskDesc = [System.Security.SecurityElement]::Escape(
    'Zero-idle-drain AC/battery power switcher triggered by Microsoft-Windows-Kernel-Power Event ID 105.'
)

# InteractiveToken ensures display refresh rate (user32.dll) and HKCU GPU preferences
# execute inside the active user desktop session while HighestAvailable avoids UAC prompts.
$taskXml = @"
<?xml version="1.0" encoding="UTF-16"?>
<Task version="1.2" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <RegistrationInfo>
    <Author>$xmlAuthor</Author>
    <Description>$xmlTaskDesc</Description>
  </RegistrationInfo>
  <Triggers>
    <EventTrigger>
      <Enabled>true</Enabled>
      <Subscription>&lt;QueryList&gt;&lt;Query Id="0" Path="System"&gt;&lt;Select Path="System"&gt;*[System[Provider[@Name='Microsoft-Windows-Kernel-Power'] and EventID=105]]&lt;/Select&gt;&lt;/Query&gt;&lt;/QueryList&gt;</Subscription>
    </EventTrigger>
  </Triggers>
  <Principals>
    <Principal id="Author">
      <UserId>$xmlUserId</UserId>
      <LogonType>InteractiveToken</LogonType>
      <RunLevel>HighestAvailable</RunLevel>
    </Principal>
  </Principals>
  <Settings>
    <MultipleInstancesPolicy>Queue</MultipleInstancesPolicy>
    <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>
    <StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>
    <AllowHardTerminate>true</AllowHardTerminate>
    <StartWhenAvailable>true</StartWhenAvailable>
    <RunOnlyIfNetworkAvailable>false</RunOnlyIfNetworkAvailable>
    <IdleSettings>
      <StopOnIdleEnd>false</StopOnIdleEnd>
      <RestartOnIdle>false</RestartOnIdle>
    </IdleSettings>
    <AllowStartOnDemand>true</AllowStartOnDemand>
    <Enabled>true</Enabled>
    <Hidden>true</Hidden>
    <RunOnlyIfIdle>false</RunOnlyIfIdle>
    <WakeToRun>false</WakeToRun>
    <ExecutionTimeLimit>PT1M</ExecutionTimeLimit>
    <Priority>7</Priority>
  </Settings>
  <Actions Context="Author">
    <Exec>
      <Command>$xmlCommand</Command>
      <Arguments>$xmlArgs</Arguments>
      <WorkingDirectory>$xmlWorkDir</WorkingDirectory>
    </Exec>
  </Actions>
</Task>
"@

if ($DryRun) {
    Write-Host "  [DRY-RUN] Would register scheduled task '$TaskName' for user '$currentUser'." -ForegroundColor Cyan
    Write-Host "  [DRY-RUN] Command: $psExe $psArgs" -ForegroundColor Gray
}
else {
    Register-ScheduledTask -TaskName $TaskName -Xml $taskXml -Force | Out-Null
    Write-Host "  Registered scheduled task '$TaskName' successfully." -ForegroundColor Green
}

# --- Step 5: Create Desktop Restore Shortcut ---
Write-Host ''
Write-Host '[4/4] Creating Desktop recovery shortcut...' -ForegroundColor White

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
$restoreArgs = "-NoProfile -ExecutionPolicy Bypass -File `"$switchScriptPath`" -Mode PluggedIn"

if ([string]::IsNullOrWhiteSpace($shortcutPath)) {
    Write-Host '  [WARNING] Could not resolve Desktop folder path; skipped recovery shortcut creation.' -ForegroundColor Yellow
}
elseif ($DryRun) {
    Write-Host "  [DRY-RUN] Would create shortcut: $shortcutPath" -ForegroundColor Cyan
}
else {
    $shell = New-Object -ComObject WScript.Shell
    $shortcut = $shell.CreateShortcut($shortcutPath)
    $shortcut.TargetPath = $psExe
    $shortcut.Arguments = $restoreArgs
    $shortcut.WorkingDirectory = $scriptRoot
    $shortcut.Description = 'Restores Plugged-In Max Performance mode (dGPU on, Turbo Boost on, 144Hz, brightness & RGB restored).'
    $shortcut.Save()
    [System.Runtime.InteropServices.Marshal]::ReleaseComObject($shortcut) | Out-Null
    [System.Runtime.InteropServices.Marshal]::ReleaseComObject($shell) | Out-Null

    # Set the "Run as administrator" bit (0x20 at byte offset 0x15) so double-clicking
    # the recovery shortcut can always re-enable the dGPU and ACPI/WMI settings.
    try {
        $lnkBytes = [System.IO.File]::ReadAllBytes($shortcutPath)
        $lnkBytes[0x15] = $lnkBytes[0x15] -bor 0x20
        [System.IO.File]::WriteAllBytes($shortcutPath, $lnkBytes)
    }
    catch {
        Write-Host '  [WARNING] Shortcut created, but could not set Run-as-Administrator flag automatically.' -ForegroundColor Yellow
    }

    Write-Host "  Created shortcut: $shortcutPath" -ForegroundColor Green
}

Write-Host ''
if ($DryRun) {
    Write-Host 'Dry-run complete. Re-run setup.ps1 as Administrator (without -DryRun) to install.' -ForegroundColor Cyan
}
else {
    Write-Host 'Setup complete!' -ForegroundColor Green
    Write-Host 'Recommended next steps:' -ForegroundColor White
    Write-Host '  1. Preview Battery mode safely : .\switch.ps1 -Mode Battery -DryRun' -ForegroundColor Gray
    Write-Host '  2. Preview PluggedIn mode      : .\switch.ps1 -Mode PluggedIn -DryRun' -ForegroundColor Gray
    Write-Host '  3. Unplug/re-plug AC charger and check logs\switch_history.csv' -ForegroundColor Gray
}
Write-Host ''
