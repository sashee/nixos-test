//! Poll a Voltronic-protocol inverter over USB serial and report it to a local
//! monitoring-platform receiver.
//!
//! Unlike its sibling `system-metrics`, this is a daemon: finding the port costs tens of seconds
//! of probing, and the unit under test answers a fixed command sequence every minute. So it
//! connects once and stays connected, and the systemd unit restarts it 15 minutes after any
//! exit.
//!
//! ## Valid, invalid and fatal cycles
//!
//! Each cycle sends [`POLL_SEQUENCE`], and before it [`STATIC_COMMANDS`] when the static data is
//! due: in the first cycle, and then once an hour. What came back decides the cycle, per
//! `spec/features/inverter-monitoring/inverter-monitoring.md`:
//!
//! * **Valid.** Every command answered with a payload that parses, `QPGS0` has a serial number,
//!   and `QPIGS` is not all zeroes. Published.
//! * **Invalid.** Anything else: a timeout, a bad frame, a NAK, an unparseable payload, or an
//!   answer with nothing in it yet. Not published at all, not even partly -- the deployed unit
//!   restarts itself at dusk and dawn, and the answers around a restart carry zeroes and defaults
//!   that look like readings. Only the link counters move, and the loop continues: a bit flipped by
//!   line noise costs one cycle, not fifteen minutes of darkness. Static data that was due stays
//!   due, so the next cycle asks for it again.
//! * **Fatal.** No inverter found at startup, an I/O error on the port (the adapter was
//!   unplugged), or a read in which no command got a valid answer. The process exits non-zero and
//!   systemd restarts it after `RestartSec`.
//!
//! The read without a valid answer is the one invalid read that is also fatal, as "every failure
//! exits the unit" asks. A port that is open but answers nothing looks healthy on any single
//! command; without this a yanked-then-replaced cable would leave the process polling a dead line
//! forever. Every night ends this way too: the unit's controller runs on PV, and at dusk it simply
//! stops answering.
//!
//! Between the cycles the line is idle, except while PV is weak: see [`weak_light`], which is
//! temporary.

mod crc;
mod discover;
mod otlp;
mod parse;
mod port;
mod protocol;
mod record;
mod uds;
mod weak_light;

use std::path::{Path, PathBuf};
use std::process::ExitCode;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use discover::{Candidate, Probe};
use parse::{ModeReading, Qpgs0, Qpigs, Qpigs2, Qpiws, Q1};
use port::{Opened, SerialPort, Transport};
use protocol::{parse_response, Command, Response, POLL_SEQUENCE, STATIC_COMMANDS};
use record::{Cycle, Link, Record, Value};

const DEFAULT_SOCKET: &str = "/run/monitoring-platform/monitoring-platform.sock";
const INGEST_PATH: &str = "/v1/logs";
const PROTOBUF: &str = "application/x-protobuf";
const DEFAULT_DEV_DIR: &str = "/dev";
const DEFAULT_BY_PATH_DIR: &str = "/dev/serial/by-path";
const DEFAULT_BY_ID_DIR: &str = "/dev/serial/by-id";
const DEFAULT_STATE_DIR: &str = "/var/lib/inverter-monitoring";
const REMEMBERED_FILE: &str = "last-device";
const BAUD: u32 = 2400;

/// Pause between discovery attempts inside the startup window. Short, because the thing being
/// waited for is udev finishing, which takes seconds.
const RETRY_PAUSE: Duration = Duration::from_secs(3);

struct Options {
    socket: PathBuf,
    dev_dir: PathBuf,
    by_path_dir: PathBuf,
    by_id_dir: PathBuf,
    state_dir: PathBuf,
    interval: Duration,
    static_refresh: Duration,
    bms_listen: Duration,
    response_timeout: Duration,
    discovery_window: Duration,
    resource_attributes: Vec<(String, Value)>,
    dry_run: bool,
    once: bool,
}

const USAGE: &str = "\
usage: inverter-monitoring [options]

  --socket PATH             receiver unix socket (default: /run/monitoring-platform/monitoring-platform.sock)
  --resource-attr KEY=VALUE resource attribute to attach to every record; repeatable
  --dev-dir PATH            directory the ttyUSB* devices live in (default: /dev)
  --serial-by-path-dir PATH directory of per-port serial device names, which is what a device
                            is keyed by (default: /dev/serial/by-path)
  --serial-by-id-dir PATH   directory of descriptor-derived serial device names. Reported, not
                            matched on: a chip with no serial number descriptor shares this
                            name with every other adapter of its model
                            (default: /dev/serial/by-id)
  --state-dir PATH          where the last-connected device is remembered
                            (default: /var/lib/inverter-monitoring)
  --interval-seconds N      seconds between poll cycles (default: 60)
  --static-refresh-seconds N  seconds between re-reads of the identity commands (default: 3600)
  --bms-listen-seconds N    how long a candidate port is listened to before probing it; a port
                            that speaks first is not the inverter (default: 10)
  --response-timeout-seconds N  deadline for one response frame. Not to be shortened: a unit
                            that is just back from a restart can answer ~1.5s late, and an
                            answer that misses its deadline can be taken for the answer to the
                            next command (default: 2)
  --discovery-window-seconds N  how long to keep retrying discovery at startup before giving up.
                            Covers the boot race against udev, not device loss (default: 60)
  --once                    run one poll cycle and exit, rather than looping
  --dry-run                 print each batch instead of posting it
  --help                    this text
