<#
.SYNOPSIS
    Safe GPU handoff adapter module for laptop-power-switcher.

.DESCRIPTION
    Performs a fail-safe integrated GPU (iGPU) health check before disabling the
    dedicated GPU (dGPU), updates Windows per-app DirectX graphics preferences,
    and powers down/re-enables the dGPU via either ACPI/WMI Eco Mode or PnP
    device control fallback. Vendor-neutral naming allows adding profiles in v2.
    Compatible with Windows PowerShell 5.1 and PowerShell 7+.
#>

Set-StrictMode -Version Latest

function ConvertTo-UInt32Value {
    <#
    .SYNOPSIS
        Parses decimal or 0x-prefixed hexadecimal strings into uint32.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [object]$Value
    )

    if ($Value -is [uint32]) { return $Value }
    if ($Value -is [int] -or $Value -is [long]) { return [uint32]$Value }

    $text = ([string]$Value).Trim()
    if ($text -match '^0[xX]([0-9a-fA-F]+)$') {
        return [Convert]::ToUInt32($Matches[1], 16)
    }
    return [Convert]::ToUInt32($text, 10)
}

function Find-GpuAdapters {
    <#
    .SYNOPSIS
        Auto-detects integrated and dedicated display adapters using config keywords.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [object]$Config
    )

    $allDisplay = @(Get-PnpDevice -Class Display -ErrorAction Stop)
    $igpuKeywords = @($Config.hardware.igpu_match_keywords)
    $dgpuKeywords = @($Config.hardware.dgpu_match_keywords)

    $igpuCandidates = @()
    $dgpuCandidates = @()

    foreach ($device in $allDisplay) {
        $name = [string]$device.FriendlyName
        if ([string]::IsNullOrWhiteSpace($name)) { continue }

        # Skip generic fallback software driver during auto-detection
        if ($name -like '*Basic Display*' -or $name -like '*Remote*' -or $name -like '*Indirect Display*') {
            continue
        }

        $matchedDgpu = $false
        foreach ($kw in $dgpuKeywords) {
            if (-not [string]::IsNullOrWhiteSpace($kw) -and $name -like "*$kw*") {
                $dgpuCandidates += $device
                $matchedDgpu = $true
                break
            }
        }

        if (-not $matchedDgpu) {
            foreach ($kw in $igpuKeywords) {
                if (-not [string]::IsNullOrWhiteSpace($kw) -and $name -like "*$kw*") {
                    $igpuCandidates += $device
                    break
                }
            }
        }
    }

    # Prefer currently OK devices if multiple matches exist (e.g., old driver remnants)
    $igpu = $igpuCandidates | Sort-Object @{ Expression = { if ($_.Status -eq 'OK') { 0 } else { 1 } } }, @{ Expression = { if ($_.Present) { 0 } else { 1 } } } | Select-Object -First 1
    $dgpu = $dgpuCandidates | Sort-Object @{ Expression = { if ($_.Status -eq 'OK') { 0 } else { 1 } } }, @{ Expression = { if ($_.Present) { 0 } else { 1 } } } | Select-Object -First 1

    return [PSCustomObject]@{
        IntegratedGpu = $igpu
        DedicatedGpu  = $dgpu
        AllAdapters   = $allDisplay
    }
}

