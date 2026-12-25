<#
.SYNOPSIS
    Automated first-time setup wizard for laptop-power-switcher.

.DESCRIPTION
    1. Verifies Administrator privileges (prints clear elevation instructions if needed).
    2. Auto-detects Windows power plan GUIDs, display refresh rates, and iGPU/dGPU
       names & InstanceIds (read-only; never toggles ACPI/WMI Eco Mode).
    3. Generates config.json automatically if missing, or backs up an existing
       config.json to config.json.bak before updating.
    4. Prompts the user to pick a default preset (1=Battery, 2=CoolGaming, 3=MaxPerformance).
    5. Registers or updates the LaptopPowerSwitcher Scheduled Task triggered on
       Microsoft-Windows-Kernel-Power Event ID 105 (AC plug/unplug).
    6. Creates an elevated Desktop recovery shortcut.
    7. Validates config.json with ConvertFrom-Json and prints a summary.

    Compatible with Windows PowerShell 5.1 and PowerShell 7+.

.PARAMETER TaskName
    Name of the Task Scheduler entry. Defaults to 'LaptopPowerSwitcher'.

.PARAMETER ShortcutName
    File name of the Desktop recovery shortcut (without .lnk).

.PARAMETER DefaultPreset
    Optional preset to skip the interactive 1/2/3 menu (Battery, CoolGaming, MaxPerformance).

.PARAMETER DisableCompetingTasks
    Opt-in switch to stop & disable competing ASUS tasks
    (\ASUSSmartDisplayControl and \ASUS\AcPowerNotification) without prompting.

.PARAMETER DryRun
    Previews hardware detection, preset config, task registration, and shortcut
    creation without modifying files, Task Scheduler, or the Desktop.

.EXAMPLE
    .\setup.ps1

.EXAMPLE
    .\setup.ps1 -DefaultPreset CoolGaming -DryRun
#>