";

fn parse_args(args: impl Iterator<Item = String>) -> Result<Option<Options>, String> {
    let mut options = Options {
        socket: PathBuf::from(DEFAULT_SOCKET),
        dev_dir: PathBuf::from(DEFAULT_DEV_DIR),
        by_path_dir: PathBuf::from(DEFAULT_BY_PATH_DIR),
        by_id_dir: PathBuf::from(DEFAULT_BY_ID_DIR),
        state_dir: PathBuf::from(DEFAULT_STATE_DIR),
        interval: Duration::from_secs(60),
        static_refresh: Duration::from_secs(3600),
        bms_listen: Duration::from_secs(10),
        response_timeout: Duration::from_secs(2),
        discovery_window: Duration::from_secs(60),
        resource_attributes: Vec::new(),
        dry_run: false,
        once: false,
    };

    let mut args = args;
    while let Some(arg) = args.next() {
        let mut value = |name: &str| -> Result<String, String> {
            args.next().ok_or_else(|| format!("{name} needs a value"))
        };
        match arg.as_str() {
            "--help" | "-h" => return Ok(None),
            "--socket" => options.socket = PathBuf::from(value("--socket")?),
            "--resource-attr" => {
                let raw = value("--resource-attr")?;
                let (key, val) = raw
                    .split_once('=')
                    .ok_or_else(|| format!("--resource-attr expects KEY=VALUE, got {raw:?}"))?;
                options.resource_attributes.push((key.to_owned(), Value::str(val)));
            }
            "--dev-dir" => options.dev_dir = PathBuf::from(value("--dev-dir")?),
            "--serial-by-path-dir" => {
                options.by_path_dir = PathBuf::from(value("--serial-by-path-dir")?)
            }
            "--serial-by-id-dir" => options.by_id_dir = PathBuf::from(value("--serial-by-id-dir")?),
            "--state-dir" => options.state_dir = PathBuf::from(value("--state-dir")?),
            "--interval-seconds" => options.interval = seconds(&value("--interval-seconds")?, "--interval-seconds")?,
            "--static-refresh-seconds" => {
                options.static_refresh =
                    seconds(&value("--static-refresh-seconds")?, "--static-refresh-seconds")?
            }
            "--bms-listen-seconds" => {
                options.bms_listen = seconds(&value("--bms-listen-seconds")?, "--bms-listen-seconds")?
            }
            "--response-timeout-seconds" => {
                options.response_timeout =
                    seconds(&value("--response-timeout-seconds")?, "--response-timeout-seconds")?
            }
            "--discovery-window-seconds" => {
                options.discovery_window =
                    seconds(&value("--discovery-window-seconds")?, "--discovery-window-seconds")?
            }
            "--once" => options.once = true,
            "--dry-run" => options.dry_run = true,
            other => return Err(format!("unknown argument {other:?}")),
        }
    }

    Ok(Some(options))
}

fn seconds(raw: &str, name: &str) -> Result<Duration, String> {
    let value: f64 = raw.parse().map_err(|_| format!("{name} expects a number, got {raw:?}"))?;
    if !(value.is_finite() && value > 0.0) {
        return Err(format!("{name} must be positive, got {raw:?}"));
    }
    Ok(Duration::from_secs_f64(value))
}

// ---------------------------------------------------------------------------------------------

/// Everything that outlives one cycle.
struct Session {
    /// The by-path key: what the remembered-device file holds and what `inverter.device`
    /// reports. Unique per physical port whatever the chip says about itself.
    device: String,
    /// What was opened. Kept so the by-id name can be re-resolved from it every cycle -- see
    /// [`discover::by_id_of`] for why that name is not safe to remember.
    tty: PathBuf,
    connected_at: Instant,
    discarded_frames: u64,
    /// NAKs since connect. Counted, not remembered: a NAKed command is asked again on its next
    /// turn, because a NAK is not always permanent -- the deployed unit NAKs `QPIGS2` for a
    /// cycle or two around a restart and answers it normally afterwards. The spec polls the live
    /// commands every minute and re-reads the static ones every hour; neither leaves room to stop
    /// asking.
    unsupported_commands: u64,
    /// Cycles that were not published.
    invalid_measurements: u64,
    /// `None` until the first valid read of it, and nothing is published before that.
    static_data: Option<StaticData>,
}

/// The unit's own description, as resource attributes without their prefix.
struct StaticData {
    read_at: Instant,
    identity: Vec<(&'static str, String)>,
}

impl Session {
    fn link(&self) -> Link {
        Link {
            connected_seconds: self.connected_at.elapsed().as_secs(),
            discarded_frames: self.discarded_frames,
            unsupported_commands: self.unsupported_commands,
            invalid_measurements: self.invalid_measurements,
        }
    }

    fn static_data_is_due(&self, refresh: Duration) -> bool {
        self.static_data.as_ref().is_none_or(|data| data.read_at.elapsed() >= refresh)
    }

