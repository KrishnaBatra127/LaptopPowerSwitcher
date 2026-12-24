# laptop-power-switcher

A **zero-idle-drain, event-driven** Windows 11 power profile switcher written in pure PowerShell (5.1 & 7+). Instead of running a heavy background daemon, it executes **only** when Windows fires **Kernel-Power Event ID 105** (AC charger plugged in or unplugged) via Task Scheduler.

Currently tuned for the **ASUS TUF F15** (Intel i7-11800H, 16 GB RAM, RTX 3050 Ti 4 GB, Windows 11), with strictly **vendor-neutral naming and modular adapters** so future `v2` profiles can easily support other gaming laptop brands.

---

## Features

- **Zero idle overhead** — no tray app, no polling loop, no background service. Runs for ~2 seconds only when the charger state changes.
- **Two automatic modes:**
  - **Plugged-In Mode (Max Performance):** Switches to High Performance / Turbo plan, re-enables CPU Turbo Boost (`PERFBOOSTMODE = 2`), re-enables the dedicated GPU, sets display refresh rate back to **144Hz**, and restores screen brightness & keyboard RGB lighting.
  - **Battery / Presentation Mode (Ultra-Low Power):** Switches to Power Saver / Silent plan, disables CPU Turbo Boost (`PERFBOOSTMODE = 0`) so fans stay quiet, performs a **safe GPU handoff** (verifies iGPU health first, shifts configured graphics preferences to iGPU, then disables/power-gates dGPU), drops refresh rate to **60Hz**, dims screen brightness to minimum (configurable, e.g., `10%`), and turns off keyboard RGB lighting.
- **Fail-safe iGPU verification** — refuses to disable the dedicated GPU if the integrated GPU cannot be confirmed present, enabled, error-free, and using a real hardware driver (prevents black screens).
- **Fault-isolated modules** — if one module fails (for example, a BIOS-specific RGB WMI key), all remaining steps still finish and the error is logged.
- **Dry-run preview (`-DryRun`)** — preview every planned change safely before touching hardware states.
- **No process killing** — never closes or terminates your open apps.
- **Built-in CSV telemetry** — logs mode switches and live battery discharge rate (mW) to `logs/switch_history.csv` for before/after benchmarking.

---

## Repository Structure

```text
laptop-power-switcher/
├── config.json          # Editable settings (vendor_profile, GPU IDs, brightness, Hz, RGB)
├── switch.ps1           # Main entry point (-Mode Auto|PluggedIn|Battery, -DryRun)
├── modules/
│   ├── power.ps1        # Power plan & CPU Turbo Boost toggling via powercfg
│   ├── display.ps1      # Refresh rate (user32.dll) & WMI brightness control
│   ├── gpu.ps1          # Fail-safe iGPU check, DirectX prefs, & dGPU ACPI/PnP control
│   └── rgb.ps1          # Vendor-abstracted keyboard RGB/backlight adapter
├── setup.ps1            # Auto-detects GPUs, registers Event ID 105 task & recovery shortcut
├── uninstall.ps1        # Removes the scheduled task, shortcut, and restores defaults
├── logs/                # Runtime CSV benchmarks, text log, and state.json (gitignored)
├── LICENSE              # MIT License
└── README.md
```

---

## Requirements

- Windows 11 (or Windows 10)
- Windows PowerShell **5.1** (pre-installed) or PowerShell **7+**
- Administrator rights for `setup.ps1`, `uninstall.ps1`, and live GPU/ACPI switching
- A hybrid-graphics laptop (integrated GPU + dedicated GPU)

---

## Quick Start

### 1. Preview Setup Safely (`-DryRun`)

Open PowerShell in this folder and preview what `setup.ps1` detects (does **not** modify your system):

```powershell
.\setup.ps1 -DryRun
```

Also preview both switching modes:

```powershell
.\switch.ps1 -Mode Battery -DryRun
.\switch.ps1 -Mode PluggedIn -DryRun
```

### 2. Install (One-Click)

Open **PowerShell as Administrator** inside this folder and run:

```powershell
Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass
.\setup.ps1
```