[CmdletBinding()]
param(
    [Parameter()]
    [string]$TaskName = 'LaptopPowerSwitcher',

    [Parameter()]
    [string]$ShortcutName = 'Restore Laptop Power (Plugged-In)',

    [Parameter()]
    [ValidateSet('', 'Battery', 'CoolGaming', 'MaxPerformance')]
    [string]$DefaultPreset = '',

    [Parameter()]
    [switch]$DisableCompetingTasks,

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
$backupPath = Join-Path $scriptRoot 'config.json.bak'
$switchScriptPath = Join-Path $scriptRoot 'switch.ps1'

if (-not (Test-Path -Path $switchScriptPath)) {
    Write-Error "switch.ps1 not found at '$switchScriptPath'."
    exit 1
}

# Import helper modules for read-only hardware, power plan, and display detection
. (Join-Path $scriptRoot 'modules\power.ps1')
. (Join-Path $scriptRoot 'modules\display.ps1')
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

function New-DefaultConfigObject {
    return [ordered]@{
        schema_version = '1.1'
        vendor_profile = 'asus_acpi_v1'
        activePreset   = 'CoolGaming'
        presets        = [ordered]@{
            Battery = [ordered]@{
                description       = 'Power saving: 60Hz, low brightness, Turbo Boost disabled (0), max CPU 99%, dGPU toggle off.'
                plan_guid         = ''
                perf_boost_mode   = 0
                proc_throttle_max = 99
                refresh_hz        = 60
                brightness        = 30
                gpu_enabled       = $false
                rgb_brightness    = 0
            }
            CoolGaming = [ordered]@{
                description       = 'Balanced AC gaming (Recommended): 144Hz, Efficient Aggressive boost (4) to reduce 95C+ spikes, max CPU 100%, dGPU toggle off.'
                plan_guid         = ''
                perf_boost_mode   = 4
                proc_throttle_max = 100
                refresh_hz        = 144
                brightness        = 80
                gpu_enabled       = $false
                rgb_brightness    = 2
            }
            MaxPerformance = [ordered]@{
                description       = 'Full AC performance: 144Hz, Aggressive boost (2), max CPU 100%, dGPU toggle off.'
                plan_guid         = ''
                perf_boost_mode   = 2
                proc_throttle_max = 100
                refresh_hz        = 144
                brightness        = 80
                gpu_enabled       = $false
                rgb_brightness    = 2
            }
        }
        hardware       = [ordered]@{
            igpu_instance_id    = ''
            dgpu_instance_id    = ''
            igpu_friendly_name  = ''
            dgpu_friendly_name  = ''
            igpu_match_keywords = @('Intel', 'UHD', 'Iris', 'AMD Radeon(TM) Graphics', 'Radeon 680M', 'Radeon 780M')
            dgpu_match_keywords = @('NVIDIA', 'GeForce', 'RTX', 'GTX', 'Radeon RX')
        }
        power          = [ordered]@{
            plugged_in_plan_guid           = ''
            plugged_in_plan_keywords       = @('Turbo', 'High performance', 'Ultimate Performance')
            plugged_in_fallback_guid       = '8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c'
            battery_plan_guid              = ''
            battery_plan_keywords          = @('Power saver', 'Silent')
            battery_fallback_guid          = 'a1841308-3541-4fab-bc81-f71556f20b4a'
            plugged_in_turbo_mode          = 4
            battery_turbo_mode             = 0
            plugged_in_max_processor_state = 100
            battery_max_processor_state    = 99
        }
        display        = [ordered]@{
            display_device_name           = ''
            plugged_in_refresh_hz         = 144
            battery_refresh_hz            = 60
            plugged_in_brightness         = 80
            battery_brightness            = 30
            restore_previous_brightness   = $true
            restore_previous_refresh_rate = $false
        }
        gpu            = [ordered]@{
            enabled                             = $false
            onlyToggleWhenIdle                  = $true
            idleIgnoreProcesses                 = @(
                'dwm.exe'
                'explorer.exe'
                'chrome.exe'
                'msedge.exe'
                'firefox.exe'
                'EpicGamesLauncher.exe'
                'EOSOverlayRenderer-Win64-Shipping.exe'
                'steam.exe'
                'steamwebhelper.exe'
                'ArmouryCrate.exe'
                'SearchHost.exe'
                'StartMenuExperienceHost.exe'
                'ShellExperienceHost.exe'
            )
            method                              = 'acpi'
            require_igpu_healthy                = $true
            set_windows_graphics_preference     = $true
            override_existing_high_perf_entries = $false
            graphics_preference_apps            = @()
            acpi_method_namespace               = 'root\wmi'
            acpi_class_name                     = 'AsusAtkWmi_WMNB'
            device_id_eco_mode                  = '0x00090020'
            acpi_eco_enabled_value              = 1
            acpi_eco_disabled_value             = 0
            reset_wait_ms                       = 1500
        }
        rgb            = [ordered]@{
            enabled               = $false
            plugged_in_brightness = 2
            battery_brightness    = 0
            plugged_in_mode       = 'restore'
            vendor_options        = [ordered]@{
                acpi_method_namespace    = 'root\wmi'
                acpi_class_name          = 'AsusAtkWmi_WMNB'
                device_id_kbd_brightness = '0x00050021'
                helper_cli_path          = ''
                helper_cli_on_args       = ''
                helper_cli_off_args      = ''
            }
        }
        logging        = [ordered]@{
            enabled           = $true
            log_dir           = 'logs'
            csv_file          = 'switch_history.csv'
            text_log_file     = 'switch.log'
            state_file        = 'state.json'
            sample_battery_mw = $true
            sample_delay_ms   = 2000
        }
    } | ConvertTo-Json -Depth 10 | ConvertFrom-Json
}

function Set-ObjectProperty {
    param(
        [Parameter(Mandatory = $true)][object]$Object,
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter()][object]$Value
    )
    if ($null -ne $Object.PSObject.Properties[$Name]) {
        $Object.$Name = $Value
    }
    else {
        $Object | Add-Member -NotePropertyName $Name -NotePropertyValue $Value -Force
    }
}

function Select-DefaultPresetMenu {
    param([Parameter()][string]$Preselected = '')

    if (-not [string]::IsNullOrWhiteSpace($Preselected)) {
        return $Preselected.Trim()
    }

    Write-Host ''
    Write-Host 'Select default AC preset:' -ForegroundColor White
    Write-Host '  1 = Battery        (60Hz, Turbo Boost OFF, max CPU 99%)' -ForegroundColor Gray
    Write-Host '  2 = CoolGaming     (Recommended: 144Hz, Efficient Aggressive boost 4, max CPU 100%)' -ForegroundColor Green
    Write-Host '  3 = MaxPerformance (144Hz, Aggressive boost 2, max CPU 100%)' -ForegroundColor Gray

    $choice = ''
    try {
        $choice = Read-Host 'Enter choice [1-3, default=2]'
    }
    catch {
        $choice = '2'
    }

    switch ($choice.Trim()) {
        '1' { return 'Battery' }
        '3' { return 'MaxPerformance' }
        ''  { return 'CoolGaming' }
        '2' { return 'CoolGaming' }
        default {
            Write-Host "  Unrecognized choice '$choice'; defaulting to CoolGaming (Recommended)." -ForegroundColor Yellow
            return 'CoolGaming'
        }
    }
}

