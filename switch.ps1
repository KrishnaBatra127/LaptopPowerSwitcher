<#
.SYNOPSIS
    Event-driven laptop power profile switcher (zero idle background drain).

.DESCRIPTION
    Switches a gaming laptop between PluggedIn (Max Performance) and Battery
    (Ultra-Low Power / Presentation) modes. Designed to be triggered by Windows
    Task Scheduler on Kernel-Power Event ID 105 (AC/DC state change), or run
    manually for testing and recovery.

    This script never kills or closes background applications.
    Compatible with Windows PowerShell 5.1 and PowerShell 7+.

.PARAMETER Mode
    Target mode: Auto (detects AC/DC), PluggedIn, or Battery.

.PARAMETER Preset
    Optional named preset (Battery, CoolGaming, MaxPerformance). Updates
    activePreset in config.json (unless -DryRun) and applies it immediately.

.PARAMETER DryRun
    Previews every planned action without modifying hardware states, registry
    values, power plans, state files, or benchmark logs.

.PARAMETER ConfigPath
    Optional path to config.json. Defaults to config.json next to this script.

.EXAMPLE
    .\switch.ps1 -Preset CoolGaming

.EXAMPLE
    .\switch.ps1 -Mode Battery -DryRun

.EXAMPLE
    .\switch.ps1 -Mode Auto
#>

[CmdletBinding()]
param(
    [Parameter()]
    [ValidateSet('Auto', 'PluggedIn', 'Battery')]
    [string]$Mode = 'Auto',

    [Parameter()]
    [ValidateSet('', 'Battery', 'CoolGaming', 'MaxPerformance')]
    [string]$Preset = '',

    [Parameter()]
    [switch]$DryRun,

    [Parameter()]
    [string]$ConfigPath = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$scriptRoot = $PSScriptRoot
if ([string]::IsNullOrWhiteSpace($scriptRoot)) {
    $scriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
}
if ([string]::IsNullOrWhiteSpace($ConfigPath)) {
    $ConfigPath = Join-Path $scriptRoot 'config.json'
}

# Import modular hardware adapters
. (Join-Path $scriptRoot 'modules\power.ps1')
. (Join-Path $scriptRoot 'modules\display.ps1')
. (Join-Path $scriptRoot 'modules\gpu.ps1')
. (Join-Path $scriptRoot 'modules\rgb.ps1')

function ConvertTo-HashtableRecursive {
    <#
    .SYNOPSIS
        Converts ConvertFrom-Json PSCustomObject graphs to mutable hashtables
        for consistent behavior in PowerShell 5.1 and PowerShell 7+.
    #>
    [CmdletBinding()]
    param(
        [Parameter()]
        [object]$InputObject
    )

    if ($null -eq $InputObject) { return $null }

    if ($InputObject -is [System.Collections.IDictionary]) {
        $hash = @{}
        foreach ($key in $InputObject.Keys) {
            $hash[[string]$key] = ConvertTo-HashtableRecursive -InputObject $InputObject[$key]
        }
        return $hash
    }

    if ($InputObject -is [PSCustomObject]) {
        $hash = @{}
        foreach ($prop in $InputObject.PSObject.Properties) {
            $hash[$prop.Name] = ConvertTo-HashtableRecursive -InputObject $prop.Value
        }
        return $hash
    }

    if ($InputObject -is [System.Collections.IEnumerable] -and -not ($InputObject -is [string])) {
        $list = @()
        foreach ($item in $InputObject) {
            $list += ,(ConvertTo-HashtableRecursive -InputObject $item)
        }
        return $list
    }

    return $InputObject
}

function Read-JsonState {
    param([Parameter(Mandatory = $true)][string]$Path)

    if (-not (Test-Path -Path $Path)) {
        return @{}
    }

    try {
        $raw = Get-Content -Path $Path -Raw -Encoding UTF8
        if ([string]::IsNullOrWhiteSpace($raw)) { return @{} }
        $obj = $raw | ConvertFrom-Json
        $table = ConvertTo-HashtableRecursive -InputObject $obj
        if ($table -is [hashtable]) { return $table }
        return @{}
    }
    catch {
        return @{}
    }
}

function Write-JsonState {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][object]$State
    )

    $parent = Split-Path -Parent $Path
    if (-not [string]::IsNullOrWhiteSpace($parent) -and -not (Test-Path -Path $parent)) {
        New-Item -Path $parent -ItemType Directory -Force | Out-Null
    }

    $json = $State | ConvertTo-Json -Depth 10
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($Path, $json, $utf8NoBom)
}