    /// Count one read, and hand back its readings if it is valid.
    ///
    /// One bad answer spoils all of them. Around a restart the good-looking ones prove nothing:
    /// on 2026-12-14 two identity commands went unanswered, and the next one gave `043` for the
    /// model code, with a valid CRC, where the unit is an `044`.
    ///
    /// `Err` is a read without a single valid answer, which ends the run.
    fn settle(
        &mut self,
        answers: Vec<Result<Reading, Fault>>,
    ) -> Result<Option<Vec<Reading>>, String> {
        let count = |fault| {
            answers.iter().filter(|answer| answer.as_ref().err() == Some(&fault)).count() as u64
        };
        self.discarded_frames += count(Fault::Discarded);
        self.unsupported_commands += count(Fault::Nak);

        if answers.iter().all(Result::is_err) {
            return Err(format!("{} gave no valid answer to a whole read", self.device));
        }
        let readings: Option<Vec<Reading>> = answers.into_iter().collect::<Result<_, _>>().ok();
        self.invalid_measurements += u64::from(readings.is_none());
        Ok(readings)
    }
}

/// What came back for one command.
#[derive(Debug, Clone, PartialEq)]
enum Answer {
    Payload(Vec<u8>),
    Nak,
    /// Nothing arrived before the deadline.
    TimedOut(Duration),
    /// Something arrived and did not survive [`parse_response`]: a bad CRC, a frame that is not
    /// a response. Kept whole for the log of [`weak_light`].
    BadFrame { frame: Vec<u8>, error: String },
}

/// Send one command and read what comes back.
///
/// `Err` is the port itself failing -- the adapter is gone -- and is fatal to the run. Anything
/// the unit can say, silence included, is an [`Answer`].
fn exchange<T: Transport>(
    transport: &mut T,
    command: Command,
    timeout: Duration,
) -> Result<Answer, String> {
    transport
        .write_request(&command.request())
        .map_err(|e| format!("writing {}: {e}", command.text()))?;

    let Some(frame) = transport
        .read_frame(timeout)
        .map_err(|e| format!("reading {}: {e}", command.text()))?
    else {
        return Ok(Answer::TimedOut(timeout));
    };

    Ok(match parse_response(&frame) {
        Ok(Response::Payload(payload)) => Answer::Payload(payload),
        Ok(Response::Nak) => Answer::Nak,
        Err(error) => Answer::BadFrame { frame, error: error.to_string() },
    })
}

/// A valid answer, parsed.
#[derive(Debug)]
enum Reading {
    /// Only there to be valid: it says that the unit has finished booting.
    Qpgs0(Qpgs0),
    Identity(&'static str, String),
    Mode(ModeReading),
    Qpigs(Qpigs),
    Qpigs2(Qpigs2),
    Qpiws(Qpiws),
    Q1(Q1),
}

/// Why an answer is not valid.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Fault {
    /// A timeout, a bad frame or an unparseable payload: an exchange whose data did not survive.
    Discarded,
    Nak,
    /// A good frame from a unit that has nothing to put in it yet.
    NotReady,
}

/// The spec's rules that a single answer can break.
fn judge(command: Command, answer: &Answer) -> Result<Reading, Fault> {
    let payload = match answer {
        Answer::Payload(payload) => payload,
        Answer::Nak => return Err(Fault::Nak),
        Answer::TimedOut(_) | Answer::BadFrame { .. } => return Err(Fault::Discarded),
    };
    let identity = |key| {
        parse::parse_identity(command.text(), payload).map(|text| Reading::Identity(key, text))
    };

    let reading = match command {
        Command::Qid => identity("serial_number"),
        Command::Qvfw => identity("firmware"),
        Command::Qvfw3 => identity("firmware_panel"),
        Command::Qmn => identity("model"),
        Command::Qgmn => identity("model_code"),
        Command::Qpgs0 => parse::parse_qpgs0(payload).map(Reading::Qpgs0),
        Command::Qmod => parse::parse_qmod(payload).map(Reading::Mode),
        Command::Qpigs => parse::parse_qpigs(payload).map(Reading::Qpigs),
        Command::Qpigs2 => parse::parse_qpigs2(payload).map(Reading::Qpigs2),
        Command::Qpiws => parse::parse_qpiws(payload).map(Reading::Qpiws),
        Command::Q1 => parse::parse_q1(payload).map(Reading::Q1),
    }
    .map_err(|_| Fault::Discarded)?;

    match reading {
        Reading::Qpgs0(Qpgs0 { booted: false }) => Err(Fault::NotReady),
        Reading::Qpigs(_) if parse::is_all_zero(payload) => Err(Fault::NotReady),
        reading => Ok(reading),
    }
}

/// Send `commands` and judge what comes back.
///
/// One at a time and without a pause, and every one of them whatever the ones before it said: see
/// [`POLL_SEQUENCE`] for why there must always be one on the wire.
fn read<T: Transport>(
    transport: &mut T,
    commands: &[Command],
    timeout: Duration,
) -> Result<Vec<Result<Reading, Fault>>, String> {
    commands
        .iter()
        .map(|&command| Ok(judge(command, &exchange(transport, command, timeout)?)))
        .collect()
}

/// One cycle: the static data if it is due, then a measurement. `None` if it is invalid.
fn run_cycle<T: Transport>(
    transport: &mut T,
    session: &mut Session,
    timeout: Duration,
    static_refresh: Duration,
) -> Result<Option<Cycle>, String> {
    // Re-read on schedule although protocol.md says these cannot change while the unit is powered.
    // Its value is that a unit swapped behind the same adapter stops being reported under the old
    // serial number.
    if session.static_data_is_due(static_refresh) {
        let answers = read(transport, &STATIC_COMMANDS, timeout)?;
        let Some(readings) = session.settle(answers)? else {
            return Ok(None);
        };
        session.static_data =
            Some(StaticData { read_at: Instant::now(), identity: identity(readings) });
    }

    let answers = read(transport, &POLL_SEQUENCE, timeout)?;
    Ok(session.settle(answers)?.and_then(|readings| measurement(readings, session.link())))
}

fn identity(readings: Vec<Reading>) -> Vec<(&'static str, String)> {
    readings
        .into_iter()
        .filter_map(|reading| match reading {
            Reading::Identity(key, text) => Some((key, text)),
            _ => None,
        })
        .collect()
}

/// The readings of a valid [`POLL_SEQUENCE`], by name. `None` if they are not that.
fn measurement(readings: Vec<Reading>, link: Link) -> Option<Cycle> {
    let [
        Reading::Qpgs0(_),
        Reading::Mode(mode),
        Reading::Qpigs(qpigs),
        Reading::Qpigs2(qpigs2),
        Reading::Qpiws(qpiws),
        Reading::Q1(q1),
    ] = <[Reading; POLL_SEQUENCE.len()]>::try_from(readings).ok()?
    else {
        return None;
    };
    Some(Cycle { mode, qpigs, qpigs2, qpiws, q1, link })
}

// ---------------------------------------------------------------------------------------------

fn remembered_path(state_dir: &Path) -> PathBuf {
    state_dir.join(REMEMBERED_FILE)
}

fn read_remembered(state_dir: &Path) -> Option<String> {
    std::fs::read_to_string(remembered_path(state_dir))
        .ok()
        .map(|text| text.trim().to_owned())
        .filter(|text| !text.is_empty())
}

fn write_remembered(state_dir: &Path, device: &str) {
    if let Err(error) = std::fs::write(remembered_path(state_dir), format!("{device}\n")) {
        // Losing the hint costs a slower probe next boot and nothing else, so this must not be
        // allowed to fail a run that has a working port in hand.
        eprintln!("inverter-monitoring: cannot remember {device}: {error}");
    }
}

/// Probe candidates until one answers `QID`, retrying for a bounded window.
///
/// The retry is here and nowhere else: it covers the boot race, not device loss. This service
/// starts at boot, and the USB adapter is enumerated by udev a few seconds in -- on the fleet's
/// Pi, `ch341` binds about nine seconds after the kernel starts, which is close enough to
/// `multi-user.target` to lose sometimes. Without the window, losing that race means exiting and
/// sitting out a full `RestartSec` with an inverter that was plugged in the whole time.
///
/// Deliberately NOT a reconnect loop: once a port has been found and then lost, that is the
/// fatal case, and it stays fatal.
fn connect_within(
    options: &Options,
    window: Duration,
) -> Result<(SerialPort, Candidate), String> {
    let deadline = Instant::now() + window;
    loop {
        let last = match connect(options) {
            Ok(found) => return Ok(found),
            Err(reason) => reason,
        };
        let Some(remaining) = deadline.checked_duration_since(Instant::now()) else {
            return Err(last);
        };
        eprintln!("inverter-monitoring: {last}; retrying for another {}s", remaining.as_secs());
        std::thread::sleep(RETRY_PAUSE.min(remaining));
    }
}

/// Probe candidates until one answers `QID`.
fn connect(options: &Options) -> Result<(SerialPort, Candidate), String> {
    let all = discover::enumerate(&options.dev_dir, &options.by_path_dir, &options.by_id_dir);
    if all.is_empty() {
        return Err(format!("no ttyUSB devices under {}", options.dev_dir.display()));
    }
    let remembered = read_remembered(&options.state_dir);
    let candidates = discover::order(all, remembered.as_deref(), shuffle_seed());

    for candidate in candidates {
        let name = candidate.describe();
        let mut serial = match SerialPort::open(&candidate.tty, BAUD) {
            Ok(Opened::Port(port)) => port,
            // Held by the other producer on this host. Retryable rather than a verdict about the
            // device: it says nothing about whether an inverter is behind it, only that this
            // process may not look right now. `connect_within`'s window is what makes that
            // distinction matter -- the two units start together at boot, and whichever loses the
            // race gets its answer on a later sweep.
            Ok(Opened::Busy) => {
                eprintln!("inverter-monitoring: {name} is held by another process; skipping");
                continue;
            }
            Err(error) => {
                eprintln!("inverter-monitoring: cannot open {name}: {error}");
                continue;
            }
        };
        match discover::probe(&mut serial, options.bms_listen, options.response_timeout) {
            Ok(Probe::Inverter(serial_number)) => {
                eprintln!("inverter-monitoring: inverter {serial_number} on {name}");
                return Ok((serial, candidate));
            }
            Ok(Probe::Chatty(bytes)) => {
                eprintln!("inverter-monitoring: {name} sent {bytes} unsolicited byte(s); not the inverter");
            }
            Ok(Probe::NotAnInverter(reason)) => {
                eprintln!("inverter-monitoring: {name} is not the inverter: {reason}");
            }
            Err(error) => {
                eprintln!("inverter-monitoring: probing {name} failed: {error}");
            }
        }
    }

    Err("no inverter found on any USB serial device".to_owned())
}

/// Seed for a shuffle. The clock is the only entropy this process needs and the only one it can
/// get without a dependency; a collision just means two boots probe in the same order.
fn shuffle_seed() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_nanos() as u64).unwrap_or(1)
}

