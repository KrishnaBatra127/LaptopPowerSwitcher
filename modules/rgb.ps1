<#
.SYNOPSIS
    Vendor-abstracted keyboard RGB / backlight adapter for laptop-power-switcher.

.DESCRIPTION
    Isolates brand-specific keyboard lighting commands behind `vendor_profile`
    so additional gaming laptop brands can be added in v2 without modifying
    switch.ps1 or other modules.

    Supported profiles in v1:
      - asus_acpi_v1 : Controls keyboard backlight brightness via ACPI/WMI DEVS
      - custom_cli   : Runs a user-supplied CLI executable with on/off arguments
      - none         : Clean no-op for laptops without controllable lighting
#>

Set-StrictMode -Version Latest

function ConvertTo-RgbUInt32 {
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

function Invoke-AcpiKeyboardBrightnessGet {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [object]$VendorOptions
    )

    $namespace = [string]$VendorOptions.acpi_method_namespace
    $className = [string]$VendorOptions.acpi_class_name
    $deviceId  = ConvertTo-RgbUInt32 -Value $VendorOptions.device_id_kbd_brightness

    $instance = Get-CimInstance -Namespace $namespace -ClassName $className -ErrorAction Stop | Select-Object -First 1
    if (-not $instance) {
        return $null
    }

    $result = Invoke-CimMethod -InputObject $instance -MethodName 'DSTS' -Arguments @{
        Device_ID = $deviceId
    } -ErrorAction Stop

    if ($null -ne $result -and $result.PSObject.Properties['device_status']) {
        # Lower byte holds brightness level (0-3) on ASUS ATK WMI; bit 16 (0x10000) is presence flag
        $raw = [uint32]$result.device_status
        return [int]($raw -band 0xFF)
    }
    return $null
}

function Invoke-AcpiKeyboardBrightnessSet {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [int]$Level,

        [Parameter(Mandatory = $true)]
        [object]$VendorOptions
    )

    $namespace = [string]$VendorOptions.acpi_method_namespace
    $className = [string]$VendorOptions.acpi_class_name
    $deviceId  = ConvertTo-RgbUInt32 -Value $VendorOptions.device_id_kbd_brightness
    $clamped   = [Math]::Max(0, [Math]::Min(3, $Level))

    $instance = Get-CimInstance -Namespace $namespace -ClassName $className -ErrorAction Stop | Select-Object -First 1
    if (-not $instance) {
        throw "ACPI/WMI class '$namespace\$className' is not available on this system."
    }

    $result = Invoke-CimMethod -InputObject $instance -MethodName 'DEVS' -Arguments @{
        Device_ID      = $deviceId
        Control_status = [uint32]$clamped
    } -ErrorAction Stop

    if ($null -ne $result -and $result.PSObject.Properties['result']) {
        $returnCode = [int64]$result.result
        if ($returnCode -ne 1) {
            throw "Keyboard lighting WMI call returned result=$returnCode (may differ by BIOS version)."
        }
    }

    return $clamped
}

function Invoke-CustomCliRgb {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [ValidateSet('PluggedIn', 'Battery')]
        [string]$Mode,

        [Parameter(Mandatory = $true)]
        [object]$VendorOptions
    )

    $cliPath = ([string]$VendorOptions.helper_cli_path).Trim()
    if ([string]::IsNullOrWhiteSpace($cliPath)) {
        throw "vendor_profile is 'custom_cli', but rgb.vendor_options.helper_cli_path is empty."
    }
    if (-not (Test-Path -Path $cliPath)) {
        throw "Configured RGB helper CLI not found: '$cliPath'."
    }

    $rawArgs = if ($Mode -eq 'PluggedIn') {
        [string]$VendorOptions.helper_cli_on_args
    }
    else {
        [string]$VendorOptions.helper_cli_off_args
    }

    $process = Start-Process -FilePath $cliPath -ArgumentList $rawArgs -NoNewWindow -Wait -PassThru -ErrorAction Stop
    if ($process.ExitCode -ne 0) {
        throw "RGB helper CLI exited with code $($process.ExitCode)."
    }

    return "Executed '$cliPath $rawArgs'."
}