Write-Host ''
Write-Host '=== laptop-power-switcher Setup ===' -ForegroundColor White
if ($DryRun) {
    Write-Host '  Mode: DRY-RUN (no files, tasks, or shortcuts will be changed)' -ForegroundColor Cyan
}

# --- Administrator Check ---
if (-not $DryRun -and -not (Test-SetupElevated)) {
    Write-Host ''
    Write-Host '  [ERROR] setup.ps1 must be run as Administrator.' -ForegroundColor Red
    Write-Host '          Registering the Event ID 105 Scheduled Task requires elevated privileges.' -ForegroundColor Yellow
    Write-Host ''
    Write-Host '  To re-run elevated, open Start -> type "PowerShell" -> right-click -> "Run as administrator",' -ForegroundColor White
    Write-Host '  or run this command in your current PowerShell window:' -ForegroundColor White
    Write-Host "    Start-Process powershell -Verb RunAs -ArgumentList '-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`"'" -ForegroundColor Cyan
    Write-Host ''
    exit 1
}

# --- Step 1: Load existing config.json (or generate a fresh default) ---
$configExisted = Test-Path -Path $configPath
$backupCreated = $false

if ($configExisted) {
    try {
        $config = Get-Content -Path $configPath -Raw -Encoding UTF8 | ConvertFrom-Json
        Write-Host ''
        Write-Host "Found existing config.json (will back up to config.json.bak before updating)." -ForegroundColor Gray
    }
    catch {
        Write-Host "  [WARNING] Existing config.json is invalid JSON ($($_.Exception.Message)). Generating a fresh template." -ForegroundColor Yellow
        $config = New-DefaultConfigObject
    }
}
else {
    Write-Host ''
    Write-Host 'No config.json found; generating a fresh configuration automatically.' -ForegroundColor Green
    $config = New-DefaultConfigObject
}

# Ensure presets structure exists while preserving user preferences in other sections
$defaultTemplate = New-DefaultConfigObject
Set-ObjectProperty -Object $config -Name 'schema_version' -Value '1.1'
if ($null -eq $config.PSObject.Properties['presets'] -or $null -eq $config.presets) {
    Set-ObjectProperty -Object $config -Name 'presets' -Value $defaultTemplate.presets
}
else {
    foreach ($presetKey in @('Battery', 'CoolGaming', 'MaxPerformance')) {
        if ($null -eq $config.presets.PSObject.Properties[$presetKey]) {
            Set-ObjectProperty -Object $config.presets -Name $presetKey -Value $defaultTemplate.presets.$presetKey
        }
    }
}
if ($null -eq $config.PSObject.Properties['gpu'] -or $null -eq $config.gpu) {
    Set-ObjectProperty -Object $config -Name 'gpu' -Value $defaultTemplate.gpu
}
if ($null -eq $config.gpu.PSObject.Properties['enabled'] -or $null -eq $config.gpu.enabled) {
    Set-ObjectProperty -Object $config.gpu -Name 'enabled' -Value $false
}
if ($null -eq $config.gpu.PSObject.Properties['onlyToggleWhenIdle'] -or $null -eq $config.gpu.onlyToggleWhenIdle) {
    Set-ObjectProperty -Object $config.gpu -Name 'onlyToggleWhenIdle' -Value $true
}
if ($null -eq $config.gpu.PSObject.Properties['idleIgnoreProcesses'] -or $null -eq $config.gpu.idleIgnoreProcesses) {
    Set-ObjectProperty -Object $config.gpu -Name 'idleIgnoreProcesses' -Value $defaultTemplate.gpu.idleIgnoreProcesses
}
# Keep each preset's gpu_enabled aligned with gpu.enabled only when missing (never clobber user choice)
$gpuDefaultEnabled = [bool]$config.gpu.enabled
foreach ($presetKey in @('Battery', 'CoolGaming', 'MaxPerformance')) {
    if ($null -eq $config.presets.$presetKey.PSObject.Properties['gpu_enabled'] -or $null -eq $config.presets.$presetKey.gpu_enabled) {
        Set-ObjectProperty -Object $config.presets.$presetKey -Name 'gpu_enabled' -Value $gpuDefaultEnabled
    }
}

