## Inverter monitoring

* depends on the [local collector](../monitoring/local-collector.md) and sends the measurements to it
* [protocol docs](./protocol.md)
* starts at boot
* a systemd unit that gets restarted 15 minutes after exit (failure or success)
* all incoming communication needs to check the CRC and discard the message on failure
* every failure exits the unit, systemd will restart it

### Querying the inverter

* send each commands one-by-one without pause, waiting for the answers before sending the next one
* timeout is 2 seconds per command
* mark the read as invalid if any of these happen:
    * (if this command is sent) `QPGS0` serial number is all zeroes
        * why? during reboot some data is invalid or zeroed out. Apparently the serial is the last one to come back correct so it guards everything after it
    * (if this command is sent) `QPIGS` is all zeroes
    * any of the responses are NAK or CRC failure
    * any of the requests timeout
    * any of the requests produce an unparseable answer
* if a measurement is invalid:
    * if none of the requests produced a valid response => error
    * otherwise => count the invalid tries, skip publishing, continue with the next cycle

### Locking the USB

* after open(), use flock()
* if it is locked already => skip the device on discovery

### Finding the USB device

* it reads all devices in /dev/ttyUSB
* evaluates the available USBs in random order
    * start with a device that it last connected to (written in a file)
    * this uses the /dev/serial/by-path/ path for identification
* for each device:
    * listens to it for 10 seconds => if there is data coming without asking then it's the BMS => skip
    * sets the serial parameters
    * writes `QID` command and listens for a response => if valid response then found the USB
* if no suitable USB found => exits and let systemd restart it

### Static data

* first thing after finding the USB is to read the static data
* queries `QPGS0`, `QID`, `QVFW`, `QVFW3`, `QMN`, `QGMN`, in this order
* refresh these data once every hour

### Continuous monitoring

* collects every minute
* queries `QPGS0`, `QMOD`, `QPIGS`, `QPIGS2`, `QPIWS`, `Q1`, in this order

### Weak-light probing

* temporary, to find out if the static data is always correct after `QPGS0` is ready
* active when the total PV power in the last valid measurement is below 50 W, or there is no valid measurement yet
* runs between the normal measurements:
    * sends `QPGS0`, `QID`, `QVFW`, `QVFW3`, `QMN` and `QGMN`, in a new random order each round, without a pause
    * stops 3 seconds before the next normal measurement
    * a NAK, a timeout or a bad frame does not stop it
* keeps the responses in memory, and writes them to the log as a single line (one journal entry), then clears them:
    * right before each normal measurement
    * before exiting because of an error
* the line has every response with its sent and received times, including NAKs, timeouts and bad frames
* the probes don't affect the published measurements or their link counters

### Measurements

* the metrics are in the `inverter` namespace, so each measurement is `inverter.<name>` and sub measurements are `inverter.<name>.<sub>`
* values are emitted as scaled numbers in natural units, not as the raw ASCII fields (`54.20` => `54.2` volts, field 18's 10 mV steps => volts); version fields stay opaque strings

* resource attributes:
    * service.name: "inverter-monitoring"
    * host.name / boot_id
    * inverter.serial_number: `QID`
    * inverter.model: `QMN`
    * inverter.model_code: `QGMN`
    * inverter.firmware: `QVFW`
    * inverter.firmware_panel: `QVFW3`
    * inverter.device: the /dev/serial/by-path/ path
* scope attributes:
    * name: "inverter-monitoring"
    * version: crate version

#### status

* one record per poll cycle

* body:
    * mode_code, mode
    * grid_voltage_volts, grid_frequency_hz
    * output_voltage_volts, output_frequency_hz, output_apparent_power_va,
        output_active_power_watts, output_load_percent
    * battery_voltage_volts, battery_capacity_percent, battery_charging_current_amps,
        battery_discharge_current_amps, battery_voltage_from_scc1_volts,
        battery_voltage_offset_fans_on_volts
    * pv1_current_amps, pv1_voltage_volts, pv1_charging_power_watts
    * pv2_current_amps, pv2_voltage_volts, pv2_charging_power_watts
    * bus_voltage_volts, eeprom_version
    * load_on, charging, charging_scc, charging_ac, float_charge, switch_on,
        configuration_changed, scc_firmware_updated, add_sbu_priority_version,
        battery_voltage_to_steady_while_charging
    * scc_temperature_celsius, inverter_temperature_celsius, inverter_battery_temperature_celsius,
        transformer_temperature_celsius, fan_speed_percent, charge_stage_code, charge_stage: from `Q1`
    * warnings_raw, warnings_asserted_count, inverter_fault
    * link_connected_seconds, link_discarded_frames, link_unsupported_commands, link_invalid_measurements

#### status.flag

one per asserted `QPIWS` bit, emitted only when the bit is set — normally zero records

* attributes:
    * bit: `aN`
    * flag: the normative name from the protocol doc
* body:
    * asserted: true