function Set-RgbProfile {
    <#
    .SYNOPSIS
        Turns keyboard RGB/backlight off (Battery) or restores/enables it (PluggedIn).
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
    $rgbConfig = $Config.rgb

    if (-not $rgbConfig.enabled) {
        return [PSCustomObject]@{
            Module  = 'rgb'
            Status  = 'Skipped'
            Message = 'Keyboard RGB control is disabled in config.json.'
            Actions = @('RGB module skipped (rgb.enabled = false).')
        }
    }

    $vendorProfile = ([string]$Config.vendor_profile).Trim().ToLowerInvariant()
    $vendorOptions = $rgbConfig.vendor_options

    try {
        switch ($vendorProfile) {
            'none' {
                return [PSCustomObject]@{
                    Module  = 'rgb'
                    Status  = 'Skipped'
                    Message = "vendor_profile is 'none'; no keyboard lighting action taken."
                    Actions = @('No keyboard RGB adapter configured.')
                }
            }

            'asus_acpi_v1' {
                if ($Mode -eq 'PluggedIn') {
                    $targetLevel = [int]$rgbConfig.plugged_in_brightness
                    if (([string]$rgbConfig.plugged_in_mode).ToLowerInvariant() -eq 'restore' -and
                        $null -ne $State -and
                        $State.ContainsKey('previous_rgb_brightness')) {
                        $savedLevel = [int]$State['previous_rgb_brightness']
                        if ($savedLevel -gt 0) {
                            $targetLevel = $savedLevel
                        }
                    }
                }
                else {
                    $targetLevel = [int]$rgbConfig.battery_brightness
                    if (-not $DryRun -and $null -ne $State) {
                        try {
                            $currentLevel = Invoke-AcpiKeyboardBrightnessGet -VendorOptions $vendorOptions
                            if ($null -ne $currentLevel -and $currentLevel -gt 0) {
                                $State['previous_rgb_brightness'] = $currentLevel
                            }
                        }
                        catch {
                            # Reading DSTS is optional; some BIOS versions expose write-only backlight registers.
                        }
                    }
                }

                $targetLevel = [Math]::Max(0, [Math]::Min(3, $targetLevel))

                if ($DryRun) {
                    $actions += "[DRY-RUN] Would set keyboard backlight level to $targetLevel (profile: $vendorProfile, device_id: $($vendorOptions.device_id_kbd_brightness))."
                    return [PSCustomObject]@{
                        Module  = 'rgb'
                        Status  = 'DryRun'
                        Message = "Previewed keyboard lighting change for $Mode."
                        Actions = $actions
                    }
                }

                $applied = Invoke-AcpiKeyboardBrightnessSet -Level $targetLevel -VendorOptions $vendorOptions
                $actions += "Set keyboard backlight level to $applied via ACPI/WMI."
            }

            'custom_cli' {
                if ($DryRun) {
                    $argsText = if ($Mode -eq 'PluggedIn') { $vendorOptions.helper_cli_on_args } else { $vendorOptions.helper_cli_off_args }
                    $actions += "[DRY-RUN] Would run RGB helper CLI '$($vendorOptions.helper_cli_path) $argsText'."
                    return [PSCustomObject]@{
                        Module  = 'rgb'
                        Status  = 'DryRun'
                        Message = "Previewed custom CLI keyboard lighting change for $Mode."
                        Actions = $actions
                    }
                }

                $cliMsg = Invoke-CustomCliRgb -Mode $Mode -VendorOptions $vendorOptions
                $actions += $cliMsg
            }

            default {
                return [PSCustomObject]@{
                    Module  = 'rgb'
                    Status  = 'Warning'
                    Message = "Unknown vendor_profile '$vendorProfile' in rgb.ps1. Supported: asus_acpi_v1, custom_cli, none."
                    Actions = @('Skipped keyboard RGB update because vendor profile is unrecognized.')
                }
            }
        }

        return [PSCustomObject]@{
            Module  = 'rgb'
            Status  = 'Success'
            Message = "Keyboard RGB profile applied for $Mode."
            Actions = $actions
        }
    }
    catch {
        # Isolated failure: other modules still complete cleanly.
        return [PSCustomObject]@{
            Module  = 'rgb'
            Status  = 'Failed'
            Message = "RGB control failed (BIOS/WMI may differ on this model): $($_.Exception.Message)"
            Actions = $actions
        }
    }
}