fn resource_attributes(options: &Options, session: &Session) -> Vec<(String, Value)> {
    let mut attributes = vec![("service.name".to_owned(), Value::str("inverter-monitoring"))];
    if let Some(hostname) = read_trimmed("/proc/sys/kernel/hostname") {
        attributes.push(("host.name".to_owned(), Value::Str(hostname)));
    }
    if let Some(boot_id) = read_trimmed("/proc/sys/kernel/random/boot_id") {
        attributes.push(("boot_id".to_owned(), Value::Str(boot_id)));
    }
    // Resolved here rather than carried on the session: the link this reads can change owner
    // under a running producer, and the point of reporting it is recognisability -- a name that
    // now resolves to the adapter next to it is worse than none.
    let device_name = discover::by_id_of(&options.by_id_dir, &session.tty);
    attributes.extend(record::identity_attributes(
        &session.device,
        device_name.as_deref(),
        session.static_data.as_ref().map_or(&[], |data| &data.identity),
    ));
    attributes.extend(options.resource_attributes.iter().cloned());
    attributes
}

fn read_trimmed(path: &str) -> Option<String> {
    std::fs::read_to_string(path).ok().map(|text| text.trim().to_owned())
}

/// Post one cycle. A receiver that cannot be reached is transient: `mp-collector` is a separate
/// unit that can restart under us, and this producer has no buffer of its own -- the collector
/// is the buffer. Dropping one cycle is the cost of not having one here.
fn publish(options: &Options, resource: &[(String, Value)], records: &[Record]) {
    if options.dry_run {
        println!("resource {}", record::format_pairs(resource));
        println!("scope {} {}", otlp::SCOPE_NAME, otlp::SCOPE_VERSION);
        for record in records {
            println!(
                "record {} | attrs: {} | body: {}",
                record.event_name,
                record::format_pairs(&record.attributes),
                record::format_pairs(&record.body)
            );
        }
        return;
    }

    let Ok(now) = SystemTime::now().duration_since(UNIX_EPOCH) else {
        eprintln!("inverter-monitoring: system clock is before the unix epoch; dropping batch");
        return;
    };
    let payload = otlp::encode(&otlp::build_request(resource, records, now.as_nanos() as u64));

    match uds::post(&options.socket, INGEST_PATH, PROTOBUF, &payload) {
        Err(error) => eprintln!("inverter-monitoring: dropping batch: {error}"),
        Ok(response) if response.status != 200 => eprintln!(
            "inverter-monitoring: receiver answered {} for {} record(s): {}",
            response.status,
            records.len(),
            String::from_utf8_lossy(&response.body).trim()
        ),
        Ok(response) => match otlp::decode_rejections(&response.body) {
            // A 200 does not mean everything landed: OTLP reports per-record rejections in the
            // body, and treating that as success would lose measurements without a trace.
            Ok(rejections) if rejections.count > 0 => eprintln!(
                "inverter-monitoring: receiver rejected {} of {} record(s): {}",
                rejections.count,
                records.len(),
                rejections.message
            ),
            Ok(_) => {}
            Err(error) => {
                eprintln!("inverter-monitoring: undecodable receiver response: {error}")
            }
        },
    }
}

