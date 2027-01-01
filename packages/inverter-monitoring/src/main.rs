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
//! Each cycle sends [`POLL_SEQUENCE`] -- `QMOD`, `QPIGS`, `QPIGS2`, `QPIWS`, `QPIGS`, `QMOD`,
//! `Q1` -- and every command in it, whatever the ones before it said. What came back then decides
//! the cycle, per `spec/features/inverter-monitoring/inverter-monitoring.md`:
//!
//! * **Valid.** Every command answered with a payload that parses, neither `QMOD` said `P`, and
//!   neither `QPIGS` is all zeroes. Published, built from the first answer of each command.
//! * **Invalid.** Anything else: a timeout, a bad frame, a NAK, an unparseable payload, a `P`, an
//!   all-zero `QPIGS`. Not published at all, not even partly -- the deployed unit restarts itself
//!   at dusk and dawn, and the cycles around a restart carry zeroes that look like readings. Every
//!   exchange is logged with its timing instead, the link counters move, and the loop continues.
//!   A bit flipped by line noise costs one cycle, not fifteen minutes of darkness.
//! * **Fatal.** No inverter found at startup, an I/O error on the port (the adapter was
//!   unplugged), or a cycle in which nothing answered at all. The process exits non-zero and
//!   systemd restarts it after `RestartSec`.
//!
//! The silent cycle is the one invalid cycle that is also fatal, as "every failure exits the
//! unit" asks. A port that is open but answers nothing looks healthy on any single command;
//! without this a yanked-then-replaced cable would leave the process polling a dead line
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
use parse::{ModeReading, Qpigs, Qpigs2, Qpiws, Q1};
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
  --response-timeout-seconds N  deadline for one response frame. A 106-byte QPIGS payload is
                            ~0.46s of wire time at 2400 baud, so this cannot be small
                            (default: 2)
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
    identity: Vec<(&'static str, Option<String>)>,
}