What `setup.ps1` does automatically:
1. Detects both your integrated GPU (`igpu_instance_id`) and dedicated GPU (`dgpu_instance_id`) and writes them into `config.json`.
2. Checks available Windows power plans and verifies whether vendor ACPI/WMI Eco Mode is available (otherwise notes that PnP fallback will be used).
3. Registers the Task Scheduler task `LaptopPowerSwitcher` triggered by `Microsoft-Windows-Kernel-Power` **Event ID 105**.
4. Creates a **`Restore Laptop Power (Plugged-In)`** shortcut on your Desktop (configured to run as Administrator).

### 3. Verify Automatic Switching

Unplug your charger, wait ~3–5 seconds, then plug it back in. Check:
- Display refresh rate changes (Settings → System → Display → Advanced display)
- `logs\switch_history.csv` and `logs\switch.log` for recorded results and mW discharge rate

---

## Safety Notes

- **Fail-safe iGPU check (`modules/gpu.ps1`):** Before disabling the dGPU, the script confirms the iGPU exists, has `Status = OK`, reports PnP problem code `0`, is not the same `InstanceId` as the dGPU, and is not running on `Microsoft Basic Display Adapter`. If any check fails, the dGPU disable step is **aborted**.
- **Recovery shortcut:** If anything ever looks stuck, double-click **`Restore Laptop Power (Plugged-In)`** on your Desktop to restore dGPU, Turbo Boost, 144Hz, brightness, and RGB.
- **No app termination:** This tool intentionally does *not* kill background apps. If an app or external monitor is actively holding the dGPU awake, ACPI/WMI Eco Mode may decline to switch (logged cleanly as a warning or falling back based on `gpu.method`).
- **Task Scheduler `InteractiveToken`:** The task runs with `InteractiveToken` + `HighestAvailable` so display refresh rate (`ChangeDisplaySettingsExW`) and `HKCU` DirectX graphics preferences execute inside your active desktop session without UAC prompts.
- **Preventing Windows from cleaning up a disabled dGPU (ASUS Eco Mode tip):** If you leave a dGPU powered off via ACPI Eco Mode for ~15+ days, Windows may occasionally garbage-collect its PnP device node. As an optional safeguard on affected laptops, you can run once in an elevated PowerShell:
  ```powershell
  Set-ItemProperty -Path "HKLM:\SYSTEM\CurrentControlSet\Control\PnP" -Name "DisableDeviceCleanup" -Value 1
  ```
- **Windows 11 Modern Standby:** Many newer gaming laptops expose only `Balanced` in `powercfg /list`. Even when `High Performance` or `Power Saver` is hidden, `PERFBOOSTMODE` (`0` = disabled, `2` = aggressive) still applies directly to the active scheme.

---

## Configuration (`config.json`)

Key settings you may want to customize:

| Section / Key | Default | Description |
| :--- | :--- | :--- |
| `vendor_profile` | `"asus_acpi_v1"` | Adapter profile used by `gpu.ps1` and `rgb.ps1` (`asus_acpi_v1`, `custom_cli`, `none`). |
| `hardware.igpu_instance_id` | *(auto)* | Populated automatically by `setup.ps1`. |
| `hardware.dgpu_instance_id` | *(auto)* | Populated automatically by `setup.ps1`. |
| `power.plugged_in_turbo_mode` | `2` | `PERFBOOSTMODE` when plugged in (`2` = Aggressive, `1` = Enabled). |
| `power.battery_turbo_mode` | `0` | `PERFBOOSTMODE` on battery (`0` = Disabled for quiet fans & low draw). |
| `display.plugged_in_refresh_hz` | `144` | Target refresh rate on AC power. |
| `display.battery_refresh_hz` | `60` | Target refresh rate on battery. |
| `display.battery_brightness` | `10` | Minimum brightness % on battery (`0`–`100`). |
| `display.restore_previous_brightness` | `true` | Restores your pre-unplug brightness when plugging back in. |
| `gpu.method` | `"auto"` | `"auto"` (try ACPI/WMI Eco Mode, fall back to PnP), `"acpi"`, or `"pnp"`. |
| `gpu.require_igpu_healthy` | `true` | **Keep `true`.** Aborts disabling dGPU if iGPU check fails. |
| `gpu.graphics_preference_apps` | `[]` | Optional list of `.exe` paths switched to `GpuPreference=1` (iGPU) on battery and restored on AC. |
| `rgb.plugged_in_mode` | `"restore"` | `"restore"` previous backlight level or force `rgb.plugged_in_brightness`. |
| `rgb.battery_brightness` | `0` | Keyboard backlight level on battery (`0` = off, `1`–`3` = brightness). |

