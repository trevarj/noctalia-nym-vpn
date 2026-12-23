use std::{
    cell::Cell, future::pending, os::unix::process::ExitStatusExt, process::ExitStatus,
    time::Duration,
};

use prost::Message;
use serde_json::{Value, json};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    sync::mpsc,
    time::sleep,
};
use tokio_stream::wrappers::UnboundedReceiverStream;
use tonic::Status;

use crate::{
    action::{Action, Outcome, restart_result},
    ipc::{Failure, authorize},
    proto::{
        TunnelEvent, TunnelState, VpnServiceConfig,
        tunnel_event::Change,
        tunnel_state::{Offline, State},
    },
    state::{Account, Mode, Snapshot, snapshot},
    watch::{Notice, monitor},
};

fn view(state: State) -> Result<Snapshot, Failure> {
    snapshot(TunnelState { state: Some(state) }, None, Default::default())
}

fn encode(notice: Notice) -> Value {
    serde_json::to_value(notice).unwrap()
}

#[tokio::test]
async fn handshake_distinguishes_denial_from_closed_socket() {
    for (reply, expected) in [
        (Some(2), Err(Failure::Denied)),
        (Some(0), Err(Failure::Unavailable)),
        (None, Err(Failure::Unavailable)),
        (Some(1), Ok(())),
    ] {
        let (mut client, mut peer) = tokio::io::duplex(8);
        let (result, ()) = tokio::join!(authorize(&mut client), async {
            assert_eq!(peer.read_u8().await.unwrap(), 1);
            if let Some(byte) = reply {
                peer.write_u8(byte).await.unwrap();
            }
            peer.shutdown().await.unwrap();
        });
        assert_eq!(result, expected);
    }
}

#[tokio::test(start_paused = true)]
async fn bootstrap_discards_read_invalidated_before_completion_and_stops_on_lag() {
    let (tx, rx) = mpsc::unbounded_channel();
    let reads = Cell::new(0);
    let mut output = Vec::new();
    let result = monitor(
        UnboundedReceiverStream::new(rx),
        async || {
            reads.set(reads.get() + 1);
            if reads.get() == 1 {
                for change in [Change::Tunnel(()), Change::Config(()), Change::Account(())] {
                    tx.send(Ok(TunnelEvent {
                        change: Some(change),
                    }))
                    .unwrap();
                }
                tokio::task::yield_now().await;
                view(State::Connected(Default::default()))
            } else {
                view(State::Disconnected(()))
            }
        },
        |notice| {
            if matches!(notice, Notice::Heartbeat) {
                tx.send(Err(Status::internal("private server detail")))
                    .unwrap();
            }
            output.push(encode(notice));
            Ok(())
        },
    )
    .await;
    assert_eq!(result, Err(Failure::Lost));
    assert_eq!(reads.get(), 2);
    assert_eq!(
        output,
        [
            json!({"type":"snapshot", "state":"disconnected"}),
            json!({"type":"heartbeat"}),
        ]
    );
}

#[tokio::test(start_paused = true)]
async fn idle_watch_rechecks_state_and_stops_at_eof() {
    let (tx, rx) = mpsc::unbounded_channel();
    let mut open = Some(tx);
    let mut output = Vec::new();
    let first = Cell::new(true);
    let result = monitor(
        UnboundedReceiverStream::new(rx),
        async || {
            if first.replace(false) {
                view(State::Offline(Offline { reconnect: true }))
            } else {
                view(State::Disconnected(()))
            }
        },
        |notice| {
            output.push(encode(notice));
            if output.len() == 4 {
                drop(open.take());
            }
            Ok(())
        },
    )
    .await;
    assert_eq!(result, Err(Failure::Lost));
    assert_eq!(
        output,
        [
            json!({"type":"snapshot", "state":"offline", "will_reconnect":true}),
            json!({"type":"heartbeat"}),
            json!({"type":"snapshot", "state":"disconnected"}),
            json!({"type":"heartbeat"}),
        ]
    );
}

#[tokio::test(start_paused = true)]
async fn silent_stall_never_heartbeats_unverified_status() {
    let first = Cell::new(true);
    let mut output = Vec::new();
    let result = monitor(
        tokio_stream::pending(),
        async || {
            if !first.replace(false) {
                pending::<()>().await;
            }
            view(State::Disconnected(()))
        },
        |notice| {
            output.push(encode(notice));
            Ok(())
        },
    )
    .await;
    assert_eq!(result, Err(Failure::Lost));
    assert_eq!(
        output,
        [
            json!({"type":"snapshot", "state":"disconnected"}),
            json!({"type":"heartbeat"}),
        ]
    );
}

// Independently encode the pinned field numbers, including data deliberately
// absent from the projection. All fixture lengths fit a single varint byte.
fn field(tag: u8, data: &[u8]) -> Vec<u8> {
    assert!(data.len() < 128);
    [&[tag * 8 + 2, data.len() as u8][..], data].concat()
}

