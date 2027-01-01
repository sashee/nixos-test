//! Readings -> the records the receiver stores. Pure.
//!
//! One `inverter.status` record per poll cycle, plus one `inverter.status.flag` per asserted
//! warning bit. That shape is a storage decision as much as a modelling one: at a one-minute
//! cadence and a receiver with no retention, every extra record per cycle is another half a
//! million permanent rows a year on an SD card. Fields are cheap, records are not.

use crate::parse::{
    ChargeStage, Mode, ModeReading, Qpigs, Qpigs2, Qpiws, INVERTER_FAULT_BIT, Q1,
};

#[derive(Debug, Clone, PartialEq)]
pub enum Value {
    Str(String),
    Int(i64),
    Double(f64),
    Bool(bool),
    Null,
}

impl Value {
    pub fn str(s: impl Into<String>) -> Self {
        Value::Str(s.into())
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct Record {
    pub event_name: String,
    pub attributes: Vec<(String, Value)>,
    pub body: Vec<(String, Value)>,
}

impl Record {
    pub fn new(event_name: &str) -> Self {
        Record { event_name: event_name.to_owned(), attributes: Vec::new(), body: Vec::new() }
    }

    pub fn with_attr(mut self, key: &str, value: Value) -> Self {
        self.attributes.push((key.to_owned(), value));
        self
    }

    pub fn with_field(mut self, key: &str, value: Value) -> Self {
        self.body.push((key.to_owned(), value));
        self
    }
}

pub const STATUS: &str = "inverter.status";
pub const FLAG: &str = "inverter.status.flag";

/// Counters describing the serial link itself, carried on the status record.
///
/// Only place a discarded frame is ever visible. Without them a port dropping a third of its
/// frames to line noise looks exactly like a healthy one, because each individual cycle
/// recovers.
#[derive(Debug, Default, Clone, Copy, PartialEq)]
pub struct Link {
    pub connected_seconds: u64,
    pub discarded_frames: u64,
    pub unsupported_commands: u64,
    /// Cycles not published, for whatever reason. The only trace they leave.
    pub invalid_measurements: u64,
}

/// The readings of one valid poll cycle. Complete by construction: a cycle with anything missing
/// is invalid, and is not published at all.
#[derive(Debug)]
pub struct Cycle {
    pub mode: ModeReading,
    pub qpigs: Qpigs,
    pub qpigs2: Qpigs2,
    pub qpiws: Qpiws,
    pub q1: Q1,
    pub link: Link,
}

/// Every key the status record can carry, always in this order and always present.
///
/// Only the names of a mode and of a charge stage can be null, for a code that has none.
pub fn status_record(cycle: &Cycle) -> Record {
    let Cycle { mode, qpigs, qpigs2, qpiws, q1, link } = cycle;

    Record::new(STATUS)
        .with_field("mode_code", Value::str(mode.code.to_string()))
        .with_field("mode", name(mode.mode.map(Mode::name)))
        .with_field("grid_voltage_volts", Value::Double(qpigs.grid_voltage))
        .with_field("grid_frequency_hz", Value::Double(qpigs.grid_frequency))
        .with_field("output_voltage_volts", Value::Double(qpigs.output_voltage))
        .with_field("output_frequency_hz", Value::Double(qpigs.output_frequency))
        .with_field("output_apparent_power_va", Value::Int(qpigs.output_apparent_power))
        .with_field("output_active_power_watts", Value::Int(qpigs.output_active_power))
        .with_field("output_load_percent", Value::Int(qpigs.output_load_percent))
        .with_field("battery_voltage_volts", Value::Double(qpigs.battery_voltage))
        .with_field("battery_capacity_percent", Value::Int(qpigs.battery_capacity))
        .with_field(
            "battery_charging_current_amps",
            Value::Int(qpigs.battery_charging_current),
        )
        .with_field(
            "battery_discharge_current_amps",
            Value::Int(qpigs.battery_discharge_current),
        )
        .with_field(
            "battery_voltage_from_scc1_volts",
            Value::Double(qpigs.battery_voltage_from_scc1),
        )
        .with_field(
            "battery_voltage_offset_fans_on_volts",
            Value::Double(qpigs.battery_voltage_offset_fans_on),
        )
        .with_field("pv1_current_amps", Value::Double(qpigs.pv1_current))
        .with_field("pv1_voltage_volts", Value::Double(qpigs.pv1_voltage))
        .with_field("pv1_charging_power_watts", Value::Int(qpigs.pv1_charging_power))
        .with_field("pv2_current_amps", Value::Double(qpigs2.pv2_current))
        .with_field("pv2_voltage_volts", Value::Double(qpigs2.pv2_voltage))
        .with_field("pv2_charging_power_watts", Value::Int(qpigs2.pv2_charging_power))
        .with_field("bus_voltage_volts", Value::Int(qpigs.bus_voltage))
        .with_field("eeprom_version", Value::Int(qpigs.eeprom_version))
        .with_field("load_on", Value::Bool(qpigs.load_on))
        .with_field("charging", Value::Bool(qpigs.charging))
        .with_field("charging_scc", Value::Bool(qpigs.charging_scc))
        .with_field("charging_ac", Value::Bool(qpigs.charging_ac))
        .with_field("float_charge", Value::Bool(qpigs.float_charge))
        .with_field("switch_on", Value::Bool(qpigs.switch_on))
        .with_field("configuration_changed", Value::Bool(qpigs.configuration_changed))
        .with_field("scc_firmware_updated", Value::Bool(qpigs.scc_firmware_updated))
        .with_field("add_sbu_priority_version", Value::Bool(qpigs.add_sbu_priority_version))
        .with_field(
            "battery_voltage_to_steady_while_charging",
            Value::Bool(qpigs.battery_voltage_to_steady_while_charging),
        )
        .with_field("scc_temperature_celsius", Value::Int(q1.scc_temperature))
        .with_field("inverter_temperature_celsius", Value::Int(q1.inverter_temperature))
        .with_field(
            "inverter_battery_temperature_celsius",
            Value::Int(q1.inverter_battery_temperature),
        )
        .with_field("transformer_temperature_celsius", Value::Int(q1.transformer_temperature))
        .with_field("fan_speed_percent", Value::Int(q1.fan_speed_percent))
        .with_field("charge_stage_code", Value::str(&q1.charge_stage_code))
        .with_field(
            "charge_stage",
            name(q1.charge_stage.map(ChargeStage::name)),
        )
        .with_field("warnings_raw", Value::str(&qpiws.raw))
        .with_field("warnings_asserted_count", Value::Int(qpiws.asserted_count()))
        .with_field("inverter_fault", Value::Bool(qpiws.bits[INVERTER_FAULT_BIT]))
        .with_field("link_connected_seconds", Value::Int(link.connected_seconds as i64))
        .with_field("link_discarded_frames", Value::Int(link.discarded_frames as i64))
        .with_field(
            "link_unsupported_commands",
            Value::Int(link.unsupported_commands as i64),
        )
        .with_field(
            "link_invalid_measurements",
            Value::Int(link.invalid_measurements as i64),
        )
}

/// One record per asserted warning bit, and none at all in the normal case.
///
/// The bit names cannot live in the status record: a record has one attribute set, so a
/// queryable name per bit needs a record per bit. Emitting them only when asserted is what makes
/// that affordable -- `warnings_raw` and `warnings_asserted_count` on the status record are what
/// keep "all clear" provable in their absence.
pub fn flag_records(cycle: &Cycle) -> Vec<Record> {
    cycle
        .qpiws
        .asserted()
        .map(|(index, name)| {
            Record::new(FLAG)
                .with_attr("bit", Value::str(format!("a{index}")))
                .with_attr("flag", Value::str(name))
                .with_field("asserted", Value::Bool(true))
        })
        .collect()
}

fn name(known: Option<&str>) -> Value {
    known.map_or(Value::Null, Value::str)
}

/// Resource attributes describing the unit itself, refreshed with the static data.
///
/// Two names for the port, because neither one alone does the job. `inverter.device` is the
/// by-path key: unique per physical socket, and what the producer matches on. `device_name` is
/// udev's descriptor-derived by-id name, which is what a human reading a query recognises -- but
/// which is not unique when the adapter reports no serial number, as this fleet's CH340 does.
pub fn identity_attributes(
    device: &str,
    device_name: Option<&str>,
    identity: &[(&'static str, String)],
) -> Vec<(String, Value)> {
    let mut attributes = vec![("inverter.device".to_owned(), Value::str(device))];
    if let Some(name) = device_name {
        attributes.push(("inverter.device_name".to_owned(), Value::str(name)));
    }
    attributes.extend(
        identity.iter().map(|(key, value)| (format!("inverter.{key}"), Value::str(value))),
    );
    attributes
}

/// Human-readable rendering for `--dry-run`, same shape as the sibling producer's.
pub fn format_pairs(pairs: &[(String, Value)]) -> String {
    pairs
        .iter()
        .map(|(key, value)| match value {
            Value::Str(s) => format!("{key}={s}"),
            Value::Int(i) => format!("{key}={i}"),
            Value::Double(d) => format!("{key}={d}"),
            Value::Bool(b) => format!("{key}={b}"),
            Value::Null => format!("{key}=null"),
        })
        .collect::<Vec<_>>()
        .join(" ")
}

#[cfg(test)]
pub mod tests {
    use super::*;
    use crate::parse::{parse_q1, parse_qmod, parse_qpigs, parse_qpigs2, parse_qpiws};

    const SAMPLE: &[u8] = b"000.0 00.0 226.7 50.0 0997 0825 012 429 54.20 041 080 0062 09.2 196.4 00.00 00000 00010110 00 00 01819 010";
    const Q1_SAMPLE: &[u8] = b"00001 03399 01 00 00 034 023 024 027 02 00 000 0098 1553 0000 00.00 11 0 060 030 080 030 58.40 000 120 0 0000";

    pub fn full_cycle() -> Cycle {
        Cycle {
            mode: parse_qmod(b"B").unwrap(),
            qpigs: parse_qpigs(SAMPLE).unwrap(),
            qpigs2: parse_qpigs2(b"05.4 212.5 01156 ").unwrap(),
            qpiws: parse_qpiws(b"000001000000000001000000000000000000").unwrap(),
            q1: parse_q1(Q1_SAMPLE).unwrap(),
            link: Link {
                connected_seconds: 90,
                discarded_frames: 2,
                unsupported_commands: 1,
                invalid_measurements: 4,
            },
        }
    }

    fn body(record: &Record, key: &str) -> Value {
        record
            .body
            .iter()
            .find(|(name, _)| name == key)
            .unwrap_or_else(|| panic!("no {key} in the record"))
            .1
            .clone()
    }

    #[test]
    fn one_cycle_is_one_record() {
        let cycle = full_cycle();
        assert_eq!(status_record(&cycle).event_name, STATUS);
        // Two asserted bits in the sample, so two flag records and nothing else.
        assert_eq!(flag_records(&cycle).len(), 2);
    }

    #[test]
    fn carries_the_scaled_values_not_the_wire_text() {
        let record = status_record(&full_cycle());
        assert_eq!(body(&record, "battery_voltage_volts"), Value::Double(54.2));
        assert_eq!(body(&record, "output_apparent_power_va"), Value::Int(997));
        assert_eq!(body(&record, "mode"), Value::str("battery"));
        assert_eq!(body(&record, "mode_code"), Value::str("B"));
        assert_eq!(body(&record, "pv2_voltage_volts"), Value::Double(212.5));
        assert_eq!(body(&record, "scc_temperature_celsius"), Value::Int(34));
        assert_eq!(body(&record, "inverter_temperature_celsius"), Value::Int(23));
        assert_eq!(body(&record, "inverter_battery_temperature_celsius"), Value::Int(24));
        assert_eq!(body(&record, "transformer_temperature_celsius"), Value::Int(27));
        assert_eq!(body(&record, "fan_speed_percent"), Value::Int(98));
        assert_eq!(body(&record, "charge_stage_code"), Value::str("11"));
        assert_eq!(body(&record, "charge_stage"), Value::str("bulk"));
        assert_eq!(body(&record, "link_connected_seconds"), Value::Int(90));
        assert_eq!(body(&record, "link_discarded_frames"), Value::Int(2));
        assert_eq!(body(&record, "link_unsupported_commands"), Value::Int(1));
        assert_eq!(body(&record, "link_invalid_measurements"), Value::Int(4));
    }

    /// A code is published even when there is no name for it.
    #[test]
    fn a_mode_or_charge_stage_without_a_name_is_still_recorded_by_its_code() {
        let payload = [&Q1_SAMPLE[..68], b"14", &Q1_SAMPLE[70..]].concat();
        let cycle = Cycle {
            mode: parse_qmod(b"Z").unwrap(),
            q1: parse_q1(&payload).unwrap(),
            ..full_cycle()
        };
        let record = status_record(&cycle);
        assert_eq!(body(&record, "mode_code"), Value::str("Z"));
        assert_eq!(body(&record, "mode"), Value::Null);
        assert_eq!(body(&record, "charge_stage_code"), Value::str("14"));
        assert_eq!(body(&record, "charge_stage"), Value::Null);
    }

    #[test]
    fn flags_are_named_and_numbered_by_bit() {
        let records = flag_records(&full_cycle());
        let described: Vec<(Value, Value)> = records
            .iter()
            .map(|r| (r.attributes[0].1.clone(), r.attributes[1].1.clone()))
            .collect();
        assert_eq!(
            described,
            vec![
                (Value::str("a5"), Value::str("line_fail")),
                (Value::str("a17"), Value::str("eeprom_fault")),
            ]
        );
        assert!(records.iter().all(|r| r.event_name == FLAG));
    }

    #[test]
    fn a_healthy_unit_emits_no_flag_records_at_all() {
        let cycle = Cycle { qpiws: parse_qpiws(&[b'0'; 36]).unwrap(), ..full_cycle() };
        assert!(flag_records(&cycle).is_empty());
        assert_eq!(body(&status_record(&cycle), "warnings_asserted_count"), Value::Int(0));
    }

    #[test]
    fn the_inverter_fault_bit_is_promoted_onto_the_status_record() {
        let mut bits = [b'0'; 36];
        bits[1] = b'1';
        let cycle = Cycle { qpiws: parse_qpiws(&bits).unwrap(), ..full_cycle() };
        assert_eq!(body(&status_record(&cycle), "inverter_fault"), Value::Bool(true));
    }

    #[test]
    fn identity_attributes_are_prefixed() {
        let attributes = identity_attributes(
            "platform-xhci-hcd.0-usb-0:1:1.0-port0",
            Some("usb-1a86_USB2.0-Ser_-if00-port0"),
            &[
                ("serial_number", "92932210103714".to_owned()),
                ("model", "MKS2-8000".to_owned()),
            ],
        );
        assert_eq!(
            attributes,
            vec![
                (
                    "inverter.device".to_owned(),
                    Value::str("platform-xhci-hcd.0-usb-0:1:1.0-port0")
                ),
                (
                    "inverter.device_name".to_owned(),
                    Value::str("usb-1a86_USB2.0-Ser_-if00-port0")
                ),
                ("inverter.serial_number".to_owned(), Value::str("92932210103714")),
                ("inverter.model".to_owned(), Value::str("MKS2-8000")),
            ]
        );
    }

    /// An adapter udev made no by-id link for still reports a device, just without the friendly
    /// name -- the key set stays sane rather than gaining an empty string.
    #[test]
    fn a_device_with_no_by_id_name_omits_the_attribute() {
        let attributes = identity_attributes("port0", None, &[]);
        assert_eq!(attributes, vec![("inverter.device".to_owned(), Value::str("port0"))]);
    }
}
