<#
.SYNOPSIS
    Display refresh rate and brightness adapter module for laptop-power-switcher.

.DESCRIPTION
    Changes display refresh rate (e.g., 144Hz <-> 60Hz) via Win32 user32.dll
    (EnumDisplaySettingsW / ChangeDisplaySettingsExW) and adjusts internal panel
    brightness via WMI (WmiMonitorBrightness / WmiMonitorBrightnessMethods).
    Compatible with Windows PowerShell 5.1 and PowerShell 7+.
#>

Set-StrictMode -Version Latest

# Standard Windows powercfg GUIDs for display brightness
$script:SubgroupVideoGuid      = '7516b95f-f776-4464-8c53-06167f40cc99'
$script:SettingVideoNormalGuid = 'aded5e82-b909-4619-9949-f5d71dac0bcb'

function Initialize-DisplayNativeApi {
    <#
    .SYNOPSIS
        Compiles the minimal Win32 P/Invoke wrapper once per PowerShell session.
    #>
    [CmdletBinding()]
    param()

    if ('LaptopPowerSwitcher.DisplayNative' -as [type]) {
        return
    }

    $source = @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;

namespace LaptopPowerSwitcher
{
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct DEVMODEW
    {
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)]
        public string dmDeviceName;
        public short dmSpecVersion;
        public short dmDriverVersion;
        public short dmSize;
        public short dmDriverExtra;
        public int dmFields;
        public int dmPositionX;
        public int dmPositionY;
        public int dmDisplayOrientation;
        public int dmDisplayFixedOutput;
        public short dmColor;
        public short dmDuplex;
        public short dmYResolution;
        public short dmTTOption;
        public short dmCollate;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)]
        public string dmFormName;
        public short dmLogPixels;
        public int dmBitsPerPel;
        public int dmPelsWidth;
        public int dmPelsHeight;
        public int dmDisplayFlags;
        public int dmDisplayFrequency;
        public int dmICMMethod;
        public int dmICMIntent;
        public int dmMediaType;
        public int dmDitherType;
        public int dmReserved1;
        public int dmReserved2;
        public int dmPanningWidth;
        public int dmPanningHeight;
    }

    public static class DisplayNative
    {
        private const int ENUM_CURRENT_SETTINGS = -1;
        private const int DM_DISPLAYFREQUENCY = 0x00400000;
        private const int CDS_UPDATEREGISTRY = 0x00000001;
        private const int CDS_TEST = 0x00000002;
        private const int DISP_CHANGE_SUCCESSFUL = 0;

        [DllImport("user32.dll", CharSet = CharSet.Unicode)]
        private static extern bool EnumDisplaySettingsW(
            string lpszDeviceName,
            int iModeNum,
            ref DEVMODEW lpDevMode
        );

        [DllImport("user32.dll", CharSet = CharSet.Unicode)]
        private static extern int ChangeDisplaySettingsExW(
            string lpszDeviceName,
            ref DEVMODEW lpDevMode,
            IntPtr hwnd,
            int dwFlags,
            IntPtr lParam
        );

        private static string NormalizeDeviceName(string deviceName)
        {
            return string.IsNullOrWhiteSpace(deviceName) ? null : deviceName.Trim();
        }

        public static int GetStructSize()
        {
            return Marshal.SizeOf(typeof(DEVMODEW));
        }

        public static DEVMODEW GetCurrentMode(string deviceName)
        {
            DEVMODEW mode = new DEVMODEW();
            mode.dmSize = (short)Marshal.SizeOf(typeof(DEVMODEW));
            string target = NormalizeDeviceName(deviceName);

            if (!EnumDisplaySettingsW(target, ENUM_CURRENT_SETTINGS, ref mode))
            {
                throw new InvalidOperationException("EnumDisplaySettingsW failed to read current display mode.");
            }
            return mode;
        }

        public static int[] GetSupportedRefreshRates(string deviceName, int width, int height, int bitsPerPel)
        {
            List<int> rates = new List<int>();
            string target = NormalizeDeviceName(deviceName);
            int index = 0;

            while (true)
            {
                DEVMODEW candidate = new DEVMODEW();
                candidate.dmSize = (short)Marshal.SizeOf(typeof(DEVMODEW));
                if (!EnumDisplaySettingsW(target, index, ref candidate))
                {
                    break;
                }

                if (candidate.dmPelsWidth == width &&
                    candidate.dmPelsHeight == height &&
                    candidate.dmBitsPerPel == bitsPerPel &&
                    candidate.dmDisplayFrequency > 0 &&
                    !rates.Contains(candidate.dmDisplayFrequency))
                {
                    rates.Add(candidate.dmDisplayFrequency);
                }

                index++;
            }

            rates.Sort();
            return rates.ToArray();
        }

        public static int SetRefreshRate(string deviceName, int targetHz)
        {
            DEVMODEW mode = GetCurrentMode(deviceName);
            if (mode.dmDisplayFrequency == targetHz)
            {
                return DISP_CHANGE_SUCCESSFUL;
            }

            string target = NormalizeDeviceName(deviceName);
            mode.dmDisplayFrequency = targetHz;
            mode.dmFields = DM_DISPLAYFREQUENCY;

            // Validate the mode change first before applying it
            int testResult = ChangeDisplaySettingsExW(target, ref mode, IntPtr.Zero, CDS_TEST, IntPtr.Zero);
            if (testResult != DISP_CHANGE_SUCCESSFUL)
            {
                return testResult;
            }

            return ChangeDisplaySettingsExW(target, ref mode, IntPtr.Zero, CDS_UPDATEREGISTRY, IntPtr.Zero);
        }
    }
}
'@

    Add-Type -TypeDefinition $source -Language CSharp -ErrorAction Stop
}