function Test-IntegratedGpuHealthy {
    <#
    .SYNOPSIS
        Fail-safe check confirming the integrated GPU is present, enabled, and error-free.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [object]$Config,

        [Parameter()]
        [string]$DgpuInstanceId = ''
    )

    $configuredIgpuId = ([string]$Config.hardware.igpu_instance_id).Trim()
    $allDisplay = @(Get-PnpDevice -Class Display -ErrorAction Stop)
    $igpuDevice = $null

    if (-not [string]::IsNullOrWhiteSpace($configuredIgpuId)) {
        $igpuDevice = $allDisplay | Where-Object { $_.InstanceId -eq $configuredIgpuId } | Select-Object -First 1
    }

    if (-not $igpuDevice) {
        $detected = Find-GpuAdapters -Config $Config
        $igpuDevice = $detected.IntegratedGpu
    }

    if (-not $igpuDevice) {
        return [PSCustomObject]@{
            IsHealthy = $false
            Reason    = 'No integrated GPU device could be found in Device Manager.'
            Device    = $null
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($DgpuInstanceId) -and $igpuDevice.InstanceId -eq $DgpuInstanceId) {
        return [PSCustomObject]@{
            IsHealthy = $false
            Reason    = 'Safety abort: igpu_instance_id matches dgpu_instance_id.'
            Device    = $igpuDevice
        }
    }

    if ($igpuDevice.FriendlyName -like '*Basic Display*') {
        return [PSCustomObject]@{
            IsHealthy = $false
            Reason    = "Integrated GPU is running as '$($igpuDevice.FriendlyName)' without its hardware driver."
            Device    = $igpuDevice
        }
    }

    if ($igpuDevice.Status -ne 'OK') {
        return [PSCustomObject]@{
            IsHealthy = $false
            Reason    = "Integrated GPU '$($igpuDevice.FriendlyName)' status is '$($igpuDevice.Status)' (expected 'OK')."
            Device    = $igpuDevice
        }
    }

    # Double-check PnP problem code if available
    try {
        $probProp = Get-PnpDeviceProperty -InstanceId $igpuDevice.InstanceId -KeyName 'DEVPKEY_Device_ProblemCode' -ErrorAction Stop
        if ($null -ne $probProp.Data -and [int]$probProp.Data -ne 0) {
            return [PSCustomObject]@{
                IsHealthy = $false
                Reason    = "Integrated GPU '$($igpuDevice.FriendlyName)' reports PnP problem code $($probProp.Data)."
                Device    = $igpuDevice
            }
        }
    }
    catch {
        # Some PowerShell / driver environments restrict reading this property; Status -eq 'OK' already passed.
    }

    return [PSCustomObject]@{
        IsHealthy = $true
        Reason    = "Integrated GPU '$($igpuDevice.FriendlyName)' is present, enabled, and healthy (Status=OK)."
        Device    = $igpuDevice
    }
}