#[test]
fn actual_tunnel_wins_and_private_wire_fields_never_reach_json() {
    let private = field(1, b"private-identifier");
    let entry = field(1, &[private.clone(), field(2, b"de")].concat());
    let exit = field(2, &field(2, b"US\nsecret"));
    let mixnet = field(4, &field(1, &private));
    let at = field(3, &[8, 42]);
    let wire = field(3, &field(1, &[entry, exit, mixnet, at].concat()));
    let tunnel = TunnelState::decode(wire.as_slice()).unwrap();
    let config = [
        field(1, &field(1, &private)),
        field(2, &field(6, &[])),
        vec![40, 1],
    ]
    .concat();
    let config = VpnServiceConfig::decode(config.as_slice()).unwrap();
    let safe = snapshot(tunnel, Some(config), Default::default()).unwrap();
    assert_eq!(
        encode(Notice::Snapshot(safe)),
        json!({
            "type":"snapshot", "state":"connected", "mode":"mixnet", "entry":"Germany",
            "connected_at":42, "configured_entry":"Specific gateway", "configured_exit":"Automatic"
        })
    );

    let pairing = TunnelEvent::decode(field(7, &private).as_slice()).unwrap();
    assert!(pairing.change.is_none());
    let error = field(5, &[vec![8, 12], field(2, b"private error text")].concat());
    let tunnel = TunnelState::decode(error.as_slice()).unwrap();
    let safe = snapshot(tunnel, None, Default::default()).unwrap();
    assert_eq!(
        encode(Notice::Snapshot(safe)),
        json!({
            "type":"snapshot", "state":"error", "reason":"Subscription inactive"
        })
    );
}

#[test]
fn only_connection_attempts_exceeded_marks_retries_exhausted() {
    for (wire, expected) in [
        (
            field(5, &[8, 28]),
            json!({
                "type":"snapshot", "state":"error", "reason":"Too many connection attempts",
                "retries_exhausted":true
            }),
        ),
        (
            field(5, &[8, 17]),
            json!({"type":"snapshot", "state":"error", "reason":"Internal VPN error"}),
        ),
        (
            field(6, &[8, 1]),
            json!({"type":"snapshot", "state":"offline", "will_reconnect":true}),
        ),
    ] {
        let tunnel = TunnelState::decode(wire.as_slice()).unwrap();
        let safe = snapshot(tunnel, None, Default::default()).unwrap();
        assert_eq!(encode(Notice::Snapshot(safe)), expected);
    }
}

#[test]
fn malformed_and_unknown_cases_do_not_invent_status_or_configured_mode() {
    assert!(TunnelState::decode(&[26, 8, 10][..]).is_err());
    assert!(matches!(
        snapshot(Default::default(), None, Default::default()),
        Err(Failure::Incompatible)
    ));
    let connected = TunnelState::decode(&[26, 0][..]).unwrap();
    let safe = snapshot(connected, Some(Default::default()), Default::default()).unwrap();
    assert_eq!(
        encode(Notice::Snapshot(safe)),
        json!({"type":"snapshot", "state":"connected"})
    );
    let unknown = TunnelState::decode(&[42, 2, 8, 99][..]).unwrap();
    let safe = snapshot(unknown, None, Default::default()).unwrap();
    assert_eq!(
        encode(Notice::Snapshot(safe)),
        json!({"type":"snapshot", "state":"error"})
    );
}

#[test]
fn changed_state_after_authorization_rejects_stale_intent() {
    let connected = || State::Connected(Default::default());
    let connecting = || State::Connecting(Default::default());
    let error = || State::Error(Default::default());
    let offline = |reconnect| State::Offline(Offline { reconnect });
    assert!(Action::Cancel.permits(connecting(), None, None));
    assert!(Action::Cancel.permits(offline(true), None, None));
    assert!(!Action::Cancel.permits(offline(false), None, None));
    assert!(!Action::Cancel.permits(connected(), None, None));
    assert!(!Action::Disconnect.permits(connecting(), None, None));
    assert!(Action::Disconnect.permits(error(), None, None));
    assert!(Action::Connect.permits(error(), Some(Account::Ready), None));
    assert!(!Action::Connect.permits(State::Disconnected(()), Some(Account::SignedOut), None));
    assert!(!Action::Reconnect.permits(connected(), None, None));
    assert!(!Action::Reconnect.permits(error(), Some(Account::Ready), None));
    let mode = Action::Mode(Mode::Mixnet);
    assert!(!mode.permits(connected(), None, Some(Mode::Dvpn)));
    assert!(!mode.permits(State::Disconnected(()), None, Some(Mode::Mixnet)));
    assert!(mode.permits(State::Disconnected(()), None, Some(Mode::Dvpn)));
}

#[tokio::test(start_paused = true)]
async fn restart_timeout_after_queueing_is_not_a_failure_or_permission_denial() {
    let queued = Cell::new(false);
    let outcome = restart_result(async {
        queued.set(true);
        sleep(Duration::from_secs(90)).await;
        Ok(ExitStatus::from_raw(0))
    })
    .await;
    assert!(queued.get());
    assert_eq!(outcome, Outcome::Unknown);
    for (code, expected) in [
        (0, Outcome::Accepted),
        (4, Outcome::Denied),
        (5, Outcome::NotFound),
        (1, Outcome::Failed),
    ] {
        let outcome = restart_result(async { Ok(ExitStatus::from_raw(code << 8)) }).await;
        assert_eq!(outcome, expected);
    }
}