function Apply-PresetOverlay {
    <#
    .SYNOPSIS
        Returns an effective config copy with the selected preset applied.
        Keeps top-level gpu.enabled as the master safety gate.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][object]$BaseConfig,
        [Parameter(Mandatory = $true)][string]$EffectiveMode,
        [Parameter()][string]$RequestedPreset = ''
    )

    $presetName = ''
    $presetObj = $null

    $hasPresets = ($null -ne $BaseConfig.PSObject.Properties['presets'] -and $null -ne $BaseConfig.presets)
    $configuredActive = ''
    if ($null -ne $BaseConfig.PSObject.Properties['activePreset'] -and -not [string]::IsNullOrWhiteSpace([string]$BaseConfig.activePreset)) {
        $configuredActive = ([string]$BaseConfig.activePreset).Trim()
    }

    if (-not [string]::IsNullOrWhiteSpace($RequestedPreset)) {
        $presetName = $RequestedPreset.Trim()
    }
    elseif ($EffectiveMode -eq 'Battery') {
        $presetName = 'Battery'
    }
    elseif (-not [string]::IsNullOrWhiteSpace($configuredActive) -and $configuredActive -ne 'Battery') {
        $presetName = $configuredActive
    }
    else {
        $presetName = 'CoolGaming'
    }

    if ($hasPresets -and $null -ne $BaseConfig.presets.PSObject.Properties[$presetName]) {
        $presetObj = $BaseConfig.presets.$presetName
    }

    # Deep-clone via JSON so we never mutate the persisted config object unexpectedly
    $effective = ($BaseConfig | ConvertTo-Json -Depth 12) | ConvertFrom-Json

    if ($null -ne $presetObj) {
        if ($EffectiveMode -eq 'Battery') {
            if ($presetObj.PSObject.Properties['plan_guid'] -and -not [string]::IsNullOrWhiteSpace([string]$presetObj.plan_guid)) {
                $effective.power.battery_plan_guid = [string]$presetObj.plan_guid
            }
            if ($presetObj.PSObject.Properties['perf_boost_mode'] -and $null -ne $presetObj.perf_boost_mode) {
                $effective.power.battery_turbo_mode = [int]$presetObj.perf_boost_mode
            }
            if ($presetObj.PSObject.Properties['proc_throttle_max'] -and $null -ne $presetObj.proc_throttle_max) {
                $effective.power | Add-Member -NotePropertyName 'battery_max_processor_state' -NotePropertyValue ([int]$presetObj.proc_throttle_max) -Force
            }
            if ($presetObj.PSObject.Properties['refresh_hz'] -and $null -ne $presetObj.refresh_hz) {
                $effective.display.battery_refresh_hz = [int]$presetObj.refresh_hz
            }
            if ($presetObj.PSObject.Properties['brightness'] -and $null -ne $presetObj.brightness) {
                $effective.display.battery_brightness = [int]$presetObj.brightness
            }
            if ($presetObj.PSObject.Properties['rgb_brightness'] -and $null -ne $presetObj.rgb_brightness) {
                $effective.rgb.battery_brightness = [int]$presetObj.rgb_brightness
            }
        }
        else {
            if ($presetObj.PSObject.Properties['plan_guid'] -and -not [string]::IsNullOrWhiteSpace([string]$presetObj.plan_guid)) {
                $effective.power.plugged_in_plan_guid = [string]$presetObj.plan_guid
            }
            if ($presetObj.PSObject.Properties['perf_boost_mode'] -and $null -ne $presetObj.perf_boost_mode) {
                $effective.power.plugged_in_turbo_mode = [int]$presetObj.perf_boost_mode
            }
            if ($presetObj.PSObject.Properties['proc_throttle_max'] -and $null -ne $presetObj.proc_throttle_max) {
                $effective.power | Add-Member -NotePropertyName 'plugged_in_max_processor_state' -NotePropertyValue ([int]$presetObj.proc_throttle_max) -Force
            }
            if ($presetObj.PSObject.Properties['refresh_hz'] -and $null -ne $presetObj.refresh_hz) {
                $effective.display.plugged_in_refresh_hz = [int]$presetObj.refresh_hz
            }
            if ($presetObj.PSObject.Properties['brightness'] -and $null -ne $presetObj.brightness) {
                $effective.display.plugged_in_brightness = [int]$presetObj.brightness
            }
            if ($presetObj.PSObject.Properties['rgb_brightness'] -and $null -ne $presetObj.rgb_brightness) {
                $effective.rgb.plugged_in_brightness = [int]$presetObj.rgb_brightness
            }
        }

        # Master safety gate: GPU switching stays OFF unless top-level gpu.enabled is true AND preset opts in.
        if ($presetObj.PSObject.Properties['gpu_enabled'] -and $null -ne $presetObj.gpu_enabled) {
            $effective.gpu.enabled = ([bool]$BaseConfig.gpu.enabled -and [bool]$presetObj.gpu_enabled)
        }
    }

    return [PSCustomObject]@{
        PresetName      = $presetName
        PresetFound     = ($null -ne $presetObj)
        EffectiveConfig = $effective
    }
}