function Set-WindowsGraphicsPreferences {
    <#
    .SYNOPSIS
        Updates HKCU DirectX UserGpuPreferences to steer configured apps between iGPU (1) and dGPU (2).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [ValidateSet('PluggedIn', 'Battery')]
        [string]$Mode,

        [Parameter(Mandatory = $true)]
        [object]$GpuConfig,

        [Parameter()]
        [hashtable]$State,

        [Parameter()]
        [switch]$DryRun
    )

    $actions = @()
    if (-not $GpuConfig.set_windows_graphics_preference) {
        return $actions
    }

    $regPath = 'HKCU:\Software\Microsoft\DirectX\UserGpuPreferences'
    $configuredApps = @($GpuConfig.graphics_preference_apps | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })
    $overrideExisting = [bool]$GpuConfig.override_existing_high_perf_entries

    if ($Mode -eq 'Battery') {
        $targetApps = @($configuredApps)

        if ($overrideExisting -and (Test-Path -Path $regPath)) {
            $props = Get-ItemProperty -Path $regPath -ErrorAction SilentlyContinue
            if ($props) {
                foreach ($p in $props.PSObject.Properties) {
                    if ($p.Name -in @('PSPath', 'PSParentPath', 'PSChildName', 'PSDrive', 'PSProvider', 'DirectXUserGlobalSettings')) {
                        continue
                    }
                    $val = [string]$p.Value
                    if ($val -match 'GpuPreference=2' -and -not ($targetApps -contains $p.Name)) {
                        $targetApps += $p.Name
                    }
                }
            }
        }

        if ($targetApps.Count -eq 0) {
            $actions += 'No app paths listed in graphics_preference_apps; Windows will keep default per-app GPU preferences.'
            return $actions
        }

        $savedMap = @{}
        if ($null -ne $State -and $State.ContainsKey('previous_gpu_prefs') -and ($State['previous_gpu_prefs'] -is [hashtable])) {
            $savedMap = $State['previous_gpu_prefs']
        }

        foreach ($appPath in $targetApps) {
            if ($DryRun) {
                $actions += "[DRY-RUN] Would set Windows graphics preference to Power Saving (iGPU) for '$appPath'."
                continue
            }

            if (-not (Test-Path -Path $regPath)) {
                New-Item -Path $regPath -Force | Out-Null
            }

            $existing = (Get-ItemProperty -Path $regPath -Name $appPath -ErrorAction SilentlyContinue)
            if ($existing -and $null -ne $existing.$appPath -and -not $savedMap.ContainsKey($appPath)) {
                $savedMap[$appPath] = [string]$existing.$appPath
            }
            elseif (-not $savedMap.ContainsKey($appPath)) {
                $savedMap[$appPath] = '__ABSENT__'
            }

            New-ItemProperty -Path $regPath -Name $appPath -Value 'GpuPreference=1;' -PropertyType String -Force | Out-Null
            $actions += "Set Windows graphics preference to Power Saving (iGPU) for '$appPath'."
        }

        if (-not $DryRun -and $null -ne $State) {
            $State['previous_gpu_prefs'] = $savedMap
        }
    }
    else {
        $restoredAny = $false
        if ($null -ne $State -and $State.ContainsKey('previous_gpu_prefs') -and ($State['previous_gpu_prefs'] -is [hashtable])) {
            foreach ($entry in @($State['previous_gpu_prefs'].GetEnumerator())) {
                $appPath = [string]$entry.Key
                $prevVal = [string]$entry.Value
                $restoredAny = $true

                if ($DryRun) {
                    $desc = if ($prevVal -eq '__ABSENT__') { 'remove override' } else { "restore '$prevVal'" }
                    $actions += "[DRY-RUN] Would $desc for Windows graphics preference '$appPath'."
                    continue
                }

                if (-not (Test-Path -Path $regPath)) { continue }

                if ($prevVal -eq '__ABSENT__') {
                    Remove-ItemProperty -Path $regPath -Name $appPath -ErrorAction SilentlyContinue
                    $actions += "Removed temporary iGPU graphics preference override for '$appPath'."
                }
                else {
                    New-ItemProperty -Path $regPath -Name $appPath -Value $prevVal -PropertyType String -Force | Out-Null
                    $actions += "Restored Windows graphics preference '$prevVal' for '$appPath'."
                }
            }

            if (-not $DryRun) {
                $State.Remove('previous_gpu_prefs')
            }
        }

        # For explicitly configured apps without saved state, set High Performance (2)
        if (-not $restoredAny -and $configuredApps.Count -gt 0) {
            foreach ($appPath in $configuredApps) {
                if ($DryRun) {
                    $actions += "[DRY-RUN] Would set Windows graphics preference to High Performance (dGPU) for '$appPath'."
                    continue
                }

                if (-not (Test-Path -Path $regPath)) {
                    New-Item -Path $regPath -Force | Out-Null
                }
                New-ItemProperty -Path $regPath -Name $appPath -Value 'GpuPreference=2;' -PropertyType String -Force | Out-Null
                $actions += "Set Windows graphics preference to High Performance (dGPU) for '$appPath'."
            }
        }
    }

    return $actions
}

function Test-AcpiGpuInterfaceAvailable {
    <#
    .SYNOPSIS
        Checks whether the configured vendor ACPI/WMI GPU interface exists.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [object]$GpuConfig
    )

    $namespace = [string]$GpuConfig.acpi_method_namespace
    $className = [string]$GpuConfig.acpi_class_name
    if ([string]::IsNullOrWhiteSpace($namespace) -or [string]::IsNullOrWhiteSpace($className)) {
        return $false
    }

    try {
        $instance = Get-CimInstance -Namespace $namespace -ClassName $className -ErrorAction Stop | Select-Object -First 1
        return ($null -ne $instance)
    }
    catch {
        return $false
    }
}

function Invoke-AcpiEcoMode {
    <#
    .SYNOPSIS
        Invokes the vendor ACPI/WMI DEVS method to power-gate or restore the dGPU.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [bool]$EnableEcoMode,

        [Parameter(Mandatory = $true)]
        [object]$GpuConfig
    )

    $namespace = [string]$GpuConfig.acpi_method_namespace
    $className = [string]$GpuConfig.acpi_class_name
    $deviceId  = ConvertTo-UInt32Value -Value $GpuConfig.device_id_eco_mode
    $statusVal = if ($EnableEcoMode) {
        ConvertTo-UInt32Value -Value $GpuConfig.acpi_eco_enabled_value
    }
    else {
        ConvertTo-UInt32Value -Value $GpuConfig.acpi_eco_disabled_value
    }

    $instance = Get-CimInstance -Namespace $namespace -ClassName $className -ErrorAction Stop | Select-Object -First 1
    if (-not $instance) {
        throw "ACPI WMI class '$namespace\$className' is not available on this system."
    }

    $result = Invoke-CimMethod -InputObject $instance -MethodName 'DEVS' -Arguments @{
        Device_ID      = $deviceId
        Control_status = $statusVal
    } -ErrorAction Stop

    # On ASUS ATK WMI, result == 1 indicates firmware accepted the request.
    $returnCode = $null
    if ($null -ne $result -and $result.PSObject.Properties['result']) {
        $returnCode = [int64]$result.result
    }

    if ($null -ne $returnCode -and $returnCode -ne 1) {
        throw "ACPI firmware rejected DEVS($($GpuConfig.device_id_eco_mode), $statusVal) with result=$returnCode. An app or external display may be holding the dGPU active."
    }

    return $returnCode
}

