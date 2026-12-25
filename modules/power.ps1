<#
.SYNOPSIS
    Power plan and CPU Turbo Boost adapter module for laptop-power-switcher.

.DESCRIPTION
    Uses built-in Windows powercfg.exe to switch between performance and
    power-saving plans and to toggle Processor Performance Boost Mode
    (PERFBOOSTMODE). Compatible with Windows PowerShell 5.1 and PowerShell 7+.
#>

Set-StrictMode -Version Latest

# Standard Windows powercfg GUIDs for processor power settings
$script:SubgroupProcessorGuid      = '54533251-82be-4824-96c1-47b60b740d00'
$script:SettingPerfBoostGuid       = 'be337238-0d82-4146-a960-4f3749d470c7'
$script:SettingProcThrottleMaxGuid = 'bc5038f7-23e0-4960-96da-33abaf5935ec'

$script:PerfBoostLabels = @{
    0 = 'Disabled'
    1 = 'Enabled'
    2 = 'Aggressive'
    3 = 'Efficient Enabled'
    4 = 'Efficient Aggressive'
    5 = 'Aggressive At Guaranteed'
    6 = 'Efficient Aggressive At Guaranteed'
}

function Get-PowerPlans {
    <#
    .SYNOPSIS
        Returns all power schemes reported by `powercfg /list`.
    #>
    [CmdletBinding()]
    param()

    $plans = @()
    $output = & powercfg /list 2>&1

    foreach ($line in $output) {
        $text = [string]$line
        # Matches: Power Scheme GUID: <guid>  (<name>) [*]
        if ($text -match '([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})\s+\((.+?)\)(\s+\*)?') {
            $plans += [PSCustomObject]@{
                Guid     = $Matches[1].ToLowerInvariant()
                Name     = $Matches[2].Trim()
                IsActive = [bool]$Matches[3]
            }
        }
    }

    return $plans
}

function Resolve-PowerPlan {
    <#
    .SYNOPSIS
        Finds the best matching power plan for the requested mode.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [ValidateSet('PluggedIn', 'Battery')]
        [string]$Mode,

        [Parameter(Mandatory = $true)]
        [object]$PowerConfig,

        [Parameter()]
        [array]$AvailablePlans
    )

    if (-not $AvailablePlans -or $AvailablePlans.Count -eq 0) {
        $AvailablePlans = @(Get-PowerPlans)
    }

    if ($Mode -eq 'PluggedIn') {
        $explicitGuid = [string]$PowerConfig.plugged_in_plan_guid
        $keywords     = @($PowerConfig.plugged_in_plan_keywords)
        $fallbackGuid = [string]$PowerConfig.plugged_in_fallback_guid
    }
    else {
        $explicitGuid = [string]$PowerConfig.battery_plan_guid
        $keywords     = @($PowerConfig.battery_plan_keywords)
        $fallbackGuid = [string]$PowerConfig.battery_fallback_guid
    }

    # 1. Explicit GUID configured in config.json
    if (-not [string]::IsNullOrWhiteSpace($explicitGuid)) {
        $normalized = $explicitGuid.Trim().ToLowerInvariant()
        $match = $AvailablePlans | Where-Object { $_.Guid -eq $normalized } | Select-Object -First 1
        if ($match) {
            return [PSCustomObject]@{ Guid = $match.Guid; Name = $match.Name; Source = 'config_guid'; Exists = $true }
        }
        return [PSCustomObject]@{ Guid = $normalized; Name = 'Configured GUID'; Source = 'config_guid'; Exists = $false }
    }

    # 2. Match by keyword priority order against installed plans
    foreach ($keyword in $keywords) {
        if ([string]::IsNullOrWhiteSpace($keyword)) { continue }
        $match = $AvailablePlans | Where-Object { $_.Name -like "*$keyword*" } | Select-Object -First 1
        if ($match) {
            return [PSCustomObject]@{ Guid = $match.Guid; Name = $match.Name; Source = "keyword:$keyword"; Exists = $true }
        }
    }

    # 3. Fallback standard Windows GUID
    if (-not [string]::IsNullOrWhiteSpace($fallbackGuid)) {
        $normalizedFallback = $fallbackGuid.Trim().ToLowerInvariant()
        $match = $AvailablePlans | Where-Object { $_.Guid -eq $normalizedFallback } | Select-Object -First 1
        if ($match) {
            return [PSCustomObject]@{ Guid = $match.Guid; Name = $match.Name; Source = 'fallback_guid'; Exists = $true }
        }
        return [PSCustomObject]@{ Guid = $normalizedFallback; Name = 'Fallback GUID'; Source = 'fallback_guid'; Exists = $false }
    }

    return $null
}