function Get-PowerTelemetry {
    <#
    .SYNOPSIS
        Samples AC status, battery charge %, and real-time discharge/charge rate (mW).
    #>
    [CmdletBinding()]
    param()

    $powerOnline = $null
    $dischargeRateMw = $null
    $chargeRateMw = $null
    $remainingCapacityMwh = $null
    $batteryPercent = $null

    # Primary source: root/wmi BatteryStatus (exposes live mW telemetry)
    try {
        $wmiBattery = Get-CimInstance -Namespace 'root/wmi' -ClassName 'BatteryStatus' -ErrorAction Stop |
            Select-Object -First 1

        if ($wmiBattery) {
            if ($wmiBattery.PSObject.Properties['PowerOnline']) {
                $powerOnline = [bool]$wmiBattery.PowerOnline
            }
            if ($wmiBattery.PSObject.Properties['DischargeRate']) {
                $dischargeRateMw = [int64]$wmiBattery.DischargeRate
            }
            if ($wmiBattery.PSObject.Properties['ChargeRate']) {
                $chargeRateMw = [int64]$wmiBattery.ChargeRate
            }
            if ($wmiBattery.PSObject.Properties['RemainingCapacity']) {
                $remainingCapacityMwh = [int64]$wmiBattery.RemainingCapacity
            }
        }
    }
    catch {
        # Fallback below handles systems where root/wmi BatteryStatus is unavailable.
    }

    # Secondary source: Win32_Battery for percentage & AC fallback
    try {
        $winBattery = Get-CimInstance -ClassName 'Win32_Battery' -ErrorAction Stop | Select-Object -First 1
        if ($winBattery) {
            if ($winBattery.PSObject.Properties['EstimatedChargeRemaining'] -and $null -ne $winBattery.EstimatedChargeRemaining) {
                $batteryPercent = [int]$winBattery.EstimatedChargeRemaining
            }
            if ($null -eq $powerOnline -and $winBattery.PSObject.Properties['BatteryStatus']) {
                # 2 = AC power connected, 6-9 = charging states
                $code = [int]$winBattery.BatteryStatus
                $powerOnline = ($code -eq 2 -or $code -ge 6)
            }
        }
    }
    catch {
        # Final fallback below uses .NET PowerStatus if accessible.
    }

    # Tertiary fallback: System.Windows.Forms PowerLineStatus
    if ($null -eq $powerOnline) {
        try {
            Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
            $lineStatus = [System.Windows.Forms.SystemInformation]::PowerStatus.PowerLineStatus
            if ($lineStatus -eq [System.Windows.Forms.PowerLineStatus]::Online) {
                $powerOnline = $true
            }
            elseif ($lineStatus -eq [System.Windows.Forms.PowerLineStatus]::Offline) {
                $powerOnline = $false
            }
            if ($null -eq $batteryPercent) {
                $lifePct = [System.Windows.Forms.SystemInformation]::PowerStatus.BatteryLifePercent
                if ($lifePct -ge 0 -and $lifePct -le 1) {
                    $batteryPercent = [int][Math]::Round($lifePct * 100)
                }
            }
        }
        catch {
            # Leave as $null if no battery/power API responds.
        }
    }

    return [PSCustomObject]@{
        PowerOnline          = $powerOnline
        DischargeRateMw      = $dischargeRateMw
        ChargeRateMw         = $chargeRateMw
        RemainingCapacityMwh = $remainingCapacityMwh
        BatteryPercent       = $batteryPercent
    }
}