# --- Step 2: Auto-detect Hardware (read-only; never toggles ACPI/WMI Eco Mode) ---
Write-Host ''
Write-Host '[1/5] Detecting GPUs (read-only; ACPI/WMI Eco Mode is not toggled)...' -ForegroundColor White

$detectedIgpuName = '(not detected)'
$detectedDgpuName = '(not detected)'

try {
    $gpuScan = Find-GpuAdapters -Config $config

    if ($gpuScan.IntegratedGpu) {
        $igpu = $gpuScan.IntegratedGpu
        $detectedIgpuName = [string]$igpu.FriendlyName
        Write-Host "  iGPU detected : $detectedIgpuName" -ForegroundColor Green
        Write-Host "  InstanceId    : $($igpu.InstanceId) (Status=$($igpu.Status))" -ForegroundColor Gray
        Set-ObjectProperty -Object $config.hardware -Name 'igpu_instance_id' -Value ([string]$igpu.InstanceId)
        Set-ObjectProperty -Object $config.hardware -Name 'igpu_friendly_name' -Value $detectedIgpuName
    }
    else {
        Write-Host '  [WARNING] Could not auto-detect an integrated GPU.' -ForegroundColor Yellow
        if (-not [string]::IsNullOrWhiteSpace([string]$config.hardware.igpu_friendly_name)) {
            $detectedIgpuName = "$($config.hardware.igpu_friendly_name) (kept existing)"
        }
    }

    if ($gpuScan.DedicatedGpu) {
        $dgpu = $gpuScan.DedicatedGpu
        $detectedDgpuName = [string]$dgpu.FriendlyName
        Write-Host "  dGPU detected : $detectedDgpuName" -ForegroundColor Green
        Write-Host "  InstanceId    : $($dgpu.InstanceId) (Status=$($dgpu.Status))" -ForegroundColor Gray
        Set-ObjectProperty -Object $config.hardware -Name 'dgpu_instance_id' -Value ([string]$dgpu.InstanceId)
        Set-ObjectProperty -Object $config.hardware -Name 'dgpu_friendly_name' -Value $detectedDgpuName
    }
    else {
        Write-Host '  [WARNING] Could not auto-detect a dedicated GPU.' -ForegroundColor Yellow
        if (-not [string]::IsNullOrWhiteSpace([string]$config.hardware.dgpu_friendly_name)) {
            $detectedDgpuName = "$($config.hardware.dgpu_friendly_name) (kept existing)"
        }
    }
}
catch {
    Write-Host "  [WARNING] GPU enumeration skipped/failed: $($_.Exception.Message)" -ForegroundColor Yellow
    if (-not [string]::IsNullOrWhiteSpace([string]$config.hardware.dgpu_friendly_name)) {
        $detectedDgpuName = "$($config.hardware.dgpu_friendly_name) (existing)"
    }
    if (-not [string]::IsNullOrWhiteSpace([string]$config.hardware.igpu_friendly_name)) {
        $detectedIgpuName = "$($config.hardware.igpu_friendly_name) (existing)"
    }
}

# --- Step 3: Auto-detect Display Refresh Rates ---
Write-Host ''
Write-Host '[2/5] Detecting display refresh rates...' -ForegroundColor White

$detectedAcHz = [int]$config.display.plugged_in_refresh_hz
$detectedBatHz = [int]$config.display.battery_refresh_hz

