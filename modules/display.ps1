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
        Syncs powercfg VIDEONORMALLEVEL AC/DC indices on SCHEME_CURRENT and activates it.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [int]$AcPercent,

        [Parameter(Mandatory = $true)]
        [int]$DcPercent
    )

    $acClamped = [Math]::Max(0, [Math]::Min(100, $AcPercent))
    $dcClamped = [Math]::Max(0, [Math]::Min(100, $DcPercent))

    $acOut = & powercfg /setacvalueindex SCHEME_CURRENT $script:SubgroupVideoGuid $script:SettingVideoNormalGuid $acClamped 2>&1
    $acCode = $LASTEXITCODE
    $dcOut = & powercfg /setdcvalueindex SCHEME_CURRENT $script:SubgroupVideoGuid $script:SettingVideoNormalGuid $dcClamped 2>&1
    $dcCode = $LASTEXITCODE
    $applyOut = & powercfg /setactive SCHEME_CURRENT 2>&1
    $applyCode = $LASTEXITCODE

    if ($acCode -ne 0 -or $dcCode -ne 0 -or $applyCode -ne 0) {
        $errText = (@($acOut, $dcOut, $applyOut) | ForEach-Object { [string]$_ }) -join ' '
        throw "powercfg failed while syncing VIDEONORMALLEVEL: $($errText.Trim())"
    }

    return [PSCustomObject]@{
        AcPercent = $acClamped
        DcPercent = $dcClamped
    }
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
            $acBrightness = [Math]::Max(0, [Math]::Min(100, $targetBrightness))
            $dcBrightness = [Math]::Max(0, [Math]::Min(100, [int]$displayConfig.battery_brightness))
        }
        else {
            $targetBrightness = [int]$displayConfig.battery_brightness
            if (-not $DryRun -and $null -ne $State -and $null -ne $currentBrightness) {
                if ($currentBrightness -gt $targetBrightness) {
                    $State['previous_brightness'] = $currentBrightness
                }
            }
            $acBrightness = [Math]::Max(0, [Math]::Min(100, [int]$displayConfig.plugged_in_brightness))
            $dcBrightness = [Math]::Max(0, [Math]::Min(100, $targetBrightness))
        }

        $targetBrightness = [Math]::Max(0, [Math]::Min(100, $targetBrightness))

        if ($DryRun) {
            $currentLabel = if ($null -ne $currentBrightness) { "${currentBrightness}%" } else { 'unknown' }
            $actions += "[DRY-RUN] Would set VIDEONORMALLEVEL on SCHEME_CURRENT: AC=${acBrightness}%, DC=${dcBrightness}% and run powercfg /setactive SCHEME_CURRENT."
            $actions += '[DRY-RUN] Would wait 500ms before applying WmiSetBrightness.'
            $actions += "[DRY-RUN] Would set screen brightness from $currentLabel to ${targetBrightness}%."
        }
        else {
            # 1. Sync powercfg VIDEONORMALLEVEL AC/DC indices and activate SCHEME_CURRENT first
            try {
                $synced = Set-PowerPlanBrightness -AcPercent $acBrightness -DcPercent $dcBrightness
                $actions += "Synced powercfg VIDEONORMALLEVEL (AC=$($synced.AcPercent)%, DC=$($synced.DcPercent)%) and activated SCHEME_CURRENT."
            }
            catch {
                $warnings += "powercfg brightness sync warning: $($_.Exception.Message)"
            }

            # 2. Brief settle delay after powercfg /setactive before calling WmiSetBrightness last
            Start-Sleep -Milliseconds 500
            $applied = Set-ScreenBrightness -Percent $targetBrightness
            $actions += "Set screen brightness to ${applied}%."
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