fn run(options: Options) -> Result<(), String> {
    let (mut transport, candidate) = connect_within(&options, options.discovery_window)?;
    write_remembered(&options.state_dir, &candidate.path_id);

    let mut session = Session {
        device: candidate.path_id,
        tty: candidate.tty,
        connected_at: Instant::now(),
        discarded_frames: 0,
        unsupported_commands: 0,
        invalid_measurements: 0,
        static_data: None,
    };

    let started = Instant::now();
    let mut last_valid_pv_watts = None;

    for tick in 0u64.. {
        let cycle = run_cycle(
            &mut transport,
            &mut session,
            options.response_timeout,
            options.static_refresh,
        )?;
        if let Some(cycle) = cycle {
            let mut records = vec![record::status_record(&cycle)];
            records.extend(record::flag_records(&cycle));
            publish(&options, &resource_attributes(&options, &session), &records);
            last_valid_pv_watts = Some(weak_light::pv_watts(&cycle));
        }

        if options.once {
            return Ok(());
        }

        // Anchored to the start rather than sleeping a fixed interval after each cycle: the
        // cycle itself takes about 2 seconds of wire time, which a plain sleep would add to
        // every interval until the samples had drifted a minute off the hour.
        let next = started + options.interval * (tick as u32 + 1);

        // Logged before the outcome is looked at: if the port was lost, this is the last chance to.
        if weak_light::active(last_valid_pv_watts) {
            let (probes, outcome) =
                weak_light::run(&mut transport, options.response_timeout, next);
            if let Some(line) = weak_light::describe(&probes) {
                eprintln!("inverter-monitoring: {line}");
            }
            outcome?;
        }

        if let Some(remaining) = next.checked_duration_since(Instant::now()) {
            std::thread::sleep(remaining);
        }
    }

    Ok(())
}