impl Session {
    fn link(&self) -> Link {
        Link {
            connected_seconds: self.connected_at.elapsed().as_secs(),
            discarded_frames: self.discarded_frames,
            unsupported_commands: self.unsupported_commands,
        }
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
    /// a response. Kept whole, because the bytes are what the log is for.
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

/// One identity command, with the session's bookkeeping applied. `None` means "no usable
/// answer", and the attribute is left off until the next refresh.
fn read_command<T: Transport>(
    transport: &mut T,
    session: &mut Session,
    command: Command,
    timeout: Duration,
) -> Result<Option<Vec<u8>>, String> {
    Ok(match exchange(transport, command, timeout)? {
        Answer::Payload(payload) => Some(payload),
        Answer::Nak => {
            eprintln!("inverter-monitoring: {} answered NAK", command.text());
            session.unsupported_commands += 1;
            None
        }
        // Every failed exchange is a discarded frame from the link's point of view, whether the
        // CRC failed or the frame never arrived: one exchange's worth of data did not survive.
        Answer::TimedOut(after) => {
            session.discarded_frames += 1;
            eprintln!("inverter-monitoring: discarding {} timed out after {after:?}", command.text());
            None
        }
        Answer::BadFrame { error, .. } => {
            session.discarded_frames += 1;
            eprintln!("inverter-monitoring: discarding {}: {error}", command.text());
            None
        }
    })
}

/// One request of the poll sequence and what came back, timed from the start of the cycle.
#[derive(Debug, Clone, PartialEq)]
struct Exchange {
    command: Command,
    sent: Duration,
    /// When the answer arrived, or when waiting for it was given up.
    received: Duration,
    answer: Answer,
}

/// One run of [`POLL_SEQUENCE`].
#[derive(Debug)]
struct Polled {
    started_at: SystemTime,
    exchanges: Vec<Exchange>,
}

/// Send the whole poll sequence.
///
/// Every command is sent whatever the ones before it said. An invalid cycle is logged in full,
/// and the answers after the first bad one are what shows how a restart unfolds -- which part of
/// the unit went down first, and how long `QMOD` took to say so.
fn poll<T: Transport>(transport: &mut T, timeout: Duration) -> Result<Polled, String> {
    let started_at = SystemTime::now();
    let origin = Instant::now();
    let exchanges = POLL_SEQUENCE
        .iter()
        .map(|&command| {
            let sent = origin.elapsed();
            let answer = exchange(transport, command, timeout)?;
            Ok(Exchange { command, sent, received: origin.elapsed(), answer })
        })
        .collect::<Result<Vec<_>, String>>()?;
    Ok(Polled { started_at, exchanges })
}

/// A payload, parsed.
enum Reading {
    Mode(ModeReading),
    Qpigs(Qpigs),
    Qpigs2(Qpigs2),
    Qpiws(Qpiws),
    Q1(Q1),
}

/// One answer, judged on its own.
struct Verdict {
    reading: Option<Reading>,
    /// Why this answer makes the cycle invalid, if it does.
    problem: Option<String>,
    /// A timeout, a bad frame or an unparseable payload: an exchange whose data did not survive.
    discarded: bool,
    nak: bool,
}

/// The spec's invalidity rules that a single answer can break.
fn judge(command: Command, answer: &Answer) -> Verdict {
    let fail = |problem: String| Verdict {
        reading: None,
        problem: Some(problem),
        discarded: true,
        nak: false,
    };
    let payload = match answer {
        Answer::Payload(payload) => payload,
        Answer::Nak => {
            return Verdict {
                reading: None,
                problem: Some("answered NAK".to_owned()),
                discarded: false,
                nak: true,
            };
        }
        Answer::TimedOut(after) => return fail(format!("timed out after {after:?}")),
        Answer::BadFrame { error, .. } => return fail(error.clone()),
    };

    let parsed = match command {
        Command::Qmod => parse::parse_qmod(payload).map(Reading::Mode),
        Command::Qpigs => parse::parse_qpigs(payload).map(Reading::Qpigs),
        Command::Qpigs2 => parse::parse_qpigs2(payload).map(Reading::Qpigs2),
        Command::Qpiws => parse::parse_qpiws(payload).map(Reading::Qpiws),
        Command::Q1 => parse::parse_q1(payload).map(Reading::Q1),
        other => Err(format!("{} is not a poll command", other.text())),
    };
    let reading = match parsed {
        Ok(reading) => reading,
        Err(reason) => return fail(format!("unparseable: {reason}")),
    };

    let problem = match &reading {
        Reading::Mode(mode) if mode.code == 'P' => Some("is P (power on)".to_owned()),
        Reading::Qpigs(_) if parse::is_all_zero(payload) => Some("is all zeroes".to_owned()),
        _ => None,
    };
    Verdict { reading: Some(reading), problem, discarded: false, nak: false }
}

/// What one poll sequence amounts to.
#[derive(Debug, Default)]
struct Assessment {
    /// Built from the first answer of each command. Complete whenever `problems` is empty.
    cycle: Cycle,
    /// Why the cycle may not be published, in wire order. Empty means it is valid.
    problems: Vec<String>,
    /// Nothing answered at all: the invalid cycle that also ends the run.
    silent: bool,
    discarded: u64,
    naks: u64,
}

/// Decide a cycle from its exchanges. Pure: the clock and the port are behind it.
fn assess(exchanges: &[Exchange]) -> Assessment {
    let verdicts: Vec<Verdict> =
        exchanges.iter().map(|exchange| judge(exchange.command, &exchange.answer)).collect();

    let problems = verdicts
        .iter()
        .enumerate()
        .filter_map(|(index, verdict)| {
            verdict.problem.as_ref().map(|problem| format!("{} {problem}", label(exchanges, index)))
        })
        .collect();
    let silent = !exchanges.is_empty()
        && exchanges.iter().all(|exchange| matches!(exchange.answer, Answer::TimedOut(_)));
    let discarded = verdicts.iter().filter(|verdict| verdict.discarded).count() as u64;
    let naks = verdicts.iter().filter(|verdict| verdict.nak).count() as u64;

    // The first of each, per the spec. The repeats exist to be checked, not reported.
    let cycle = verdicts.into_iter().filter_map(|verdict| verdict.reading).fold(
        Cycle::default(),
        |cycle, reading| match reading {
            Reading::Mode(mode) if cycle.mode.is_none() => Cycle { mode: Some(mode), ..cycle },
            Reading::Qpigs(qpigs) if cycle.qpigs.is_none() => Cycle { qpigs: Some(qpigs), ..cycle },
            Reading::Qpigs2(qpigs2) if cycle.qpigs2.is_none() => {
                Cycle { qpigs2: Some(qpigs2), ..cycle }
            }
            Reading::Qpiws(qpiws) if cycle.qpiws.is_none() => Cycle { qpiws: Some(qpiws), ..cycle },
            Reading::Q1(q1) if cycle.q1.is_none() => Cycle { q1: Some(q1), ..cycle },
            _ => cycle,
        },
    );

    Assessment { cycle, problems, silent, discarded, naks }
}

/// `QPIGS#2` for the second `QPIGS` of the sequence. A command sent once is just its name.
fn label(exchanges: &[Exchange], index: usize) -> String {
    let command = exchanges[index].command;
    let same = |exchange: &&Exchange| exchange.command == command;
    if exchanges.iter().filter(same).count() < 2 {
        return command.text().to_owned();
    }
    let nth = exchanges[..=index].iter().filter(same).count();
    format!("{}#{nth}", command.text())
}

/// The log lines for an invalid cycle: why, when, and every exchange with its timing.
///
/// Timings are milliseconds from the start of the cycle; the start itself is wall-clock, so a
/// block can be lined up against the records either side of it.
fn describe_invalid(polled: &Polled, problems: &[String]) -> Vec<String> {
    let header = format!(
        "invalid cycle started at {}, not published: {}",
        unix_seconds(polled.started_at),
        problems.join("; ")
    );
    let lines = polled.exchanges.iter().enumerate().map(|(index, exchange)| {
        format!("  {:<8} {}", label(&polled.exchanges, index), describe_answer(exchange))
    });
    std::iter::once(header).chain(lines).collect()
}

/// When a command was sent, when its answer came, and what the answer was.
fn describe_answer(exchange: &Exchange) -> String {
    let sent = exchange.sent.as_millis();
    let at = exchange.received.as_millis();
    match &exchange.answer {
        Answer::Payload(payload) => format!("sent +{sent}ms received +{at}ms {}", render(payload)),
        Answer::Nak => format!("sent +{sent}ms received +{at}ms NAK"),
        Answer::TimedOut(after) => {
            format!("sent +{sent}ms no answer by +{at}ms (timed out after {after:?})")
        }
        Answer::BadFrame { frame, error } => {
            format!("sent +{sent}ms received +{at}ms bad frame ({error}): {}", hex(frame))
        }
    }
}

/// A wall-clock time as unix seconds, to the millisecond.
fn unix_seconds(at: SystemTime) -> String {
    at.duration_since(UNIX_EPOCH)
        .map(|at| format!("{}.{:03}", at.as_secs(), at.subsec_millis()))
        .unwrap_or_else(|_| "before the unix epoch".to_owned())
}

/// A payload as text when it is text, and as hex when it is not -- the case worth seeing exactly.
fn render(payload: &[u8]) -> String {
    if payload.iter().all(|byte| byte.is_ascii_graphic() || *byte == b' ') {
        format!("{:?}", String::from_utf8_lossy(payload))
    } else {
        format!("hex {}", hex(payload))
    }
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|byte| format!("{byte:02x}")).collect::<Vec<_>>().join(" ")
}

/// The five identity commands, whose answers become resource attributes.
fn read_identity<T: Transport>(
    transport: &mut T,
    session: &mut Session,
    timeout: Duration,
) -> Result<Vec<(&'static str, Option<String>)>, String> {
    let mut identity = Vec::new();
    for command in STATIC_COMMANDS {
        let key = match command {
            Command::Qid => "serial_number",
            Command::Qvfw => "firmware",
            Command::Qvfw3 => "firmware_panel",
            Command::Qmn => "model",
            Command::Qgmn => "model_code",
            _ => continue,
        };
        let value = match read_command(transport, session, command, timeout)? {
            Some(payload) => match parse::parse_identity(command.text(), &payload) {
                Ok(text) => Some(text),
                Err(reason) => {
                    eprintln!("inverter-monitoring: discarding {reason}");
                    None
                }
            },
            None => None,
        };
        identity.push((key, value));
    }
    Ok(identity)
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
) -> Result<(SerialPort, Candidate, String), String> {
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
fn connect(options: &Options) -> Result<(SerialPort, Candidate, String), String> {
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
                return Ok((serial, candidate, serial_number));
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
        &session.identity,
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
    let (mut transport, candidate, serial_number) = connect_within(&options, options.discovery_window)?;
    write_remembered(&options.state_dir, &candidate.path_id);

    let mut session = Session {
        device: candidate.path_id,
        tty: candidate.tty,
        connected_at: Instant::now(),
        discarded_frames: 0,
        unsupported_commands: 0,
        identity: vec![("serial_number", Some(serial_number))],
    };
    session.identity = read_identity(&mut transport, &mut session, options.response_timeout)?;

    let mut last_static = Instant::now();
    let started = Instant::now();
    let mut last_valid_pv_watts = None;

    for tick in 0u64.. {
        let polled = poll(&mut transport, options.response_timeout)?;
        let assessment = assess(&polled.exchanges);
        session.discarded_frames += assessment.discarded;
        session.unsupported_commands += assessment.naks;

        if assessment.problems.is_empty() {
            let cycle = Cycle { link: session.link(), ..assessment.cycle };
            let mut records = vec![record::status_record(&cycle)];
            records.extend(record::flag_records(&cycle));
            publish(&options, &resource_attributes(&options, &session), &records);
            last_valid_pv_watts = weak_light::pv_watts(&cycle);
        } else {
            for line in describe_invalid(&polled, &assessment.problems) {
                eprintln!("inverter-monitoring: {line}");
            }
        }

        if assessment.silent {
            return Err(format!("{} answered nothing for a whole cycle", session.device));
        }

        if options.once {
            return Ok(());
        }

        // Re-read the identity commands on schedule. protocol.md says these cannot change while
        // the unit is powered, so in the ordinary case this changes nothing -- its value is that
        // a unit swapped behind the same adapter stops being reported under the old serial
        // number.
        if last_static.elapsed() >= options.static_refresh {
            session.identity =
                read_identity(&mut transport, &mut session, options.response_timeout)?;
            last_static = Instant::now();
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
            identity: Vec::new(),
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

    /// What the deployed unit sends for QPIGS while it restarts.
    fn zeroed(payload: &[u8]) -> Vec<u8> {
        payload.iter().map(|b| if b.is_ascii_digit() { b'0' } else { *b }).collect()
    }

    /// A healthy unit's answers to the whole sequence, in wire order.
    fn healthy() -> Vec<Option<Vec<u8>>> {
        vec![
            Some(build_response(b"B")),
            Some(build_response(QPIGS_SAMPLE)),
            Some(build_response(QPIGS2_SAMPLE)),
            Some(build_response(QPIWS_USUAL)),
            Some(build_response(QPIGS_SAMPLE)),
            Some(build_response(b"B")),
            Some(build_response(Q1_SAMPLE)),
        ]
    }

    /// The healthy answers with the one at `index` -- a position in POLL_SEQUENCE -- replaced.
    fn with_answer(index: usize, reply: Option<Vec<u8>>) -> Vec<Option<Vec<u8>>> {
        let mut replies = healthy();
        replies[index] = reply;
        replies
    }

    fn sequence_requests(cycles: usize) -> Vec<Vec<u8>> {
        (0..cycles).flat_map(|_| POLL_SEQUENCE.iter().map(|c| c.request())).collect()
    }

    fn poll_and_assess(port: &mut FakePort) -> (Polled, Assessment) {
        let polled = poll(port, TIMEOUT).unwrap();
        let assessment = assess(&polled.exchanges);
        (polled, assessment)
    }

    #[test]
    fn the_sequence_repeats_qmod_and_qpigs_and_ends_with_q1() {
        let texts: Vec<&str> = POLL_SEQUENCE.iter().map(|c| c.text()).collect();
        assert_eq!(texts, ["QMOD", "QPIGS", "QPIGS2", "QPIWS", "QPIGS", "QMOD", "Q1"]);
    }

    /// The repeats are there to be checked. What gets published is the first answer of each,
    /// even when the second one differs -- a reading can move in the second between them.
    #[test]
    fn a_healthy_cycle_is_valid_and_built_from_the_first_answers() {
        let later = String::from_utf8(QPIGS_SAMPLE.to_vec()).unwrap().replace("54.20", "53.10");
        let mut replies = with_answer(4, Some(build_response(later.as_bytes())));
        replies[5] = Some(build_response(b"L"));
        let mut port = FakePort::answering(replies);

        let (_, assessment) = poll_and_assess(&mut port);

        assert_eq!(assessment.problems, Vec::<String>::new());
        assert!(!assessment.silent);
        assert_eq!((assessment.discarded, assessment.naks), (0, 0));
        assert_eq!(assessment.cycle.mode.unwrap().code, 'B');
        assert_eq!(assessment.cycle.qpigs.as_ref().unwrap().battery_voltage, 54.2);
        assert_eq!(assessment.cycle.qpigs2.as_ref().unwrap().pv2_charging_power, 1156);
        assert_eq!(assessment.cycle.qpiws.as_ref().unwrap().asserted_count(), 2);
        assert_eq!(assessment.cycle.q1.as_ref().unwrap().fan_speed_percent, 98);
        assert_eq!(port.written, sequence_requests(1));
    }

    /// Every rule in the spec, one at a time, each against an otherwise healthy cycle. The
    /// positions are the ones a restart actually hits: the second QPIGS going to zero is a
    /// restart that began mid-cycle, after the first QPIGS had already answered normally.
    #[test]
    fn each_rule_on_its_own_invalidates_the_cycle() {
        let mut corrupt = build_response(QPIGS_SAMPLE);
        corrupt[10] ^= 0xFF;
        // (position, reply, problem, discarded, naks)
        let cases = [
            (0, Some(build_response(b"P")), "QMOD#1 is P (power on)", 0, 0),
            (5, Some(build_response(b"P")), "QMOD#2 is P (power on)", 0, 0),
            (1, Some(build_response(&zeroed(QPIGS_SAMPLE))), "QPIGS#1 is all zeroes", 0, 0),
            (4, Some(build_response(&zeroed(QPIGS_SAMPLE))), "QPIGS#2 is all zeroes", 0, 0),
            (2, Some(build_response(b"NAK")), "QPIGS2 answered NAK", 0, 1),
            (3, None, "QPIWS timed out after", 1, 0),
            (1, Some(corrupt), "QPIGS#1 CRC mismatch", 1, 0),
            (0, Some(build_response(b"BB")), "QMOD#1 unparseable: QMOD payload is 2 byte(s)", 1, 0),
            (2, Some(build_response(b"05.4 212.5 01156")), "QPIGS2 unparseable:", 1, 0),
            (6, Some(build_response(&[0; 109])), "Q1 unparseable:", 1, 0),
            (6, Some(build_response(b"NAK")), "Q1 answered NAK", 0, 1),
        ];
        for (position, reply, problem, discarded, naks) in cases {
            let mut port = FakePort::answering(with_answer(position, reply));
            let (_, assessment) = poll_and_assess(&mut port);

            assert_eq!(assessment.problems.len(), 1, "{problem}: {:?}", assessment.problems);
            assert!(
                assessment.problems[0].starts_with(problem),
                "expected {problem:?}, got {:?}",
                assessment.problems[0]
            );
            assert!(!assessment.silent, "{problem}: one bad answer is not a silent cycle");
            assert_eq!((assessment.discarded, assessment.naks), (discarded, naks), "{problem}");
            // The rest of the sequence is still sent: the log is only worth having whole.
            assert_eq!(port.written, sequence_requests(1), "{problem}");
        }
    }

    /// The other side of the rules. A mode that is not P is a reading, whatever it is; so is a
    /// QPIWS with no bits set, which on a unit with a grid is simply a good day.
    #[test]
    fn other_modes_and_a_clear_warning_word_are_valid() {
        for code in [b"S", b"D", b"C", b"L", b"Z"] {
            let mut replies = with_answer(0, Some(build_response(code)));
            replies[5] = Some(build_response(code));
            let (_, assessment) = poll_and_assess(&mut FakePort::answering(replies));
            assert_eq!(assessment.problems, Vec::<String>::new(), "mode {code:?}");
        }
        let replies = with_answer(3, Some(build_response(&[b'0'; 36])));
        let (_, assessment) = poll_and_assess(&mut FakePort::answering(replies));
        assert_eq!(assessment.problems, Vec::<String>::new());
    }

    /// What a dawn restart looked like on the deployed unit, all in one cycle. Every problem is
    /// reported, not just the first.
    #[test]
    fn a_restart_reports_every_problem_in_wire_order() {
        let zero = build_response(&zeroed(QPIGS_SAMPLE));
        let replies = vec![
            Some(build_response(b"P")),
            Some(zero.clone()),
            Some(build_response(b"NAK")),
            Some(build_response(&[b'0'; 36])),
            Some(zero),
            None,
            Some(build_response(&[0; 109])),
        ];
        let (_, assessment) = poll_and_assess(&mut FakePort::answering(replies));
        let expected = [
            "QMOD#1 is P (power on)",
            "QPIGS#1 is all zeroes",
            "QPIGS2 answered NAK",
            "QPIGS#2 is all zeroes",
            "QMOD#2 timed out after",
            "Q1 unparseable",
        ];
        assert_eq!(assessment.problems.len(), expected.len(), "{:?}", assessment.problems);
        for (got, want) in assessment.problems.iter().zip(expected) {
            assert!(got.starts_with(want), "expected {want:?}, got {got:?}");
        }
        assert!(!assessment.silent);
    }

    /// A NAK costs its cycle, never the ones after it. The deployed unit NAKs QPIGS2 around a
    /// restart and then answers it again; a producer that remembered the NAK would report pv2 as
    /// null until something restarted it.
    #[test]
    fn a_nak_does_not_latch_the_next_cycles_query() {
        let replies = [with_answer(2, Some(build_response(b"NAK"))), healthy()].concat();
        let mut port = FakePort::answering(replies);

        let (_, first) = poll_and_assess(&mut port);
        assert_eq!(first.problems.len(), 1);
        // A NAK is not a discarded frame: nothing was lost, the unit answered.
        assert_eq!((first.discarded, first.naks), (0, 1));

        let (_, second) = poll_and_assess(&mut port);
        assert_eq!(second.problems, Vec::<String>::new());
        assert_eq!(second.cycle.qpigs2.as_ref().unwrap().pv2_charging_power, 1156);
        assert_eq!(
            port.written,
            sequence_requests(2),
            "QPIGS2 must be sent again on the cycle after its NAK"
        );
    }

    /// The same for the hourly identity re-read: a NAK at connect does not exempt a command
    /// from the refresh.
    #[test]
    fn a_nak_does_not_latch_the_identity_refresh() {
        fn identity(panel: &[u8]) -> Vec<Option<Vec<u8>>> {
            vec![
                Some(build_response(b"92932210103714")),
                Some(build_response(b"VERFW:00072.04")),
                Some(build_response(panel)),
                Some(build_response(b"MKS2-8000")),
                Some(build_response(b"044")),
            ]
        }
        let mut port = FakePort::answering([identity(b"NAK"), identity(b"VERFW:00012.21")].concat());
        let mut session = session();

        let first = read_identity(&mut port, &mut session, TIMEOUT).unwrap();
        assert_eq!(first[2], ("firmware_panel", None));

        let second = read_identity(&mut port, &mut session, TIMEOUT).unwrap();
        assert_eq!(second[2], ("firmware_panel", Some("VERFW:00012.21".to_owned())));
        assert_eq!(
            port.written,
            STATIC_COMMANDS.iter().chain(&STATIC_COMMANDS).map(|c| c.request()).collect::<Vec<_>>(),
            "QVFW3 must be sent again on the refresh after its NAK"
        );
    }

    /// The one invalid cycle that ends the run: nothing answered at all.
    #[test]
    fn a_cycle_where_nothing_answers_is_silent() {
        let (_, assessment) = poll_and_assess(&mut FakePort::answering(vec![None; 7]));
        assert!(assessment.silent);
        assert_eq!(assessment.problems.len(), 7);
        assert_eq!(assessment.discarded, 7);
    }

    /// Anything at all coming back -- even a frame that fails its CRC, even a NAK -- means the
    /// unit is there, and the cycle is merely invalid.
    #[test]
    fn one_answer_of_any_kind_is_not_silence() {
        let mut corrupt = build_response(b"B");
        corrupt[1] ^= 0xFF;
        for answer in [corrupt, build_response(b"NAK"), build_response(b"B")] {
            let mut replies = vec![None; 7];
            replies[0] = Some(answer);
            let (_, assessment) = poll_and_assess(&mut FakePort::answering(replies));
            assert!(!assessment.silent);
            assert!(!assessment.problems.is_empty());
        }
    }

    /// The log block is the evidence for what a restart looks like from the outside, so it must
    /// carry every exchange, its timing, and bytes that are not text as bytes.
    #[test]
    fn an_invalid_cycle_is_described_exchange_by_exchange() {
        let at = |ms: u64| Duration::from_millis(ms);
        let exchange = |command, sent, received, answer| Exchange {
            command,
            sent: at(sent),
            received: at(received),
            answer,
        };
        let polled = Polled {
            started_at: UNIX_EPOCH + Duration::from_millis(1_796_291_325_732),
            exchanges: vec![
                exchange(Command::Qmod, 0, 40, Answer::Payload(b"S".to_vec())),
                exchange(Command::Qpigs, 40, 510, Answer::Payload(QPIGS_SAMPLE.to_vec())),
                exchange(Command::Qpigs2, 510, 580, Answer::Nak),
                exchange(Command::Qpiws, 580, 2580, Answer::TimedOut(at(2000))),
                exchange(
                    Command::Qpigs,
                    2580,
                    3050,
                    Answer::BadFrame { frame: vec![0x28, 0x00, 0x0d], error: "CRC mismatch".into() },
                ),
                exchange(Command::Qmod, 3050, 3090, Answer::Payload(vec![0x00])),
            ],
        };
        let problems = assess(&polled.exchanges).problems;
        let lines = describe_invalid(&polled, &problems);

        assert_eq!(lines.len(), 7, "{lines:#?}");
        assert!(lines[0].starts_with("invalid cycle started at 1796291325.732, not published: "));
        assert!(lines[0].contains("QPIGS2 answered NAK"), "{}", lines[0]);
        assert!(lines[1].contains("QMOD#1") && lines[1].contains("sent +0ms received +40ms \"S\""));
        assert!(lines[2].contains("QPIGS#1") && lines[2].contains("\"000.0 00.0 226.7"));
        assert!(lines[3].contains("sent +510ms received +580ms NAK"), "{}", lines[3]);
        assert!(lines[4].contains("no answer by +2580ms (timed out after 2s)"), "{}", lines[4]);
        assert!(lines[5].contains("bad frame (CRC mismatch): 28 00 0d"), "{}", lines[5]);
        assert!(lines[6].contains("QMOD#2") && lines[6].contains("hex 00"), "{}", lines[6]);
    }

    #[test]
    fn identity_reads_all_five_and_tolerates_a_missing_one() {
        let mut port = FakePort::answering(vec![
            Some(build_response(b"92932210103714")),
            Some(build_response(b"VERFW:00072.04")),
            Some(build_response(b"NAK")),
            Some(build_response(b"MKS2-8000")),
            Some(build_response(b"044")),
        ]);
        let mut session = session();
        let identity = read_identity(&mut port, &mut session, TIMEOUT).unwrap();
        assert_eq!(
            identity,
            vec![
                ("serial_number", Some("92932210103714".to_owned())),
                ("firmware", Some("VERFW:00072.04".to_owned())),
                ("firmware_panel", None),
                ("model", Some("MKS2-8000".to_owned())),
                ("model_code", Some("044".to_owned())),
            ]
        );
    }
}