function Get-CurrentDisplayRefreshRate {
    <#
    .SYNOPSIS
        Returns current resolution, bit depth, refresh rate, and supported rates.
    #>
    [CmdletBinding()]
    param(
        [Parameter()]
        [string]$DeviceName = ''
    )

    Initialize-DisplayNativeApi
    $mode = [LaptopPowerSwitcher.DisplayNative]::GetCurrentMode($DeviceName)
    $rates = [LaptopPowerSwitcher.DisplayNative]::GetSupportedRefreshRates(
        $DeviceName,
        $mode.dmPelsWidth,
        $mode.dmPelsHeight,
        $mode.dmBitsPerPel
    )

    return [PSCustomObject]@{
        Width          = $mode.dmPelsWidth
        Height         = $mode.dmPelsHeight
        BitsPerPel     = $mode.dmBitsPerPel
        RefreshRateHz  = $mode.dmDisplayFrequency
        SupportedRates = $rates
    }
}

function Get-CurrentScreenBrightness {
    <#
    .SYNOPSIS
        Reads the internal display brightness percentage (0-100) via WMI.
    #>
    [CmdletBinding()]
    param()

    $monitor = Get-CimInstance -Namespace 'root/wmi' -ClassName 'WmiMonitorBrightness' -ErrorAction Stop |
        Select-Object -First 1

    if (-not $monitor) {
        return $null
    }

    return [int]$monitor.CurrentBrightness
}

function Set-ScreenBrightness {
    <#
    .SYNOPSIS
        Sets the internal display brightness percentage (0-100) via WMI.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [int]$Percent
    )

    $clamped = [Math]::Max(0, [Math]::Min(100, $Percent))
    $methodObj = Get-CimInstance -Namespace 'root/wmi' -ClassName 'WmiMonitorBrightnessMethods' -ErrorAction Stop |
        Select-Object -First 1

    if (-not $methodObj) {
        throw 'No WmiMonitorBrightnessMethods instance found (external monitors cannot be dimmed via WMI).'
    }

    $null = Invoke-CimMethod -InputObject $methodObj -MethodName 'WmiSetBrightness' -Arguments @{
        Timeout    = [uint32]1
        Brightness = [byte]$clamped
    } -ErrorAction Stop

    return $clamped
}

