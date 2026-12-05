# AWD 350 Printer Configuration

This repository contains the configuration files for an AWD 350 printer running Kalico firmware with a BTT Manta M8P V2 mainboard and FYSETC H36 Combo toolhead board.

## Slicer Config
`slicer/` holds the OrcaSlicer printer profiles for the 0.4 and 0.6 nozzles (user presets inheriting Orca's Voron Trident 350 profiles). Their start G-code passes `CHAMBER=` to `PRINT_START` for the chamber heater.

## 🔧 **HARDWARE CONFIGURATION**

### **Mainboard:**
- **BTT Manta M8P V2** - Main control board
- **CAN Bus Interface:** `can0` for toolhead communication
- **CAN Bus UUID:** `289407b9eea8` (main board)

### **Mainboard Pin Assignments:**
- **X-Axis Steppers:** `PE6` (STEP), `PE5` (DIR), `PC14` (EN)
- **X1-Axis Steppers:** `PD4` (STEP), `PD3` (DIR), `PD6` (EN)
- **Y-Axis Steppers:** `PC7` (STEP), `PC8` (DIR), `PD2` (EN)
- **Y1-Axis Steppers:** `PE2` (STEP), `PE1` (DIR), `PE4` (EN)
- **Z-Axis Steppers:** `PB8` (STEP), `PB7` (DIR), `PE0` (EN)
- **Z1-Axis Steppers:** `PB4` (STEP), `PB3` (DIR), `PB6` (EN)
- **Z2-Axis Steppers:** `PG13` (STEP), `PG12` (DIR), `PG15` (EN)
- **Bed Heater:** `PA1` (SSR control)
- **Bed Thermistor:** `PB1` (ATC Semitec 104GT-2)
- **Chamber Heater:** `PA3` (HE2/SSR control)
- **Chamber Thermistor:** `PB0` (TH0/Air temperature)
- **Case Light:** `PA5` (HE3/PWM control)

### **Toolhead Board:**
- **FYSETC H36 Combo** - High-temperature capable toolhead board
- **CAN Bus UUID:** `2b59b330d003` (H36 board)

### **H36 Pin Assignments:**
- **Extruder:** `PB9` (STEP), `PB8` (DIR), `PB7` (EN), `PC14` (UART)
- **Heater:** `PA7` (Heat pin)
- **Temperature Sensors:** `PA6` (NTC), `PA3` (MAX31865 RTD)
- **Fans:** `PA5` (Hotend fan), `PB13` (Nozzle fan)
- **RGB LED:** `PB1` (IO.4/RGB1)
- **Filament Sensors:** `PA15` (Entry), `PC7` (Hotend)
- **X Endstop:** `PA8` (IO.2)
- **Cartographer V3:** Connected via CAN bus to H36 board

### **Additional Hardware:**
- **Chamber Heater:** `PA3` (HE2) with SSR control
- **Chamber Fan:** `PA6` (FAN5) - 4-pin fan
- **Chamber Thermistor:** `PB0` (TH0) - Air temperature monitoring
- **Case Light:** `PA5` (HE3) - PWM-controlled case lighting
## CAN setup (host)
`can0` comes from the Manta running as a USB-CAN bridge, so the interface disappears and comes back whenever the Manta resets (`FIRMWARE_RESTART`, a flash). `systemd-networkd` configures it every time it appears, per Klipper's CANBUS docs: `host/25-can.network` goes in `/etc/systemd/network/` (1M bitrate) and `host/10-can.rules` in `/etc/udev/rules.d/` (txqueuelen 1024). Enable `systemd-networkd`, disable `systemd-networkd-wait-online`. NetworkManager still runs Wi-Fi and leaves `can0` alone. This replaced the old `klipper-canbus.service`, which only raised `can0` once when Klipper started.

## Flashing MCUs
`config/.mcu_flash/flash_mcus.sh` builds Kalico from `~/klipper` with the Kconfig templates beside it (`h36.config`, `mantaM8.config`) and flashes both boards over `can0` with Katapult: the H36 first, then the Manta (the USB-CAN bridge). Boards already on the host's Kalico version are skipped. Run `FLASH_ALL_MCUS`, `FLASH_MAINBOARD` or `FLASH_TOOLHEAD` from the console, or `flash_mcus.sh --dry-run` over SSH. Output goes to `~/printer_data/logs/flash_mcus.log`. The Cartographer runs its own firmware and isn't covered.

One-time setup on the printer: `sudo systemctl link ~/printer_data/config/.mcu_flash/flash-mcus@.service`