try {
    $displayInfo = Get-CurrentDisplayRefreshRate -DeviceName ([string]$config.display.display_device_name)
    $rates = @($displayInfo.SupportedRates | Sort-Object)
    if ($rates.Count -gt 0) {
        $detectedAcHz = [int]$rates[-1]
        $sixtyOrHigher = @($rates | Where-Object { $_ -ge 60 })
        $detectedBatHz = if ($sixtyOrHigher.Count -gt 0) { [int]$sixtyOrHigher[0] } else { [int]$rates[0] }

        Write-Host "  Current mode  : $($displayInfo.Width)x$($displayInfo.Height) @ $($displayInfo.RefreshRateHz)Hz" -ForegroundColor Green
        Write-Host "  Supported Hz  : $($rates -join ', ') Hz (AC=${detectedAcHz}Hz, Battery=${detectedBatHz}Hz)" -ForegroundColor Gray

        Set-ObjectProperty -Object $config.display -Name 'plugged_in_refresh_hz' -Value $detectedAcHz
        Set-ObjectProperty -Object $config.display -Name 'battery_refresh_hz' -Value $detectedBatHz
        Set-ObjectProperty -Object $config.presets.Battery -Name 'refresh_hz' -Value $detectedBatHz
        Set-ObjectProperty -Object $config.presets.CoolGaming -Name 'refresh_hz' -Value $detectedAcHz
        Set-ObjectProperty -Object $config.presets.MaxPerformance -Name 'refresh_hz' -Value $detectedAcHz
    }
    else {
        Write-Host "  [WARNING] No refresh rates reported; keeping AC=${detectedAcHz}Hz / Battery=${detectedBatHz}Hz." -ForegroundColor Yellow
    }
}
catch {
    Write-Host "  [WARNING] Display detection failed ($($_.Exception.Message)); keeping AC=${detectedAcHz}Hz / Battery=${detectedBatHz}Hz." -ForegroundColor Yellow
}

# --- Step 4: Auto-detect Windows Power Plan GUIDs ---
Write-Host ''
Write-Host '[3/5] Detecting Windows power plan GUIDs...' -ForegroundColor White

$pluggedPlanSummary = '(none matched)'
$batteryPlanSummary = '(none matched)'

try {
    $plans = @(Get-PowerPlans)
    $activePlan = $plans | Where-Object { $_.IsActive } | Select-Object -First 1
    if ($activePlan) {
        Write-Host "  Active plan   : '$($activePlan.Name)' ($($activePlan.Guid))" -ForegroundColor Gray
    }

    $pluggedPlan = Resolve-PowerPlan -Mode 'PluggedIn' -PowerConfig $config.power -AvailablePlans $plans
    $batteryPlan = Resolve-PowerPlan -Mode 'Battery' -PowerConfig $config.power -AvailablePlans $plans

    if ($pluggedPlan -and $pluggedPlan.Exists) {
        $pluggedPlanSummary = "'$($pluggedPlan.Name)' ($($pluggedPlan.Guid))"
        Write-Host "  AC plan       : $pluggedPlanSummary" -ForegroundColor Green
        Set-ObjectProperty -Object $config.power -Name 'plugged_in_plan_guid' -Value $pluggedPlan.Guid
        Set-ObjectProperty -Object $config.presets.CoolGaming -Name 'plan_guid' -Value $pluggedPlan.Guid
        Set-ObjectProperty -Object $config.presets.MaxPerformance -Name 'plan_guid' -Value $pluggedPlan.Guid
    }
    elseif ($activePlan) {
        $pluggedPlanSummary = "'$($activePlan.Name)' ($($activePlan.Guid)) [active fallback]"
        Write-Host "  AC plan       : $pluggedPlanSummary" -ForegroundColor Yellow
        Set-ObjectProperty -Object $config.power -Name 'plugged_in_plan_guid' -Value $activePlan.Guid
        Set-ObjectProperty -Object $config.presets.CoolGaming -Name 'plan_guid' -Value $activePlan.Guid
        Set-ObjectProperty -Object $config.presets.MaxPerformance -Name 'plan_guid' -Value $activePlan.Guid
    }

    if ($batteryPlan -and $batteryPlan.Exists) {
        $batteryPlanSummary = "'$($batteryPlan.Name)' ($($batteryPlan.Guid))"
        Write-Host "  Battery plan  : $batteryPlanSummary" -ForegroundColor Green
        Set-ObjectProperty -Object $config.power -Name 'battery_plan_guid' -Value $batteryPlan.Guid
        Set-ObjectProperty -Object $config.presets.Battery -Name 'plan_guid' -Value $batteryPlan.Guid
    }
    elseif ($activePlan) {
        $batteryPlanSummary = "'$($activePlan.Name)' ($($activePlan.Guid)) [active fallback]"
        Write-Host "  Battery plan  : $batteryPlanSummary" -ForegroundColor Yellow
        Set-ObjectProperty -Object $config.power -Name 'battery_plan_guid' -Value $activePlan.Guid
        Set-ObjectProperty -Object $config.presets.Battery -Name 'plan_guid' -Value $activePlan.Guid
    }
}
catch {
    Write-Host "  [WARNING] Power plan detection failed: $($_.Exception.Message)" -ForegroundColor Yellow
}