function Set-PowerPlanBrightness {
    <#
    .SYNOPSIS
        Syncs the active mode's powercfg VIDEONORMALLEVEL index on SCHEME_CURRENT
        (AC only for PluggedIn, DC only for Battery) without re-activating the scheme.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [ValidateSet('PluggedIn', 'Battery')]
        [string]$Mode,

        [Parameter(Mandatory = $true)]
        [int]$Percent
    )

    $clamped = [Math]::Max(0, [Math]::Min(100, $Percent))
    if ($Mode -eq 'PluggedIn') {
        $subCmd = '/setacvalueindex'
        $channel = 'AC'
    }
    else {
        $subCmd = '/setdcvalueindex'
        $channel = 'DC'
    }

    $out = & powercfg $subCmd SCHEME_CURRENT $script:SubgroupVideoGuid $script:SettingVideoNormalGuid $clamped 2>&1
    if ($LASTEXITCODE -ne 0) {
        $errText = (@($out) | ForEach-Object { [string]$_ }) -join ' '
        throw "powercfg $subCmd failed while syncing VIDEONORMALLEVEL: $($errText.Trim())"
    }

    return [PSCustomObject]@{
        Channel = $channel
        Percent = $clamped
    }
}

function Get-LivePowerLineStatus {
    <#
    .SYNOPSIS
        Re-reads live AC/battery state to detect stale mode switches during
        rapid unplug/re-plug transitions. Returns 'Online', 'Offline', or 'Unknown'.
    #>
    [CmdletBinding()]
    param()

    try {
        Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
        $lineStatus = [System.Windows.Forms.SystemInformation]::PowerStatus.PowerLineStatus
        if ($lineStatus -eq [System.Windows.Forms.PowerLineStatus]::Online) {
            return 'Online'
        }
        if ($lineStatus -eq [System.Windows.Forms.PowerLineStatus]::Offline) {
            return 'Offline'
        }
    }
    catch {
        # Fall through to Win32_Battery check
    }

    try {
        $winBattery = Get-CimInstance -ClassName 'Win32_Battery' -ErrorAction Stop | Select-Object -First 1
        if ($winBattery -and $winBattery.PSObject.Properties['BatteryStatus'] -and $null -ne $winBattery.BatteryStatus) {
            $code = [int]$winBattery.BatteryStatus
            if ($code -eq 2 -or $code -ge 6) {
                return 'Online'
            }
            return 'Offline'
        }
    }
    catch {
        # Return Unknown if neither source is available
    }

    return 'Unknown'
}