function Write-TextLog {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Message
    )

    $parent = Split-Path -Parent $Path
    if (-not [string]::IsNullOrWhiteSpace($parent) -and -not (Test-Path -Path $parent)) {
        New-Item -Path $parent -ItemType Directory -Force | Out-Null
    }

    $timestamp = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    Add-Content -Path $Path -Value "[$timestamp] $Message" -Encoding UTF8
}

function Write-CsvBenchmarkLog {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][PSCustomObject]$Entry
    )

    $parent = Split-Path -Parent $Path
    if (-not [string]::IsNullOrWhiteSpace($parent) -and -not (Test-Path -Path $parent)) {
        New-Item -Path $parent -ItemType Directory -Force | Out-Null
    }

    if (Test-Path -Path $Path) {
        $Entry | Export-Csv -Path $Path -NoTypeInformation -Append -Encoding UTF8
    }
    else {
        $Entry | Export-Csv -Path $Path -NoTypeInformation -Encoding UTF8
    }
}

function Show-ModuleResult {
    param([Parameter(Mandatory = $true)][PSCustomObject]$Result)

    $color = switch ($Result.Status) {
        'Success' { 'Green' }
        'DryRun'  { 'Cyan' }
        'Skipped' { 'DarkGray' }
        'Warning' { 'Yellow' }
        default   { 'Red' }
    }

    Write-Host ("  [{0}] {1}: {2}" -f $Result.Status.ToUpperInvariant(), $Result.Module, $Result.Message) -ForegroundColor $color
    foreach ($action in @($Result.Actions)) {
        Write-Host "      - $action" -ForegroundColor Gray
    }
}

# --- Load Configuration ---
if (-not (Test-Path -Path $ConfigPath)) {
    Write-Error "Configuration file not found: '$ConfigPath'. Run setup.ps1 or restore config.json."
    exit 1
}

try {
    $config = Get-Content -Path $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
}
catch {
    Write-Error "Failed to parse JSON configuration '$ConfigPath': $($_.Exception.Message)"
    exit 1
}

# --- Resolve Log & State Paths ---
$logDirName = if (-not [string]::IsNullOrWhiteSpace([string]$config.logging.log_dir)) {
    [string]$config.logging.log_dir
}
else {
    'logs'
}
$logDir = if ([System.IO.Path]::IsPathRooted($logDirName)) {
    $logDirName
}
else {
    Join-Path $scriptRoot $logDirName
}

$csvLogPath   = Join-Path $logDir ([string]$config.logging.csv_file)
$textLogPath  = Join-Path $logDir ([string]$config.logging.text_log_file)
$stateFileName = if (-not [string]::IsNullOrWhiteSpace([string]$config.logging.state_file)) {
    [string]$config.logging.state_file
}
else {
    'state.json'
}
$statePath = Join-Path $logDir $stateFileName