# --- Step 5: Pick Default Preset (1/2/3 Menu) ---
$selectedPreset = Select-DefaultPresetMenu -Preselected $DefaultPreset
Set-ObjectProperty -Object $config -Name 'activePreset' -Value $selectedPreset

# Keep legacy top-level power fields synced with the selected preset
$selectedPresetObj = $config.presets.$selectedPreset
if ($selectedPreset -ne 'Battery') {
    Set-ObjectProperty -Object $config.power -Name 'plugged_in_turbo_mode' -Value ([int]$selectedPresetObj.perf_boost_mode)
    Set-ObjectProperty -Object $config.power -Name 'plugged_in_max_processor_state' -Value ([int]$selectedPresetObj.proc_throttle_max)
}
Set-ObjectProperty -Object $config.power -Name 'battery_turbo_mode' -Value ([int]$config.presets.Battery.perf_boost_mode)
Set-ObjectProperty -Object $config.power -Name 'battery_max_processor_state' -Value ([int]$config.presets.Battery.proc_throttle_max)

# Backup, write, and validate config.json
$configJson = $config | ConvertTo-Json -Depth 10
# Validate in-memory JSON before writing
$null = $configJson | ConvertFrom-Json

if ($DryRun) {
    if ($configExisted) {
        Write-Host ''
        Write-Host "  [DRY-RUN] Would back up existing config.json to '$backupPath'." -ForegroundColor Cyan
    }
    Write-Host "  [DRY-RUN] Would write validated config.json with activePreset='$selectedPreset' and gpu.enabled=$($config.gpu.enabled)." -ForegroundColor Cyan
}
else {
    if ($configExisted) {
        Copy-Item -Path $configPath -Destination $backupPath -Force
        $backupCreated = $true
    }
    Write-Utf8NoBomFile -Path $configPath -Content $configJson
    # Re-read from disk and validate with ConvertFrom-Json
    $validated = Get-Content -Path $configPath -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($null -eq $validated -or [string]$validated.activePreset -ne $selectedPreset) {
        throw 'Post-write config.json validation failed.'
    }
    Write-Host ''
    if ($backupCreated) {
        Write-Host "  Backed up previous config to config.json.bak" -ForegroundColor Gray
    }
    Write-Host "  Saved and validated config.json (ConvertFrom-Json OK)." -ForegroundColor Green
}

# --- Step 5b: Sync powercfg VIDEONORMALLEVEL brightness to preset values ---
Write-Host ''
Write-Host '[4/6] Syncing Windows power plan brightness (VIDEONORMALLEVEL)...' -ForegroundColor White

$subVideoGuid = '7516b95f-f776-4464-8c53-06167f40cc99'
$videoNormalGuid = 'aded5e82-b909-4619-9949-f5d71dac0bcb'
$acPresetForBrightness = if ($selectedPreset -ne 'Battery') { $selectedPreset } else { 'CoolGaming' }
$acBrightnessVal = [Math]::Max(0, [Math]::Min(100, [int]$config.presets.$acPresetForBrightness.brightness))
$dcBrightnessVal = [Math]::Max(0, [Math]::Min(100, [int]$config.presets.Battery.brightness))

$acPlanGuid = [string]$config.power.plugged_in_plan_guid
$batPlanGuid = [string]$config.power.battery_plan_guid
$plansToSync = @()
if (-not [string]::IsNullOrWhiteSpace($acPlanGuid)) {
    $plansToSync += [PSCustomObject]@{ Label = "AC plan ($acPlanGuid)"; Guid = $acPlanGuid }
}
if (-not [string]::IsNullOrWhiteSpace($batPlanGuid) -and $batPlanGuid -ne $acPlanGuid) {
    $plansToSync += [PSCustomObject]@{ Label = "Battery plan ($batPlanGuid)"; Guid = $batPlanGuid }
}