---

## Before / After Battery Drain Benchmark Template

Measure idle/light-presentation discharge rate (`DischargeRate_mW`) from `logs/switch_history.csv` (or HWiNFO64 / BatteryInfoView) after letting the laptop settle for 2–3 minutes on battery.

| Metric | Baseline (Before) | Ultra-Low Power (After) | Improvement |
| :--- | :---: | :---: | :---: |
| CPU Turbo Boost (`PERFBOOSTMODE`) | Enabled (2) | Disabled (0) | — |
| Dedicated GPU State | Active / Idle | Powered Off (Eco / Disabled) | — |
| Display Refresh Rate | 144 Hz | 60 Hz | — |
| Screen Brightness | ___ % | 10 % | — |
| Keyboard RGB | On (Level ___) | Off (0) | — |
| **Avg Discharge Rate (mW)** | **_____ mW** | **_____ mW** | **___ %** |
| **Avg Discharge Rate (W)** | **__._ W** | **__._ W** | **___ %** |
| **Est. Battery Runtime (hrs)** | **__._ h** | **__._ h** | **+__._ h** |

> Tip: Estimate runtime on a healthy battery with `RemainingCapacity_mWh ÷ DischargeRate_mW`.

---

## Extending for v2 (Other Gaming Laptops)

All scripts, config keys, and variables are intentionally vendor-neutral. To add another laptop brand in `v2`:

1. **Keyboard RGB (`modules/rgb.ps1`):**
   - For CLI-controlled laptops right now, set `"vendor_profile": "custom_cli"` and fill in `rgb.vendor_options.helper_cli_path`, `helper_cli_on_args`, and `helper_cli_off_args`.
   - For native WMI/ACPI support, add a new `switch ($vendorProfile)` branch and helper functions in `modules/rgb.ps1` — no changes required in `switch.ps1`.
2. **Dedicated GPU Power Control (`modules/gpu.ps1`):**
   - Generic PnP fallback (`"gpu.method": "pnp"`) already works on most Windows laptops.
   - To add a brand-specific Eco Mode / MUX call, add a profile check and ACPI/WMI helper inside `modules/gpu.ps1`.

---

## Troubleshooting

- **GPU wasn't detected during `setup.ps1`:** If your laptop is currently in Eco Mode, switch back to Standard Mode (so the dGPU is visible on the PCIe bus) and re-run `setup.ps1`.
- **ACPI/WMI Eco Mode returned `result=0`:** An application, overlay, or external monitor connected to the dGPU port may be keeping it awake. With `"gpu.method": "auto"`, the script logs the warning and falls back to `Disable-PnpDevice`.
- **RGB toggle failed after a BIOS update:** Check `logs\switch.log`. Other modules still complete normally. You can set `"rgb.enabled": false` or switch `vendor_profile` to `"custom_cli"`.
- **Refresh rate unchanged:** Verify the target Hz is listed as supported for your current resolution (the script logs supported rates if unavailable). Ensure Task Scheduler ran with `InteractiveToken` (not `SYSTEM`).
- **Task did not trigger on unplug:** Open Task Scheduler → find `LaptopPowerSwitcher` → check **History** and ensure **Conditions → Start the task only if the computer is on AC power** is **unchecked** (handled automatically by `setup.ps1`).

---

## Uninstall

Open **PowerShell as Administrator** inside this folder:

```powershell
.\uninstall.ps1
```

Options:
- `.\uninstall.ps1 -DryRun` — preview removal without changing anything.
- `.\uninstall.ps1 -SkipRestore` — remove task & shortcut without running Plugged-In restore.
- `.\uninstall.ps1 -RemoveLogs` — also delete generated CSV logs, text logs, and `state.json`.

---

## License

Released under the [MIT License](LICENSE).