function Test-GpuInUse {
    <#
    .SYNOPSIS
        Checks whether any non-ignored process is actively using the dedicated GPU via nvidia-smi.
        Fails safe (returns InUse=$true) if nvidia-smi is unavailable or errors so
        Eco Mode never interrupts or crashes an active game.
    #>
    [CmdletBinding()]
    param(
        [Parameter()]
        [string[]]$IgnoreProcesses = @(),

        [Parameter()]
        [string[]]$FallbackProcessNames = @()
    )

    $allDetected = @()
    $blockingProcesses = @()
    $ignoredProcesses = @()
    $ignoreSet = @($IgnoreProcesses | ForEach-Object { ([string]$_).Trim().ToLowerInvariant() } | Where-Object { $_ -ne '' })
    $queryError = ''
    $nvidiaSmi = Get-Command -Name 'nvidia-smi' -ErrorAction SilentlyContinue

    if ($nvidiaSmi) {
        try {
            # 1. Check CUDA/compute apps via nvidia-smi CSV query
            $computeOut = & $nvidiaSmi.Source --query-compute-apps=pid,process_name --format=csv,noheader 2>&1
            $computeCode = $LASTEXITCODE
            if ($computeCode -ne 0) {
                throw "nvidia-smi compute query exited with code $computeCode."
            }

            foreach ($line in @($computeOut)) {
                $text = ([string]$line).Trim()
                if ([string]::IsNullOrWhiteSpace($text)) { continue }
                if ($text -match '^(\d+)\s*,\s*(.+)$') {
                    $procPath = $Matches[2].Trim()
                    $procName = Split-Path -Path $procPath -Leaf
                    if ([string]::IsNullOrWhiteSpace($procName)) { $procName = $procPath }
                    if (-not ($allDetected -contains $procName)) {
                        $allDetected += $procName
                    }
                }
            }

            # 2. Also check nvidia-smi Processes table to catch DirectX/Vulkan/OpenGL games (Type G / C+G)
            $fullOut = & $nvidiaSmi.Source 2>&1
            if ($LASTEXITCODE -eq 0) {
                $inProcessesSection = $false
                foreach ($line in @($fullOut)) {
                    $text = [string]$line
                    if ($text -match '\|\s*Processes:\s*') {
                        $inProcessesSection = $true
                        continue
                    }
                    if (-not $inProcessesSection) { continue }
                    if ($text -match 'No running processes found') { break }
                    if ($text -match '^\|\s*\d+\s+\S+\s+\S+\s+\d+\s+[CG+]+\s+(.+?)\s+(?:\d+MiB|N/A)\s*\|$') {
                        $rawProc = $Matches[1].Trim()
                        $procName = Split-Path -Path $rawProc -Leaf
                        if ([string]::IsNullOrWhiteSpace($procName)) { $procName = $rawProc }
                        if (-not ($allDetected -contains $procName)) {
                            $allDetected += $procName
                        }
                    }
                }
            }

            # 3. Filter out ignored background processes (case-insensitive, handles truncated '...' prefixes)
            foreach ($procName in $allDetected) {
                $isIgnored = $false
                if ($procName.StartsWith('...')) {
                    $cleanProc = $procName.Substring(3).TrimStart()
                    if (-not [string]::IsNullOrWhiteSpace($cleanProc)) {
                        foreach ($ignoreName in $ignoreSet) {
                            if ($ignoreName.EndsWith($cleanProc, [System.StringComparison]::OrdinalIgnoreCase)) {
                                $isIgnored = $true
                                break
                            }
                        }
                    }
                }
                else {
                    $isIgnored = ($ignoreSet -contains $procName.ToLowerInvariant())
                }

                if ($isIgnored) {
                    $ignoredProcesses += $procName
                }
                else {
                    $blockingProcesses += $procName
                }
            }

            $ignoredSuffix = if ($ignoredProcesses.Count -gt 0) {
                " (ignored background: $($ignoredProcesses -join ', '))"
            }
            else {
                ''
            }

            if ($blockingProcesses.Count -gt 0) {
                return [PSCustomObject]@{
                    InUse            = $true
                    Processes        = $blockingProcesses
                    IgnoredProcesses = $ignoredProcesses
                    Source           = 'nvidia-smi'
                    Reason           = "dGPU is currently in use by $($blockingProcesses -join ', ')$ignoredSuffix."
                }
            }

            return [PSCustomObject]@{
                InUse            = $false
                Processes        = @()
                IgnoredProcesses = $ignoredProcesses
                Source           = 'nvidia-smi'
                Reason           = if ($ignoredProcesses.Count -gt 0) {
                    "dGPU is idle for Eco Mode$ignoredSuffix."
                }
                else {
                    'dGPU is idle (no active processes reported by nvidia-smi).'
                }
            }
        }
        catch {
            $queryError = $_.Exception.Message
        }
    }
    else {
        $queryError = 'nvidia-smi not found on PATH.'
    }

    # Fallback when nvidia-smi is missing or fails: check optional game process names, then fail safe
    if ($FallbackProcessNames.Count -gt 0) {
        $runningGames = @(Get-Process -Name $FallbackProcessNames -ErrorAction SilentlyContinue |
            Select-Object -ExpandProperty ProcessName -Unique)
        if ($runningGames.Count -gt 0) {
            return [PSCustomObject]@{
                InUse            = $true
                Processes        = $runningGames
                IgnoredProcesses = @()
                Source           = 'process_fallback'
                Reason           = "dGPU fallback detected running process(es): $($runningGames -join ', ')."
            }
        }
    }

    return [PSCustomObject]@{
        InUse            = $true
        Processes        = @()
        IgnoredProcesses = @()
        Source           = 'fail_safe'
        Reason           = "Could not verify dGPU idle state ($queryError); skipping Eco Mode safely."
    }
}