function Set-DisplayProfile {
    <#
    .SYNOPSIS
        Switches display refresh rate and screen brightness for the target mode.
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
    $displayConfig = $Config.display
    $deviceName = [string]$displayConfig.display_device_name

    # --- Step 1: Refresh Rate ---
    try {
        $displayInfo = Get-CurrentDisplayRefreshRate -DeviceName $deviceName
        $currentHz = [int]$displayInfo.RefreshRateHz
        $supportedRates = @($displayInfo.SupportedRates)

        if ($Mode -eq 'PluggedIn') {
            $targetHz = [int]$displayConfig.plugged_in_refresh_hz
            if ($displayConfig.restore_previous_refresh_rate -and $null -ne $State -and $State.ContainsKey('previous_refresh_hz')) {
                $targetHz = [int]$State['previous_refresh_hz']
            }
        }
        else {
            $targetHz = [int]$displayConfig.battery_refresh_hz
            if (-not $DryRun -and $null -ne $State) {
                $State['previous_refresh_hz'] = $currentHz
            }
        }

        if ($currentHz -eq $targetHz) {
            $actions += "Refresh rate already at ${targetHz}Hz."
        }
        elseif ($supportedRates.Count -gt 0 -and -not ($supportedRates -contains $targetHz)) {
            $rateList = ($supportedRates -join ', ')
            $warnings += "Target refresh rate ${targetHz}Hz is not supported at $($displayInfo.Width)x$($displayInfo.Height). Supported: $rateList Hz."
        }
        elseif ($DryRun) {
            $actions += "[DRY-RUN] Would change refresh rate from ${currentHz}Hz to ${targetHz}Hz."
        }
        else {
            $resultCode = [LaptopPowerSwitcher.DisplayNative]::SetRefreshRate($deviceName, $targetHz)
            if ($resultCode -eq 0) {
                $actions += "Changed refresh rate from ${currentHz}Hz to ${targetHz}Hz."
            }
            else {
                $warnings += "ChangeDisplaySettingsExW returned error code $resultCode when setting ${targetHz}Hz."
            }
        }
    }
    catch {
        $warnings += "Refresh rate step failed: $($_.Exception.Message)"
    }

    # --- Step 2: Brightness ---
    try {
        $livePowerStatus = Get-LivePowerLineStatus
        $staleWarning = $null
        if ($Mode -eq 'Battery' -and $livePowerStatus -eq 'Online') {
            $staleWarning = 'Skipped Battery brightness: AC power is already Online.'
        }
        elseif ($Mode -eq 'PluggedIn' -and $livePowerStatus -eq 'Offline') {
            $staleWarning = 'Skipped PluggedIn brightness: power is already Offline (Battery).'
        }

        if ($staleWarning) {
            $warnings += $staleWarning
            $actions += $staleWarning
        }
        else {
            $currentBrightness = $null
            try {
                $currentBrightness = Get-CurrentScreenBrightness
            }
            catch {
                $warnings += "Could not read current brightness via WMI: $($_.Exception.Message)"
            }

            if ($Mode -eq 'PluggedIn') {
                $targetBrightness = [int]$displayConfig.plugged_in_brightness
                if ($displayConfig.restore_previous_brightness -and $null -ne $State -and $State.ContainsKey('previous_brightness')) {
                    $savedBrightness = [int]$State['previous_brightness']
                    if ($savedBrightness -gt [int]$displayConfig.battery_brightness) {
                        $targetBrightness = $savedBrightness
                    }
                }
            }
            else {
                $targetBrightness = [int]$displayConfig.battery_brightness
                if (-not $DryRun -and $null -ne $State -and $null -ne $currentBrightness) {
                    if ($currentBrightness -gt $targetBrightness) {
                        $State['previous_brightness'] = $currentBrightness
                    }
                }
            }

            $targetBrightness = [Math]::Max(0, [Math]::Min(100, $targetBrightness))
            $indexLabel = if ($Mode -eq 'PluggedIn') { 'AC' } else { 'DC' }

            if ($DryRun) {
                $currentLabel = if ($null -ne $currentBrightness) { "${currentBrightness}%" } else { 'unknown' }
                $actions += "[DRY-RUN] Would set VIDEONORMALLEVEL $indexLabel index on SCHEME_CURRENT to ${targetBrightness}%."
                $actions += "[DRY-RUN] Would set screen brightness from $currentLabel to ${targetBrightness}%."
            }
            else {
                # 1. Sync only the matching powercfg VIDEONORMALLEVEL index (AC for PluggedIn, DC for Battery)
                try {
                    $synced = Set-PowerPlanBrightness -Mode $Mode -Percent $targetBrightness
                    $actions += "Synced powercfg VIDEONORMALLEVEL $($synced.Channel)=$($synced.Percent)%."
                }
                catch {
                    $warnings += "powercfg brightness sync warning: $($_.Exception.Message)"
                }

                # 2. Apply WmiSetBrightness immediately (no setactive, no sleep)
                $applied = Set-ScreenBrightness -Percent $targetBrightness
                $actions += "Set screen brightness to ${applied}%."
            }
        }
    }
    catch {
        $warnings += "Brightness step failed: $($_.Exception.Message)"
    }

    if ($DryRun) {
        $status = if ($warnings.Count -gt 0) { 'Warning' } else { 'DryRun' }
        $msg = if ($warnings.Count -gt 0) {
            "Previewed display changes for $Mode with notes: $($warnings -join ' | ')"
        }
        else {
            "Previewed display refresh rate and brightness changes for $Mode."
        }
        return [PSCustomObject]@{
            Module  = 'display'
            Status  = $status
            Message = $msg
            Actions = $actions
        }
    }

    if ($warnings.Count -gt 0 -and $actions.Count -eq 0) {
        return [PSCustomObject]@{
            Module  = 'display'
            Status  = 'Failed'
            Message = ($warnings -join ' | ')
            Actions = $actions
        }
    }

    if ($warnings.Count -gt 0) {
        return [PSCustomObject]@{
            Module  = 'display'
            Status  = 'Warning'
            Message = ($warnings -join ' | ')
            Actions = $actions
        }
    }

    return [PSCustomObject]@{
        Module  = 'display'
        Status  = 'Success'
        Message = "Display profile applied for $Mode."
        Actions = $actions
    }
}
