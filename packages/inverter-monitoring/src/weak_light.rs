//! Weak-light probing. **Temporary**: it exists to find out how the unit's answers change around
//! dawn and dusk, and goes away once that is known. To remove it, delete this file, its `mod` line,
//! its block in `main::run` and `Command::Qpgs0`.
//!
//! The deployed unit restarts itself when PV is too weak to hold it up. A cycle a minute catches
//! single moments of that, never the sequence. So while PV is weak, the time between two cycles is
//! filled with commands, in random order so that no answer is always seen in the wake of the same
//! other one. The answers go to the log and nowhere else: not to the published measurements, and
//! not to the link counters.
//!
//! After a restart `QPIWS` still answers all zeroes for a moment when `QMOD` and `QPIGS` are back
//! to normal, and nothing in the answer gives that away. Two open questions: how long after `QPIGS`
//! it fills in, and whether `QPGS0` does so before it or after it. The serial number in `QPGS0` is
//! all zeroes until then, so it could tell when `QPIWS` can be trusted.

use std::time::{Duration, Instant, SystemTime};

use crate::discover::shuffle;
use crate::port::Transport;
use crate::protocol::Command;
use crate::record::Cycle;
use crate::{describe_answer, exchange, shuffle_seed, unix_seconds, Exchange, Polled};

/// Total PV power below which the light counts as weak.
const WEAK_PV_WATTS: i64 = 50;

/// No probe is sent this close to the next cycle. Longer than the response timeout, so a last
/// probe that is never answered is still given up on before the cycle is due.
const STOP_BEFORE: Duration = Duration::from_secs(3);

/// Sent in every round. Besides the two in question, `QMOD` and `QPIGS`, which recover first and
/// so give each restart a start to measure from.
const ROUND: [Command; 4] = [Command::Qmod, Command::Qpigs, Command::Qpiws, Command::Qpgs0];

/// Total PV power of a cycle, over both strings. A valid cycle always has both.
pub fn pv_watts(cycle: &Cycle) -> Option<i64> {
    Some(cycle.qpigs.as_ref()?.pv1_charging_power + cycle.qpigs2.as_ref()?.pv2_charging_power)
}

/// Whether to probe, given the PV power of the last valid cycle. Without one there is no telling
/// how strong the light is, and a unit that has yet to give a valid answer is worth watching.
pub fn active(last_valid_pv_watts: Option<i64>) -> bool {
    last_valid_pv_watts.is_none_or(|watts| watts < WEAK_PV_WATTS)
}

/// The commands to send: round after round, each in an order of its own, for as long as they are
/// asked for.
fn rounds(mut next_seed: impl FnMut() -> u64) -> impl Iterator<Item = Command> {
    std::iter::repeat_with(move || shuffle(ROUND.to_vec(), next_seed())).flatten()
}

/// Probe until the next cycle is near, and return everything that came back.
///
/// A port failure is returned beside the answers rather than instead of them: it ends the run, and
/// what was collected up to then has to be logged first.
pub fn run<T: Transport>(
    transport: &mut T,
    timeout: Duration,
    next_cycle: Instant,
) -> (Polled, Result<(), String>) {
    let started_at = SystemTime::now();
    let origin = Instant::now();
    let mut exchanges = Vec::new();
    let mut outcome = Ok(());

    // No pause in between: the line is half-duplex, and the cycles do not pause either.
    for command in rounds(shuffle_seed) {
        let now = Instant::now();
        if now + STOP_BEFORE >= next_cycle {
            break;
        }
        match exchange(transport, command, timeout) {
            Ok(answer) => exchanges.push(Exchange {
                command,
                sent: now - origin,
                received: origin.elapsed(),
                answer,
            }),
            Err(error) => {
                outcome = Err(error);
                break;
            }
        }
    }

    (Polled { started_at, exchanges }, outcome)
}

/// Everything one [`run`] collected, as a single line. `None` if it had no time to send anything.
///
/// One line because the journal stores one entry per line, and on the deployed host's SD card
/// it is the number of entries that costs, not their length.
pub fn describe(probes: &Polled) -> Option<String> {
    if probes.exchanges.is_empty() {
        return None;
    }
    let answers: Vec<String> = probes
        .exchanges
        .iter()
        .map(|exchange| format!("{} {}", exchange.command.text(), describe_answer(exchange)))
        .collect();
    Some(format!(
        "weak-light probes started at {}: {}",
        unix_seconds(probes.started_at),
        answers.join("; ")
    ))
}

#[cfg(test)]
mod tests {
    use std::collections::{BTreeMap, BTreeSet};
    use std::time::UNIX_EPOCH;

    use super::*;
    use crate::discover::fake::FakePort;
    use crate::protocol::build_response;
    use crate::Answer;

    const TIMEOUT: Duration = Duration::from_millis(1);

    /// Answers from a script, and then the adapter is gone.
    struct VanishingPort(FakePort);

    impl Transport for VanishingPort {
        fn write_request(&mut self, data: &[u8]) -> std::io::Result<()> {
            if self.0.replies.is_empty() {
                return Err(std::io::Error::other("the adapter is gone"));
            }
            self.0.write_request(data)
        }

        fn read_frame(&mut self, timeout: Duration) -> std::io::Result<Option<Vec<u8>>> {
            self.0.read_frame(timeout)
        }

        fn listen(&mut self, window: Duration) -> std::io::Result<usize> {
            self.0.listen(window)
        }
    }