foreach ($planTarget in $plansToSync) {
    if ($DryRun) {
        Write-Host "  [DRY-RUN] Would set VIDEONORMALLEVEL on $($planTarget.Label): AC=${acBrightnessVal}%, DC=${dcBrightnessVal}%." -ForegroundColor Cyan
    }
    else {
        try {
            $null = & powercfg /setacvalueindex $planTarget.Guid $subVideoGuid $videoNormalGuid $acBrightnessVal 2>&1
            $acCode = $LASTEXITCODE
            $null = & powercfg /setdcvalueindex $planTarget.Guid $subVideoGuid $videoNormalGuid $dcBrightnessVal 2>&1
            $dcCode = $LASTEXITCODE
            if ($acCode -eq 0 -and $dcCode -eq 0) {
                Write-Host "  Synced $($planTarget.Label): AC=${acBrightnessVal}%, DC=${dcBrightnessVal}%." -ForegroundColor Green
            }
            else {
                Write-Host "  [WARNING] powercfg returned non-zero syncing VIDEONORMALLEVEL on $($planTarget.Label)." -ForegroundColor Yellow
            }
        }
        catch {
            Write-Host "  [WARNING] Could not sync VIDEONORMALLEVEL on $($planTarget.Label): $($_.Exception.Message)" -ForegroundColor Yellow
        }
    }
}
if (-not $DryRun -and $plansToSync.Count -gt 0) {
    $null = & powercfg /setactive SCHEME_CURRENT 2>&1
}

# --- Step 6: Register or Update Task Scheduler Event ID 105 Trigger ---
Write-Host ''
Write-Host "[5/6] Registering Task Scheduler trigger (Kernel-Power Event ID 105)..." -ForegroundColor White

$currentUser = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
$psExe = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
$conhostExe = Join-Path $env:WINDIR 'System32\conhost.exe'
$taskArgs = "--headless powershell.exe -WindowStyle Hidden -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$switchScriptPath`" -Mode Auto"

$xmlAuthor   = [System.Security.SecurityElement]::Escape($currentUser)
$xmlUserId   = [System.Security.SecurityElement]::Escape($currentUser)
$xmlCommand  = [System.Security.SecurityElement]::Escape($conhostExe)
$xmlArgs     = [System.Security.SecurityElement]::Escape($taskArgs)
$xmlWorkDir  = [System.Security.SecurityElement]::Escape($scriptRoot)
$xmlTaskDesc = [System.Security.SecurityElement]::Escape(
    'Zero-idle-drain AC/battery power switcher triggered by Microsoft-Windows-Kernel-Power Event ID 105.'
)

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
    <MultipleInstancesPolicy>StopExisting</MultipleInstancesPolicy>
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

$taskStatus = 'DryRun'
if ($DryRun) {
    Write-Host "  [DRY-RUN] Would register/update scheduled task '$TaskName' for user '$currentUser'." -ForegroundColor Cyan
    Write-Host "  [DRY-RUN] Command: $conhostExe $taskArgs" -ForegroundColor Gray
}
else {
    Register-ScheduledTask -TaskName $TaskName -Xml $taskXml -Force | Out-Null
    $taskStatus = 'Registered/Updated'
    Write-Host "  Registered/updated scheduled task '$TaskName' successfully." -ForegroundColor Green
}