fn main() -> ExitCode {
    match parse_args(std::env::args().skip(1)) {
        Ok(None) => {
            print!("{USAGE}");
            ExitCode::SUCCESS
        }
        Ok(Some(options)) => match run(options) {
            Ok(()) => ExitCode::SUCCESS,
            Err(message) => {
                eprintln!("inverter-monitoring: {message}");
                ExitCode::FAILURE
            }
        },
        Err(message) => {
            eprintln!("inverter-monitoring: {message}\n\n{USAGE}");
            ExitCode::from(2)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::discover::fake::FakePort;
    use crate::protocol::build_response;

    fn args(list: &[&str]) -> Vec<String> {
        list.iter().map(|s| s.to_string()).collect()
    }

    const QPIGS_SAMPLE: &[u8] = b"000.0 00.0 226.7 50.0 0997 0825 012 429 54.20 041 080 0062 09.2 196.4 00.00 00000 00010110 00 00 01819 010";
    const TIMEOUT: Duration = Duration::from_millis(1);

    fn session() -> Session {
        Session {
            device: "platform-xhci-hcd.0-usb-0:1:1.0-port0".to_owned(),
            tty: PathBuf::from("/dev/ttyUSB0"),
            connected_at: Instant::now(),
            discarded_frames: 0,
            unsupported_commands: 0,
            invalid_measurements: 0,
            static_data: None,
        }
    }

    #[test]
    fn defaults_match_the_spec_cadence() {
        let options = parse_args(args(&[]).into_iter()).unwrap().unwrap();
        assert_eq!(options.socket, PathBuf::from(DEFAULT_SOCKET));
        assert_eq!(options.dev_dir, PathBuf::from(DEFAULT_DEV_DIR));
        assert_eq!(options.by_path_dir, PathBuf::from(DEFAULT_BY_PATH_DIR));
        assert_eq!(options.by_id_dir, PathBuf::from(DEFAULT_BY_ID_DIR));
        assert_eq!(options.interval, Duration::from_secs(60));
        assert_eq!(options.static_refresh, Duration::from_secs(3600));
        assert_eq!(options.bms_listen, Duration::from_secs(10));
        assert_eq!(options.discovery_window, Duration::from_secs(60));
        assert!(!options.once);
        assert!(!options.dry_run);
    }

    #[test]
    fn malformed_arguments_are_refused_rather_than_guessed() {
        assert!(parse_args(args(&["--interval-seconds", "0"]).into_iter()).is_err());
        assert!(parse_args(args(&["--interval-seconds", "-5"]).into_iter()).is_err());
        assert!(parse_args(args(&["--resource-attr", "nokey"]).into_iter()).is_err());
        assert!(parse_args(args(&["--socket"]).into_iter()).is_err());
        assert!(parse_args(args(&["--nope"]).into_iter()).is_err());
        assert!(parse_args(args(&["--help"]).into_iter()).unwrap().is_none());
    }

    const QPIGS2_SAMPLE: &[u8] = b"05.4 212.5 01156 ";
    /// What the deployed unit reports on an ordinary day: line fail and EEPROM fault.
    const QPIWS_USUAL: &[u8] = b"000001000000000001000000000000000000";
    const Q1_SAMPLE: &[u8] = b"00001 03399 01 00 00 034 023 024 027 02 00 000 0098 1553 0000 00.00 11 0 060 030 080 030 58.40 000 120 0 0000";
    const QPGS0_SAMPLE: &[u8] = b"0 92932210103714 B 00 000.0 00.00 229.9 50.00 0735 0171 009 52.4 000 062 090.0 000 00735 00171 002 10100110 0 2 080 120 030 00 000 091.0 01";
    const HOUR: Duration = Duration::from_secs(3600);

    type Replies = Vec<Option<Vec<u8>>>;

    /// What the deployed unit sends for QPIGS while it boots, and much like what it sends for
    /// QPGS0: the layout, and no reading.
    fn zeroed(payload: &[u8]) -> Vec<u8> {
        payload.iter().map(|b| if b.is_ascii_digit() { b'0' } else { *b }).collect()
    }

    fn corrupt(payload: &[u8]) -> Vec<u8> {
        let mut frame = build_response(payload);
        frame[1] ^= 0xFF;
        frame
    }

    /// A healthy unit's answers to the static commands, in wire order.
    fn healthy_static() -> Replies {
        [
            QPGS0_SAMPLE,
            b"92932210103714",
            b"VERFW:00072.04",
            b"VERFW:00012.21",
            b"MKS2-8000",
            b"044",
        ]
        .map(|payload| Some(build_response(payload)))
        .to_vec()
    }

    /// A healthy unit's answers to the poll sequence, in wire order.
    fn healthy() -> Replies {
        [QPGS0_SAMPLE, b"B", QPIGS_SAMPLE, QPIGS2_SAMPLE, QPIWS_USUAL, Q1_SAMPLE]
            .map(|payload| Some(build_response(payload)))
            .to_vec()
    }

    /// `replies` with the one at `index`, a position in the sequence, replaced.
    fn with_answer(mut replies: Replies, index: usize, reply: Option<Vec<u8>>) -> Replies {
        replies[index] = reply;
        replies
    }

    fn requests(commands: &[Command]) -> Vec<Vec<u8>> {
        commands.iter().map(|command| command.request()).collect()
    }

    /// A session that has its static data and needs none for the next hour.
    fn identified() -> Session {
        let static_data = StaticData { read_at: Instant::now(), identity: Vec::new() };
        Session { static_data: Some(static_data), ..session() }
    }

    fn cycle(port: &mut FakePort, session: &mut Session) -> Result<Option<Cycle>, String> {
        run_cycle(port, session, TIMEOUT, HOUR)
    }

    fn counters(session: &Session) -> (u64, u64, u64) {
        (session.discarded_frames, session.unsupported_commands, session.invalid_measurements)
    }

    /// The order is what makes `QPGS0` worth asking: see POLL_SEQUENCE.
    #[test]
    fn both_sequences_start_with_qpgs0_and_match_the_spec() {
        let texts = |commands: &[Command]| -> Vec<&str> {
            commands.iter().map(|command| command.text()).collect()
        };
        assert_eq!(texts(&STATIC_COMMANDS), ["QPGS0", "QID", "QVFW", "QVFW3", "QMN", "QGMN"]);
        assert_eq!(texts(&POLL_SEQUENCE), ["QPGS0", "QMOD", "QPIGS", "QPIGS2", "QPIWS", "Q1"]);
    }

    #[test]
    fn a_healthy_cycle_is_valid_and_carries_every_reading() {
        let mut port = FakePort::answering(healthy());
        let mut session = identified();

        let cycle = cycle(&mut port, &mut session).unwrap().expect("a valid cycle");

        assert_eq!(cycle.mode.code, 'B');
        assert_eq!(cycle.qpigs.battery_voltage, 54.2);
        assert_eq!(cycle.qpigs2.pv2_charging_power, 1156);
        assert_eq!(cycle.qpiws.asserted_count(), 2);
        assert_eq!(cycle.q1.fan_speed_percent, 98);
        assert_eq!(counters(&session), (0, 0, 0));
        assert_eq!(port.written, requests(&POLL_SEQUENCE));
    }

    /// Every rule in the spec, one at a time, each against an otherwise healthy measurement.
    #[test]
    fn each_rule_on_its_own_invalidates_the_measurement() {
        let answer = |payload: &[u8]| Some(build_response(payload));
        // (position in POLL_SEQUENCE, reply, discarded frames, naks)
        let cases = [
            (0, answer(&zeroed(QPGS0_SAMPLE)), 0, 0),
            (0, answer(b"NAK"), 0, 1),
            (0, None, 1, 0),
            (1, answer(b"BB"), 1, 0),
            (2, answer(&zeroed(QPIGS_SAMPLE)), 0, 0),
            (2, Some(corrupt(QPIGS_SAMPLE)), 1, 0),
            (3, answer(b"NAK"), 0, 1),
            (3, answer(b"05.4 212.5 01156"), 1, 0),
            (4, None, 1, 0),
            (5, answer(&[0; 109]), 1, 0),
        ];
        for (position, reply, discarded, naks) in cases {
            let what = format!("{} answering {reply:02x?}", POLL_SEQUENCE[position].text());
            let mut port = FakePort::answering(with_answer(healthy(), position, reply));
            let mut session = identified();

            assert!(cycle(&mut port, &mut session).unwrap().is_none(), "{what}");
            assert_eq!(counters(&session), (discarded, naks, 1), "{what}");
            // The rest is still sent: whether ANY of them gets a valid answer is the next rule.
            assert_eq!(port.written, requests(&POLL_SEQUENCE), "{what}");
        }
    }

    /// The case QPGS0 is asked for. Near the end of a boot everything else is back to normal, and
    /// the empty QPIWS cannot be told from one with no warnings.
    #[test]
    fn a_unit_that_is_still_booting_is_not_published_however_good_the_rest_looks() {
        let booting = with_answer(healthy(), 0, Some(build_response(&zeroed(QPGS0_SAMPLE))));
        let replies = with_answer(booting, 4, Some(build_response(&[b'0'; 36])));
        let mut session = identified();
        assert!(cycle(&mut FakePort::answering(replies), &mut session).unwrap().is_none());
        assert_eq!(counters(&session), (0, 0, 1));
    }

    /// The other side of the rules. A mode is a reading, whatever it is; so is a QPIWS with no bits
    /// set, which on a unit with a grid is simply a good day.
    #[test]
    fn every_mode_and_a_clear_warning_word_are_valid() {
        for code in [b"P", b"S", b"D", b"C", b"L", b"Z"] {
            let replies = with_answer(healthy(), 1, Some(build_response(code)));
            let cycle = cycle(&mut FakePort::answering(replies), &mut identified()).unwrap();
            assert_eq!(cycle.expect("a valid cycle").mode.code, code[0] as char);
        }
        let replies = with_answer(healthy(), 4, Some(build_response(&[b'0'; 36])));
        assert!(cycle(&mut FakePort::answering(replies), &mut identified()).unwrap().is_some());
    }

    /// A NAK costs its cycle, never the ones after it. The deployed unit NAKs QPIGS2 around a
    /// restart and then answers it again; a producer that remembered the NAK would go without pv2
    /// until something restarted it.
    #[test]
    fn an_invalid_cycle_does_not_affect_the_next_one() {
        let nak = with_answer(healthy(), 3, Some(build_response(b"NAK")));
        let mut port = FakePort::answering([nak, healthy()].concat());
        let mut session = identified();

        assert!(cycle(&mut port, &mut session).unwrap().is_none());
        let second = cycle(&mut port, &mut session).unwrap().expect("a valid cycle");

        assert_eq!(second.qpigs2.pv2_charging_power, 1156);
        // What was skipped is on the next record that is published.
        assert_eq!(second.link.invalid_measurements, 1);
        assert_eq!(second.link.unsupported_commands, 1);
        assert_eq!(port.written, requests(&[POLL_SEQUENCE, POLL_SEQUENCE].concat()));
    }

    #[test]
    fn the_first_cycle_reads_the_static_data_before_it_measures() {
        let mut port = FakePort::answering([healthy_static(), healthy(), healthy()].concat());
        let mut session = session();

        assert!(cycle(&mut port, &mut session).unwrap().is_some());
        assert_eq!(
            session.static_data.as_ref().unwrap().identity,
            [
                ("serial_number", "92932210103714".to_owned()),
                ("firmware", "VERFW:00072.04".to_owned()),
                ("firmware_panel", "VERFW:00012.21".to_owned()),
                ("model", "MKS2-8000".to_owned()),
                ("model_code", "044".to_owned()),
            ]
        );
        // And not again before it is due.
        assert!(cycle(&mut port, &mut session).unwrap().is_some());
        assert_eq!(
            port.written,
            requests(&[&STATIC_COMMANDS[..], &POLL_SEQUENCE, &POLL_SEQUENCE].concat())
        );
    }

    /// What happened on 2026-12-14: a refresh that began just before a restart, lost the commands
    /// that were on the wire, and got a default from the booting unit for the last one. None of it
    /// may be kept, and the next cycle has to ask again rather than an hour later.
    #[test]
    fn a_restart_during_the_static_data_discards_all_of_it_and_it_stays_due() {
        let mut interrupted = healthy_static();
        interrupted[3] = None;
        interrupted[4] = None;
        interrupted[5] = Some(build_response(b"043"));
        let mut port =
            FakePort::answering([interrupted, healthy_static(), healthy()].concat());
        let old =
            StaticData { read_at: Instant::now(), identity: vec![("model_code", "old".into())] };
        let mut session = Session { static_data: Some(old), ..session() };
        let mut refreshing = |session: &mut Session, refresh| {
            run_cycle(&mut port, session, TIMEOUT, refresh).unwrap()
        };

        // Due at once: nothing is measured or published on top of a failed refresh.
        assert!(refreshing(&mut session, Duration::ZERO).is_none());
        assert_eq!(session.static_data.as_ref().unwrap().identity[0].1, "old");
        assert_eq!(counters(&session), (2, 0, 1));

        let cycle = refreshing(&mut session, Duration::ZERO).expect("a valid cycle");
        assert_eq!(cycle.link.invalid_measurements, 1);
        let identity = &session.static_data.as_ref().unwrap().identity;
        assert_eq!(identity.last(), Some(&("model_code", "044".to_owned())));
        assert_eq!(
            port.written,
            requests(&[&STATIC_COMMANDS[..], &STATIC_COMMANDS, &POLL_SEQUENCE].concat())
        );
    }

    /// The same rules for a static read that begins while the unit is still booting: on connect,
    /// where there are no earlier values, nothing is published until it succeeds.
    #[test]
    fn nothing_is_published_before_the_first_valid_static_data() {
        let booting = with_answer(healthy_static(), 0, Some(build_response(&zeroed(QPGS0_SAMPLE))));
        let mut port = FakePort::answering([booting, healthy_static(), healthy()].concat());
        let mut session = session();

        assert!(cycle(&mut port, &mut session).unwrap().is_none());
        assert!(session.static_data.is_none());
        assert!(cycle(&mut port, &mut session).unwrap().is_some());
    }

    /// The invalid read that ends the run: nothing in it was valid. Silence is the usual way to
    /// get there, garbage is another.
    #[test]
    fn a_read_without_a_valid_answer_is_fatal() {
        let silence = vec![None; 6];
        let garbage = vec![Some(corrupt(b"B")); 6];
        let naks = vec![Some(build_response(b"NAK")); 6];
        for replies in [silence, garbage, naks] {
            for mut session in [session(), identified()] {
                let mut port = FakePort::answering(replies.clone());
                let error = cycle(&mut port, &mut session).unwrap_err();
                assert!(error.contains("no valid answer"), "{error}");
            }
        }
    }

    /// A unit that boots says `P` to QMOD all through it, so the cycles that fall into a boot do
    /// not end the run.
    #[test]
    fn a_booting_unit_is_not_fatal() {
        let replies = vec![
            None,
            Some(build_response(b"P")),
            Some(build_response(&zeroed(QPIGS_SAMPLE))),
            Some(build_response(b"NAK")),
            None,
            Some(build_response(&[0; 109])),
        ];
        let mut session = identified();
        assert!(cycle(&mut FakePort::answering(replies), &mut session).unwrap().is_none());
        assert_eq!(counters(&session), (3, 1, 1));
    }
}