function Test-IsAdministrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Set-GpuProfile {
    <#
    .SYNOPSIS
        Safely hands off graphics execution between dGPU and iGPU for the target mode.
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
    $gpuConfig = $Config.gpu

    if (-not $gpuConfig.enabled) {
        return [PSCustomObject]@{
            Module  = 'gpu'
            Status  = 'Skipped'
            Message = 'GPU switching is disabled in config.json.'
            Actions = @('GPU module skipped (gpu.enabled = false).')
        }
    }

    $method = ([string]$gpuConfig.method).Trim().ToLowerInvariant()
    if ($method -notin @('auto', 'acpi', 'pnp')) {
        return [PSCustomObject]@{
            Module  = 'gpu'
            Status  = 'Failed'
            Message = "Invalid gpu.method '$method'. Expected 'auto', 'acpi', or 'pnp'."
            Actions = $actions
        }
    }

    # Resolve dGPU InstanceId from config or auto-detection
    $dgpuId = ([string]$Config.hardware.dgpu_instance_id).Trim()
    $dgpuName = ([string]$Config.hardware.dgpu_friendly_name).Trim()
    $dgpuDevice = $null

    try {
        $allDisplay = @(Get-PnpDevice -Class Display -ErrorAction Stop)
        if (-not [string]::IsNullOrWhiteSpace($dgpuId)) {
            $dgpuDevice = $allDisplay | Where-Object { $_.InstanceId -eq $dgpuId } | Select-Object -First 1
        }
        if (-not $dgpuDevice) {
            $detected = Find-GpuAdapters -Config $Config
            if ($detected.DedicatedGpu) {
                $dgpuDevice = $detected.DedicatedGpu
                $dgpuId = $dgpuDevice.InstanceId
            }
        }
        if ($dgpuDevice -and [string]::IsNullOrWhiteSpace($dgpuName)) {
            $dgpuName = [string]$dgpuDevice.FriendlyName
        }
    }
    catch {
        $warnings += "Unable to enumerate display adapters via PnP: $($_.Exception.Message)"
    }

    if ([string]::IsNullOrWhiteSpace($dgpuName)) {
        $dgpuName = 'Dedicated GPU'
    }

    $vendorProfile = ([string]$Config.vendor_profile).Trim().ToLowerInvariant()
    $acpiProfileSupported = $vendorProfile -like 'asus_*'

    if ($Mode -eq 'Battery') {
        # --- Step 1: MANDATORY Fail-Safe Integrated GPU Check ---
        if ($gpuConfig.require_igpu_healthy) {
            $igpuCheck = Test-IntegratedGpuHealthy -Config $Config -DgpuInstanceId $dgpuId
            if (-not $igpuCheck.IsHealthy) {
                return [PSCustomObject]@{
                    Module  = 'gpu'
                    Status  = 'Failed'
                    Message = "FAIL-SAFE ABORT: Refusing to disable dGPU. $($igpuCheck.Reason)"
                    Actions = @("Aborted dGPU disable to prevent a black screen: $($igpuCheck.Reason)")
                }
            }
            $actions += $igpuCheck.Reason
        }
        else {
            $warnings += 'Warning: gpu.require_igpu_healthy is false. Fail-safe iGPU check bypassed.'
        }

        # --- Step 1b: Idle Guard (skip Eco Mode if any process is actively using the dGPU) ---
        $onlyToggleWhenIdle = $true
        if ($gpuConfig.PSObject.Properties['onlyToggleWhenIdle'] -and $null -ne $gpuConfig.onlyToggleWhenIdle) {
            $onlyToggleWhenIdle = [bool]$gpuConfig.onlyToggleWhenIdle
        }

        if ($onlyToggleWhenIdle) {
            $ignoreList = @()
            if ($gpuConfig.PSObject.Properties['idleIgnoreProcesses'] -and $null -ne $gpuConfig.idleIgnoreProcesses) {
                $ignoreList = @($gpuConfig.idleIgnoreProcesses)
            }
            $idleCheck = Test-GpuInUse -IgnoreProcesses $ignoreList
            if ($idleCheck.InUse) {
                $skipMsg = if ($idleCheck.Processes.Count -gt 0) {
                    $ignoredInfo = if ($idleCheck.IgnoredProcesses.Count -gt 0) {
                        " (ignored background: $($idleCheck.IgnoredProcesses -join ', '))"
                    }
                    else {
                        ''
                    }
                    "Skipping Eco Mode: dGPU is currently in use by $($idleCheck.Processes -join ', ')$ignoredInfo."
                }
                else {
                    "Skipping Eco Mode: $($idleCheck.Reason)"
                }
                $actions += $skipMsg
                return [PSCustomObject]@{
                    Module  = 'gpu'
                    Status  = 'Skipped'
                    Message = $skipMsg
                    Actions = $actions
                }
            }
            $actions += $idleCheck.Reason
        }

        # --- Step 2: Shift Windows graphics preferences off dGPU to iGPU ---
        try {
            $prefActions = @(Set-WindowsGraphicsPreferences -Mode 'Battery' -GpuConfig $gpuConfig -State $State -DryRun:$DryRun)
            $actions += $prefActions
        }
        catch {
            $warnings += "Could not update Windows graphics preferences: $($_.Exception.Message)"
        }

        # --- Step 3: Disable / power-gate dedicated GPU ---
        if ($DryRun) {
            $planText = switch ($method) {
                'acpi' { "ACPI/WMI Eco Mode ($($gpuConfig.acpi_class_name) DEVS $($gpuConfig.device_id_eco_mode)=$($gpuConfig.acpi_eco_enabled_value))" }
                'pnp'  { "PnP Disable-PnpDevice on '$dgpuName' ($dgpuId)" }
                default {
                    if ($acpiProfileSupported -and (Test-AcpiGpuInterfaceAvailable -GpuConfig $gpuConfig)) {
                        "ACPI/WMI Eco Mode (with PnP fallback) on '$dgpuName'"
                    }
                    else {
                        "PnP Disable-PnpDevice fallback on '$dgpuName' ($dgpuId)"
                    }
                }
            }
            $actions += "[DRY-RUN] Would disable dedicated GPU via $planText."
            return [PSCustomObject]@{
                Module  = 'gpu'
                Status  = 'DryRun'
                Message = "Previewed safe iGPU check, preference handoff, and dGPU disable for $Mode."
                Actions = $actions
            }
        }

        if (-not (Test-IsAdministrator)) {
            return [PSCustomObject]@{
                Module  = 'gpu'
                Status  = 'Failed'
                Message = 'Administrator privileges are required to disable the dedicated GPU.'
                Actions = $actions
            }
        }

        $disabled = $false

        # Try ACPI/WMI Eco Mode first when configured as 'acpi' or 'auto'
        if (($method -eq 'acpi' -or $method -eq 'auto') -and $acpiProfileSupported) {
            try {
                if (Test-AcpiGpuInterfaceAvailable -GpuConfig $gpuConfig) {
                    $null = Invoke-AcpiEcoMode -EnableEcoMode $true -GpuConfig $gpuConfig
                    $actions += "Enabled ACPI/WMI Eco Mode to power off '$dgpuName'."
                    $disabled = $true
                    if ($null -ne $State) { $State['last_gpu_disable_method'] = 'acpi' }
                }
                elseif ($method -eq 'acpi') {
                    throw "ACPI/WMI interface '$($gpuConfig.acpi_method_namespace)\$($gpuConfig.acpi_class_name)' is not available."
                }
                else {
                    $warnings += "ACPI/WMI Eco Mode interface unavailable; falling back to Disable-PnpDevice."
                }
            }
            catch {
                if ($method -eq 'acpi') {
                    return [PSCustomObject]@{
                        Module  = 'gpu'
                        Status  = 'Failed'
                        Message = "ACPI/WMI Eco Mode failed: $($_.Exception.Message)"
                        Actions = $actions
                    }
                }
                $warnings += "ACPI/WMI Eco Mode failed ($($_.Exception.Message)); falling back to Disable-PnpDevice."
            }
        }
        elseif ($method -eq 'acpi' -and -not $acpiProfileSupported) {
            return [PSCustomObject]@{
                Module  = 'gpu'
                Status  = 'Failed'
                Message = "Vendor profile '$vendorProfile' does not define an ACPI Eco Mode adapter. Set gpu.method to 'pnp' or 'auto'."
                Actions = $actions
            }
        }

        # Fallback (or explicit 'pnp'): Disable-PnpDevice
        if (-not $disabled) {
            if ([string]::IsNullOrWhiteSpace($dgpuId)) {
                return [PSCustomObject]@{
                    Module  = 'gpu'
                    Status  = 'Failed'
                    Message = 'Dedicated GPU InstanceId is unknown; run setup.ps1 to auto-detect hardware IDs.'
                    Actions = $actions
                }
            }

            try {
                $current = Get-PnpDevice -InstanceId $dgpuId -ErrorAction Stop
                if ($current.Status -ne 'OK') {
                    $actions += "Dedicated GPU '$dgpuName' is already disabled or powered off (Status=$($current.Status))."
                    $disabled = $true
                }
                else {
                    Disable-PnpDevice -InstanceId $dgpuId -Confirm:$false -ErrorAction Stop
                    $actions += "Disabled dedicated GPU '$dgpuName' via PnP fallback."
                    $disabled = $true
                    if ($null -ne $State) { $State['last_gpu_disable_method'] = 'pnp' }
                }
            }
            catch {
                return [PSCustomObject]@{
                    Module  = 'gpu'
                    Status  = 'Failed'
                    Message = "Disable-PnpDevice failed for '$dgpuName': $($_.Exception.Message)"
                    Actions = $actions
                }
            }
        }
    }
    else {
        # --- PluggedIn Mode: Re-enable dGPU first, then restore graphics preferences ---
        if ($DryRun) {
            $planText = switch ($method) {
                'acpi' { "ACPI/WMI Standard Mode ($($gpuConfig.acpi_class_name) DEVS $($gpuConfig.device_id_eco_mode)=$($gpuConfig.acpi_eco_disabled_value))" }
                'pnp'  { "PnP Enable-PnpDevice on '$dgpuName' ($dgpuId)" }
                default {
                    if ($acpiProfileSupported -and (Test-AcpiGpuInterfaceAvailable -GpuConfig $gpuConfig)) {
                        "ACPI/WMI Standard Mode (and PnP verification/enable if needed) on '$dgpuName'"
                    }
                    else {
                        "PnP Enable-PnpDevice on '$dgpuName' ($dgpuId)"
                    }
                }
            }
            $actions += "[DRY-RUN] Would re-enable dedicated GPU via $planText."
            $prefActions = @(Set-WindowsGraphicsPreferences -Mode 'PluggedIn' -GpuConfig $gpuConfig -State $State -DryRun:$DryRun)
            $actions += $prefActions
            return [PSCustomObject]@{
                Module  = 'gpu'
                Status  = 'DryRun'
                Message = "Previewed dGPU re-enable and preference restore for $Mode."
                Actions = $actions
            }
        }

        if (-not (Test-IsAdministrator)) {
            return [PSCustomObject]@{
                Module  = 'gpu'
                Status  = 'Failed'
                Message = 'Administrator privileges are required to re-enable the dedicated GPU.'
                Actions = $actions
            }
        }

        $acpiTried = $false
        $lastMethod = if ($null -ne $State -and $State.ContainsKey('last_gpu_disable_method')) { [string]$State['last_gpu_disable_method'] } else { '' }

        if (($method -eq 'acpi' -or $method -eq 'auto') -and $acpiProfileSupported -and $lastMethod -ne 'pnp') {
            try {
                if (Test-AcpiGpuInterfaceAvailable -GpuConfig $gpuConfig) {
                    $acpiTried = $true
                    $null = Invoke-AcpiEcoMode -EnableEcoMode $false -GpuConfig $gpuConfig
                    $actions += "Disabled ACPI/WMI Eco Mode to restore '$dgpuName' power."
                }
                elseif ($method -eq 'acpi') {
                    throw "ACPI/WMI interface '$($gpuConfig.acpi_method_namespace)\$($gpuConfig.acpi_class_name)' is not available."
                }
            }
            catch {
                if ($method -eq 'acpi') {
                    return [PSCustomObject]@{
                        Module  = 'gpu'
                        Status  = 'Failed'
                        Message = "Failed to disable ACPI/WMI Eco Mode: $($_.Exception.Message)"
                        Actions = $actions
                    }
                }
                $warnings += "ACPI/WMI Eco Mode restore warning ($($_.Exception.Message)); attempting PnP enable check."
            }
        }

        # Verify dGPU is enabled in PnP (handles 'pnp' method and post-ACPI recovery)
        if (-not [string]::IsNullOrWhiteSpace($dgpuId)) {
            try {
                $current = Get-PnpDevice -InstanceId $dgpuId -ErrorAction SilentlyContinue
                if ($current -and $current.Status -ne 'OK') {
                    Enable-PnpDevice -InstanceId $dgpuId -Confirm:$false -ErrorAction Stop
                    $actions += "Enabled dedicated GPU '$dgpuName' via PnP."
                }
                elseif ($current -and $current.Status -eq 'OK') {
                    $actions += "Dedicated GPU '$dgpuName' is online (Status=OK)."
                }
                elseif ($acpiTried) {
                    $warnings += "dGPU '$dgpuName' is still enumerating after ACPI restore. Wait a few seconds or check Device Manager."
                }
                else {
                    $warnings += "dGPU InstanceId '$dgpuId' was not found in Device Manager."
                }
            }
            catch {
                $warnings += "Enable-PnpDevice warning for '$dgpuName': $($_.Exception.Message)"
            }
        }

        # Restore per-app Windows graphics preferences
        try {
            $prefActions = @(Set-WindowsGraphicsPreferences -Mode 'PluggedIn' -GpuConfig $gpuConfig -State $State -DryRun:$DryRun)
            $actions += $prefActions
        }
        catch {
            $warnings += "Could not restore Windows graphics preferences: $($_.Exception.Message)"
        }

        if ($null -ne $State -and $State.ContainsKey('last_gpu_disable_method')) {
            $State.Remove('last_gpu_disable_method')
        }
    }

    if ($warnings.Count -gt 0) {
        return [PSCustomObject]@{
            Module  = 'gpu'
            Status  = 'Warning'
            Message = ($warnings -join ' | ')
            Actions = $actions
        }
    }

    return [PSCustomObject]@{
        Module  = 'gpu'
        Status  = 'Success'
        Message = "GPU profile applied for $Mode."
        Actions = $actions
    }
}