# --- Step 6b: Optional Opt-In to Stop & Disable Competing ASUS Tasks ---
$competingTasks = @(
    [PSCustomObject]@{ Path = '\';      Name = 'ASUSSmartDisplayControl'; Label = '\ASUSSmartDisplayControl' },
    [PSCustomObject]@{ Path = '\ASUS\'; Name = 'AcPowerNotification';     Label = '\ASUS\AcPowerNotification' }
)
$foundCompeting = @()
foreach ($ct in $competingTasks) {
    $taskObj = Get-ScheduledTask -TaskPath $ct.Path -TaskName $ct.Name -ErrorAction SilentlyContinue
    if ($taskObj) {
        $foundCompeting += [PSCustomObject]@{ Def = $ct; Task = $taskObj }
    }
}

$competingStatus = 'None found'
if ($foundCompeting.Count -gt 0) {
    $foundLabels = ($foundCompeting | ForEach-Object { "$($_.Def.Label) ($($_.Task.State))" }) -join ', '
    $shouldDisable = [bool]$DisableCompetingTasks

    if (-not $shouldDisable) {
        if ($DryRun) {
            Write-Host ''
            Write-Host "  [DRY-RUN] Found competing ASUS task(s): $foundLabels" -ForegroundColor Cyan
            Write-Host '  [DRY-RUN] Would prompt [y/N] to stop & disable them (opt-in).' -ForegroundColor Cyan
            $competingStatus = 'Would prompt (opt-in)'
        }
        else {
            Write-Host ''
            Write-Host "Competing ASUS power/display task(s) detected: $foundLabels" -ForegroundColor Yellow
            Write-Host 'These can override refresh rate or brightness on AC plug/unplug.' -ForegroundColor Gray
            $ans = ''
            try { $ans = Read-Host 'Stop and disable these competing tasks now? [y/N]' } catch { $ans = 'n' }
            $shouldDisable = ($ans.Trim() -match '^(y|yes)$')
            if (-not $shouldDisable) { $competingStatus = 'Kept enabled (declined)' }
        }
    }

    if ($shouldDisable) {
        $disabledList = @()
        foreach ($entry in $foundCompeting) {
            if ($DryRun) {
                Write-Host "  [DRY-RUN] Would stop & disable $($entry.Def.Label)." -ForegroundColor Cyan
                $disabledList += $entry.Def.Label
            }
            else {
                try {
                    if ($entry.Task.State -eq 'Running') {
                        Stop-ScheduledTask -TaskPath $entry.Def.Path -TaskName $entry.Def.Name -ErrorAction SilentlyContinue
                    }
                    if ($entry.Task.State -ne 'Disabled') {
                        Disable-ScheduledTask -TaskPath $entry.Def.Path -TaskName $entry.Def.Name -ErrorAction Stop | Out-Null
                    }
                    Write-Host "  Stopped & disabled $($entry.Def.Label)." -ForegroundColor Green
                    $disabledList += $entry.Def.Label
                }
                catch {
                    Write-Host "  [WARNING] Failed to disable $($entry.Def.Label): $($_.Exception.Message)" -ForegroundColor Yellow
                }
            }
        }
        $competingStatus = if ($DryRun) { "Would disable: $($disabledList -join ', ')" } else { "Disabled: $($disabledList -join ', ')" }
    }
}

# --- Step 7: Create Desktop Recovery Shortcut ---
Write-Host ''
Write-Host '[6/6] Creating Desktop recovery shortcut...' -ForegroundColor White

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
$restoreArgs = "-NoProfile -ExecutionPolicy Bypass -File `"$switchScriptPath`" -Preset CoolGaming"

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
    $shortcut.Description = 'Restores CoolGaming AC preset (144Hz, Efficient Aggressive boost 4, max CPU 100%).'
    $shortcut.Save()
    [System.Runtime.InteropServices.Marshal]::ReleaseComObject($shortcut) | Out-Null
    [System.Runtime.InteropServices.Marshal]::ReleaseComObject($shell) | Out-Null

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

# --- Summary ---
Write-Host ''
Write-Host '=== Setup Summary ===' -ForegroundColor White
Write-Host "  Active Preset : $selectedPreset" -ForegroundColor Green
Write-Host "  AC Power Plan : $pluggedPlanSummary" -ForegroundColor Gray
Write-Host "  Battery Plan  : $batteryPlanSummary" -ForegroundColor Gray
Write-Host "  Refresh Rates : AC=${detectedAcHz}Hz | Battery=${detectedBatHz}Hz" -ForegroundColor Gray
Write-Host "  iGPU          : $detectedIgpuName" -ForegroundColor Gray
Write-Host "  dGPU          : $detectedDgpuName" -ForegroundColor Gray
Write-Host "  GPU Switching : $(if ($config.gpu.enabled) { 'ENABLED' } else { 'DISABLED' }) (onlyToggleWhenIdle=$($config.gpu.onlyToggleWhenIdle))" -ForegroundColor Gray
Write-Host "  BrightnessSync: AC=${acBrightnessVal}% | DC=${dcBrightnessVal}% (VIDEONORMALLEVEL)" -ForegroundColor Gray
Write-Host "  CompetingTasks: $competingStatus" -ForegroundColor Gray
Write-Host "  Config Backup : $(if ($backupCreated) { 'config.json.bak created' } elseif ($DryRun -and $configExisted) { 'would create config.json.bak' } else { 'none (new config)' })" -ForegroundColor Gray
Write-Host "  Scheduled Task: $TaskName ($taskStatus)" -ForegroundColor Gray
Write-Host ''
if ($DryRun) {
    Write-Host 'Dry-run complete. Re-run setup.ps1 as Administrator (without -DryRun) to apply.' -ForegroundColor Cyan
}
else {
    Write-Host 'Setup complete! Switch presets anytime with:' -ForegroundColor Green
    Write-Host '  .\switch.ps1 -Preset CoolGaming' -ForegroundColor Gray
    Write-Host '  .\switch.ps1 -Preset MaxPerformance' -ForegroundColor Gray
    Write-Host '  .\switch.ps1 -Preset Battery' -ForegroundColor Gray
}
Write-Host ''