function Get-CurrentTurboMode {
    <#
    .SYNOPSIS
        Queries the active power scheme's AC and DC PERFBOOSTMODE indices.
    #>
    [CmdletBinding()]
    param()

    $acValue = $null
    $dcValue = $null

    $output = & powercfg /query SCHEME_CURRENT $script:SubgroupProcessorGuid $script:SettingPerfBoostGuid 2>&1
    foreach ($line in $output) {
        $text = [string]$line
        if ($text -match 'Current AC Power Setting Index:\s*0x([0-9a-fA-F]+)') {
            $acValue = [Convert]::ToInt32($Matches[1], 16)
        }
        elseif ($text -match 'Current DC Power Setting Index:\s*0x([0-9a-fA-F]+)') {
            $dcValue = [Convert]::ToInt32($Matches[1], 16)
        }
    }

    return [PSCustomObject]@{
        AcIndex = $acValue
        DcIndex = $dcValue
    }
}

function Set-PowerProfile {
    <#
    .SYNOPSIS
        Applies the power plan and CPU Turbo Boost setting for the target mode.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [ValidateSet('PluggedIn', 'Battery')]
        [string]$Mode,

        [Parameter(Mandatory = $true)]
        [object]$Config,

        [Parameter()]
        [hashtable]$State,

        [Parameter()]
        [switch]$DryRun
    )

    $actions = @()
    $warnings = @()

    try {
        $powerConfig = $Config.power
        $plans = @(Get-PowerPlans)
        $activePlan = $plans | Where-Object { $_.IsActive } | Select-Object -First 1
        $targetPlan = Resolve-PowerPlan -Mode $Mode -PowerConfig $powerConfig -AvailablePlans $plans

        $targetThrottleMax = $null
        if ($Mode -eq 'PluggedIn') {
            $targetTurbo = [int]$powerConfig.plugged_in_turbo_mode
            $turboName = if ($script:PerfBoostLabels.ContainsKey($targetTurbo)) { $script:PerfBoostLabels[$targetTurbo] } else { 'Custom' }
            $turboLabel = "$turboName ($targetTurbo)"
            $targetThrottleMax = if ($powerConfig.PSObject.Properties['plugged_in_max_processor_state']) {
                [int]$powerConfig.plugged_in_max_processor_state
            }
            else {
                100
            }
        }
        else {
            $targetTurbo = [int]$powerConfig.battery_turbo_mode
            $turboName = if ($script:PerfBoostLabels.ContainsKey($targetTurbo)) { $script:PerfBoostLabels[$targetTurbo] } else { 'Custom' }
            $turboLabel = "$turboName ($targetTurbo)"
            if ($powerConfig.PSObject.Properties['battery_max_processor_state'] -and $null -ne $powerConfig.battery_max_processor_state) {
                $targetThrottleMax = [int]$powerConfig.battery_max_processor_state
            }
        }

        if ($targetTurbo -lt 0 -or $targetTurbo -gt 6) {
            throw "Invalid PERFBOOSTMODE value '$targetTurbo'. Expected an integer between 0 and 6."
        }
        if ($null -ne $targetThrottleMax -and ($targetThrottleMax -lt 5 -or $targetThrottleMax -gt 100)) {
            throw "Invalid PROCTHROTTLEMAX value '$targetThrottleMax'. Expected an integer between 5 and 100."
        }

        # Save previous state before entering Battery mode (real runs only)
        if (-not $DryRun -and $Mode -eq 'Battery' -and $null -ne $State) {
            if ($activePlan) {
                $State['previous_power_plan_guid'] = $activePlan.Guid
                $State['previous_power_plan_name'] = $activePlan.Name
            }
            $currentTurbo = Get-CurrentTurboMode
            if ($null -ne $currentTurbo.AcIndex) {
                $State['previous_turbo_ac'] = $currentTurbo.AcIndex
            }
            if ($null -ne $currentTurbo.DcIndex) {
                $State['previous_turbo_dc'] = $currentTurbo.DcIndex
            }
        }

        # Step 1: Switch Windows power plan
        if ($null -ne $targetPlan) {
            if ($DryRun) {
                if ($targetPlan.Exists) {
                    $actions += "[DRY-RUN] Would set active power plan to '$($targetPlan.Name)' ($($targetPlan.Guid))."
                }
                else {
                    $actions += "[DRY-RUN] Would attempt power plan GUID $($targetPlan.Guid) (not currently listed; may be hidden by Modern Standby)."
                }
            }
            else {
                if ($activePlan -and $activePlan.Guid -eq $targetPlan.Guid) {
                    $actions += "Power plan already active: '$($targetPlan.Name)' ($($targetPlan.Guid))."
                }
                else {
                    $setPlanOut = & powercfg /setactive $targetPlan.Guid 2>&1
                    if ($LASTEXITCODE -eq 0) {
                        $actions += "Set active power plan to '$($targetPlan.Name)' ($($targetPlan.Guid))."
                    }
                    else {
                        $detail = ($setPlanOut -join ' ').Trim()
                        $warnings += "Could not activate power plan $($targetPlan.Guid) (Modern Standby laptops often expose only 'Balanced'). Details: $detail"
                    }
                }
            }
        }
        else {
            $warnings += "No power plan matched for mode '$Mode'. Keeping current active plan."
        }

        # Step 2: Set CPU Turbo Boost mode (PERFBOOSTMODE) and PluggedIn PROCTHROTTLEMAX on active scheme
        if ($DryRun) {
            if ($null -ne $targetThrottleMax) {
                $actions += "[DRY-RUN] Would set PROCTHROTTLEMAX (AC & DC) to ${targetThrottleMax}% on SCHEME_CURRENT."
            }
            $actions += "[DRY-RUN] Would set PERFBOOSTMODE (AC & DC) to $turboLabel on SCHEME_CURRENT."
            return [PSCustomObject]@{
                Module  = 'power'
                Status  = 'DryRun'
                Message = "Previewed power plan and CPU Turbo Boost changes for $Mode."
                Actions = $actions
            }
        }

        # Apply to both AC and DC so manual testing (-Mode Battery while plugged in)
        # immediately reflects the requested boost behavior.
        if ($null -ne $targetThrottleMax) {
            $maxAcOut = & powercfg /setacvalueindex SCHEME_CURRENT $script:SubgroupProcessorGuid $script:SettingProcThrottleMaxGuid $targetThrottleMax 2>&1
            $maxAcCode = $LASTEXITCODE
            $maxDcOut = & powercfg /setdcvalueindex SCHEME_CURRENT $script:SubgroupProcessorGuid $script:SettingProcThrottleMaxGuid $targetThrottleMax 2>&1
            $maxDcCode = $LASTEXITCODE
            if ($maxAcCode -eq 0 -and $maxDcCode -eq 0) {
                $actions += "Set CPU PROCTHROTTLEMAX (AC & DC) to ${targetThrottleMax}%."
            }
            else {
                $maxErrText = (@($maxAcOut, $maxDcOut) | ForEach-Object { [string]$_ }) -join ' '
                $warnings += "powercfg returned non-zero while updating PROCTHROTTLEMAX: $($maxErrText.Trim())"
            }
        }

        $acOut = & powercfg /setacvalueindex SCHEME_CURRENT $script:SubgroupProcessorGuid $script:SettingPerfBoostGuid $targetTurbo 2>&1
        $acCode = $LASTEXITCODE
        $dcOut = & powercfg /setdcvalueindex SCHEME_CURRENT $script:SubgroupProcessorGuid $script:SettingPerfBoostGuid $targetTurbo 2>&1
        $dcCode = $LASTEXITCODE
        $applyOut = & powercfg /setactive SCHEME_CURRENT 2>&1
        $applyCode = $LASTEXITCODE

        if ($acCode -eq 0 -and $dcCode -eq 0 -and $applyCode -eq 0) {
            $actions += "Set CPU PERFBOOSTMODE (AC & DC) to $turboLabel."
        }
        else {
            $errText = (@($acOut, $dcOut, $applyOut) | ForEach-Object { [string]$_ }) -join ' '
            $warnings += "powercfg returned non-zero while updating PERFBOOSTMODE: $($errText.Trim())"
        }

        if ($warnings.Count -gt 0) {
            return [PSCustomObject]@{
                Module  = 'power'
                Status  = 'Warning'
                Message = ($warnings -join ' | ')
                Actions = $actions
            }
        }

        return [PSCustomObject]@{
            Module  = 'power'
            Status  = 'Success'
            Message = "Power profile applied for $Mode."
            Actions = $actions
        }
    }
    catch {
        return [PSCustomObject]@{
            Module  = 'power'
            Status  = 'Failed'
            Message = $_.Exception.Message
            Actions = $actions
        }
    }
}