# --- Prevent overlapping runs when Event ID 105 double-fires ---
$mutex = $null
$lockAcquired = $false
if (-not $DryRun) {
    try {
        $mutex = New-Object System.Threading.Mutex($false, 'Global\LaptopPowerSwitcherLock')
        $lockAcquired = $mutex.WaitOne([TimeSpan]::FromSeconds(25))
        if (-not $lockAcquired) {
            Write-Warning 'Another instance of switch.ps1 is already running. Exiting to avoid conflicts.'
            exit 0
        }
    }
    catch [System.Threading.AbandonedMutexException] {
        $lockAcquired = $true
    }
    catch {
        # Proceed without global mutex if restricted session cannot create Global\ mutex
        $mutex = $null
    }
}

try {
    # --- Detect Effective Mode & Preset ---
    $initialTelemetry = Get-PowerTelemetry
    $effectiveMode = $Mode
    $triggerLabel = $Mode

    if (-not [string]::IsNullOrWhiteSpace($Preset)) {
        $effectiveMode = if ($Preset -eq 'Battery') { 'Battery' } else { 'PluggedIn' }
        $triggerLabel = "Preset:$Preset"

        if (-not $DryRun) {
            if ($null -ne $config.PSObject.Properties['activePreset']) {
                $config.activePreset = $Preset
            }
            else {
                $config | Add-Member -NotePropertyName 'activePreset' -NotePropertyValue $Preset -Force
            }
            Write-JsonState -Path $ConfigPath -State $config
        }
    }
    elseif ($Mode -eq 'Auto') {
        if ($null -eq $initialTelemetry.PowerOnline) {
            Write-Warning 'Could not detect AC/battery state automatically. Defaulting to PluggedIn for safety.'
            $effectiveMode = 'PluggedIn'
        }
        elseif ($initialTelemetry.PowerOnline) {
            $effectiveMode = 'PluggedIn'
        }
        else {
            $effectiveMode = 'Battery'
        }
    }

    $presetResolution = Apply-PresetOverlay -BaseConfig $config -EffectiveMode $effectiveMode -RequestedPreset $Preset
    $effectiveConfig = $presetResolution.EffectiveConfig
    $activePresetName = $presetResolution.PresetName

    $bannerSuffix = if ($DryRun) { ' [DRY-RUN]' } else { '' }
    Write-Host ''
    Write-Host "=== laptop-power-switcher: $effectiveMode Mode (Preset: $activePresetName)$bannerSuffix ===" -ForegroundColor White
    Write-Host ("  Profile : {0} | Trigger: {1} | AC Online: {2}" -f $effectiveConfig.vendor_profile, $triggerLabel, $initialTelemetry.PowerOnline) -ForegroundColor DarkGray
    if (-not [string]::IsNullOrWhiteSpace($Preset)) {
        if ($DryRun) {
            Write-Host "  [DRY-RUN] Would update activePreset in config.json to '$Preset'." -ForegroundColor Cyan
        }
        else {
            Write-Host "  Updated activePreset in config.json to '$Preset'." -ForegroundColor Green
        }
    }

    # --- Load Previous Saved State ---
    $state = Read-JsonState -Path $statePath

    # --- Run Modules in Fault-Isolated Order ---
    # Power -> GPU (gated off by default for stability) -> Display -> RGB
    $results = @{}

    try {
        $results['power'] = Set-PowerProfile -Mode $effectiveMode -Config $effectiveConfig -State $state -DryRun:$DryRun
    }
    catch {
        $results['power'] = [PSCustomObject]@{ Module = 'power'; Status = 'Failed'; Message = $_.Exception.Message; Actions = @() }
    }
    Show-ModuleResult -Result $results['power']

    try {
        $results['gpu'] = Set-GpuProfile -Mode $effectiveMode -Config $effectiveConfig -State $state -DryRun:$DryRun
    }
    catch {
        $results['gpu'] = [PSCustomObject]@{ Module = 'gpu'; Status = 'Failed'; Message = $_.Exception.Message; Actions = @() }
    }
    Show-ModuleResult -Result $results['gpu']

    try {
        $results['display'] = Set-DisplayProfile -Mode $effectiveMode -Config $effectiveConfig -State $state -DryRun:$DryRun
    }
    catch {
        $results['display'] = [PSCustomObject]@{ Module = 'display'; Status = 'Failed'; Message = $_.Exception.Message; Actions = @() }
    }
    Show-ModuleResult -Result $results['display']

    try {
        $results['rgb'] = Set-RgbProfile -Mode $effectiveMode -Config $effectiveConfig -State $state -DryRun:$DryRun
    }
    catch {
        $results['rgb'] = [PSCustomObject]@{ Module = 'rgb'; Status = 'Failed'; Message = $_.Exception.Message; Actions = @() }
    }
    Show-ModuleResult -Result $results['rgb']

    # --- Persist State & Benchmark Logs (real runs only) ---
    if (-not $DryRun) {
        $state['last_mode'] = $effectiveMode
        $state['last_preset'] = $activePresetName
        $state['last_switch_time'] = (Get-Date).ToString('o')
        try {
            Write-JsonState -Path $statePath -State $state
        }
        catch {
            Write-Warning "Could not save state file '$statePath': $($_.Exception.Message)"
        }

        if ($effectiveConfig.logging.enabled) {
            $postTelemetry = $initialTelemetry
            if ($effectiveConfig.logging.sample_battery_mw) {
                $delayMs = [Math]::Max(0, [int]$effectiveConfig.logging.sample_delay_ms)
                if ($delayMs -gt 0) {
                    Start-Sleep -Milliseconds $delayMs
                }
                $postTelemetry = Get-PowerTelemetry
            }

            $notesList = @()
            foreach ($key in @('power', 'gpu', 'display', 'rgb')) {
                $res = $results[$key]
                if ($res.Status -in @('Warning', 'Failed') -or ($key -eq 'gpu' -and $res.Message -like 'Skipping Eco Mode:*')) {
                    $notesList += "$key`: $($res.Message)"
                }
            }
            $notes = ($notesList -join ' || ')

            $csvEntry = [PSCustomObject]@{
                Timestamp             = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
                Mode                  = $effectiveMode
                TriggerMode           = $triggerLabel
                DryRun                = $false
                PowerOnline           = $postTelemetry.PowerOnline
                DischargeRate_mW      = $postTelemetry.DischargeRateMw
                ChargeRate_mW         = $postTelemetry.ChargeRateMw
                RemainingCapacity_mWh = $postTelemetry.RemainingCapacityMwh
                BatteryPercent        = $postTelemetry.BatteryPercent
                PowerResult           = $results['power'].Status
                GpuResult             = $results['gpu'].Status
                DisplayResult         = $results['display'].Status
                RgbResult             = $results['rgb'].Status
                Notes                 = $notes
            }

            try {
                Write-CsvBenchmarkLog -Path $csvLogPath -Entry $csvEntry
                Write-TextLog -Path $textLogPath -Message (
                    "Mode=$effectiveMode Preset=$activePresetName Trigger=$triggerLabel Power=$($results['power'].Status) GPU=$($results['gpu'].Status) Display=$($results['display'].Status) RGB=$($results['rgb'].Status) DischargeRate_mW=$($postTelemetry.DischargeRateMw) Battery=$($postTelemetry.BatteryPercent)%"
                )
                if (-not [string]::IsNullOrWhiteSpace($notes)) {
                    Write-TextLog -Path $textLogPath -Message "Notes: $notes"
                }
            }
            catch {
                Write-Warning "Failed to write log files: $($_.Exception.Message)"
            }
        }
    }
    else {
        Write-Host ''
        Write-Host '  [DRY-RUN] No hardware settings, state files, or logs were modified.' -ForegroundColor Cyan
    }

    Write-Host ''
}
finally {
    if ($null -ne $mutex) {
        if ($lockAcquired) {
            try { $mutex.ReleaseMutex() } catch { }
        }
        $mutex.Dispose()
    }
}