    #[test]
    fn probing_is_for_weak_light_and_for_not_knowing() {
        assert!(active(None));
        assert!(active(Some(0)));
        assert!(active(Some(49)));
        assert!(!active(Some(50)));
        assert!(!active(Some(2975)));
    }

    #[test]
    fn pv_power_is_the_sum_of_both_strings() {
        let qpigs = crate::parse::parse_qpigs(
            b"000.0 00.0 226.7 50.0 0997 0825 012 429 54.20 041 080 0062 09.2 196.4 00.00 00000 00010110 00 00 00020 010",
        )
        .unwrap();
        let qpigs2 = crate::parse::parse_qpigs2(b"00.1 212.5 00029 ").unwrap();
        let cycle = Cycle { qpigs: Some(qpigs), qpigs2: Some(qpigs2), ..Cycle::default() };
        assert_eq!(pv_watts(&cycle), Some(49));
        assert_eq!(pv_watts(&Cycle::default()), None);
    }

    /// Over enough rounds every order turns up, none of them much more than the others.
    #[test]
    fn each_round_is_the_same_commands_in_an_order_of_its_own() {
        const ORDERS: usize = 24;
        const ROUNDS: usize = ORDERS * 200;
        // Seeds as the clock would give them, in nanoseconds: the rounds are a bit under a second
        // and a half apart.
        let mut seeds = (0..).map(|round: u64| 1_798_560_224_102_345_678 + round * 1_400_123_457);
        let sent: Vec<Command> =
            rounds(move || seeds.next().unwrap()).take(ROUNDS * ROUND.len()).collect();

        let mut orders: BTreeMap<&[Command], usize> = BTreeMap::new();
        for round in sent.chunks(ROUND.len()) {
            assert_eq!(BTreeSet::from_iter(round), BTreeSet::from_iter(&ROUND), "{round:?}");
            *orders.entry(round).or_default() += 1;
        }
        assert_eq!(orders.len(), ORDERS);
        let even = ROUNDS / ORDERS;
        assert!(orders.values().all(|n| (even / 2..even * 2).contains(n)), "{orders:?}");
    }

    #[test]
    fn it_takes_one_answer_at_a_time_and_stops_ahead_of_the_next_cycle() {
        let window = Duration::from_millis(50);
        let mut port = FakePort::answering(vec![]);
        let (probes, outcome) = run(&mut port, TIMEOUT, Instant::now() + STOP_BEFORE + window);

        assert_eq!(outcome, Ok(()));
        assert!(!probes.exchanges.is_empty());
        assert_eq!(port.written.len(), probes.exchanges.len());
        assert!(probes.exchanges.iter().all(|probe| probe.sent < window), "{probes:?}");
        for pair in probes.exchanges.windows(2) {
            assert!(pair[1].sent >= pair[0].received, "{pair:?}");
        }
    }

    #[test]
    fn with_the_next_cycle_too_near_nothing_is_sent_or_logged() {
        let mut port = FakePort::answering(vec![]);
        let (probes, outcome) = run(&mut port, TIMEOUT, Instant::now() + STOP_BEFORE);
        assert_eq!(outcome, Ok(()));
        assert!(port.written.is_empty());
        assert_eq!(describe(&probes), None);
    }

    /// Nothing the unit says, or fails to say, ends the probing. Losing the port does, and then
    /// what was collected so far still comes back to be logged.
    #[test]
    fn only_a_lost_port_stops_it_and_the_answers_survive_that() {
        let mut corrupt = build_response(b"B");
        corrupt[1] ^= 0xFF;
        let mut port = VanishingPort(FakePort::answering(vec![
            Some(build_response(b"NAK")),
            None,
            Some(corrupt),
            Some(build_response(b"B")),
        ]));
        let (probes, outcome) =
            run(&mut port, TIMEOUT, Instant::now() + Duration::from_secs(600));

        assert!(outcome.unwrap_err().contains("the adapter is gone"));
        let answers: Vec<&Answer> = probes.exchanges.iter().map(|probe| &probe.answer).collect();
        assert!(
            matches!(
                answers[..],
                [Answer::Nak, Answer::TimedOut(_), Answer::BadFrame { .. }, Answer::Payload(_)]
            ),
            "{answers:?}"
        );
    }

    #[test]
    fn every_answer_is_on_one_line_with_its_times() {
        let at = Duration::from_millis;
        let probe = |command, sent, received, answer| Exchange {
            command,
            sent: at(sent),
            received: at(received),
            answer,
        };
        let probes = Polled {
            started_at: UNIX_EPOCH + at(1_798_560_224_102),
            exchanges: vec![
                probe(Command::Qpiws, 100, 308, Answer::Payload(b"000001".to_vec())),
                probe(Command::Qpigs2, 408, 488, Answer::Nak),
                probe(Command::Qmod, 588, 2590, Answer::TimedOut(at(2000))),
                probe(
                    Command::Qpigs,
                    2690,
                    3186,
                    Answer::BadFrame { frame: vec![0x28, 0x0a, 0x0d], error: "CRC mismatch".into() },
                ),
                probe(Command::Qmod, 3286, 3349, Answer::Payload(b"\n".to_vec())),
            ],
        };
        assert_eq!(
            describe(&probes).unwrap(),
            "weak-light probes started at 1798560224.102: \
             QPIWS sent +100ms received +308ms \"000001\"; \
             QPIGS2 sent +408ms received +488ms NAK; \
             QMOD sent +588ms no answer by +2590ms (timed out after 2s); \
             QPIGS sent +2690ms received +3186ms bad frame (CRC mismatch): 28 0a 0d; \
             QMOD sent +3286ms received +3349ms hex 0a"
        );
    }
}
