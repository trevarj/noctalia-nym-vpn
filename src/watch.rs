use std::{
    io,
    time::{Duration, SystemTime},
};

use serde::Serialize;
use tokio::time::{sleep, timeout};
use tokio_stream::{Stream, StreamExt};
use tonic::Status;

use crate::{
    ipc::{self, Failure},
    proto::TunnelEvent,
    state::{self, Snapshot},
};

#[derive(Serialize)]
#[serde(tag = "type", rename_all = "lowercase")]
pub enum Notice {
    Authorizing,
    Snapshot(Snapshot),
    Heartbeat,
    Unavailable { reason: Failure },
}

const PERIOD: Duration = Duration::from_secs(2);
const MAX_GAP: Duration = Duration::from_secs(4);

type Event = Result<TunnelEvent, Status>;

async fn changed(events: &mut (impl Stream<Item = Event> + Unpin)) -> Result<(), Failure> {
    while let Some(event) = events.next().await {
        if event?.change.is_some() {
            return Ok(());
        }
    }
    Err(Failure::Lost)
}

pub async fn monitor(
    mut events: impl Stream<Item = Event> + Unpin,
    mut refresh: impl AsyncFnMut() -> Result<Snapshot, Failure>,
    mut emit: impl FnMut(Notice) -> io::Result<()>,
) -> Result<(), Failure> {
    let mut first = true;
    loop {
        let view = timeout(MAX_GAP, async {
            if !first {
                tokio::select! {
                    result = changed(&mut events) => result?,
                    _ = sleep(PERIOD) => {}
                }
            }
            loop {
                let mut dirty = false;
                let started = SystemTime::now();
                let read = refresh();
                tokio::pin!(read);
                let view = loop {
                    // Drain even during bootstrap. No sequence numbers or replay:
                    // a queued invalidation wins over a simultaneously ready read.
                    tokio::select! {
                        biased;
                        result = changed(&mut events) => {
                            result?;
                            dirty = true;
                        }
                        result = &mut read => break result?,
                    }
                };
                // Tokio's monotonic clock can pause over suspend. Never publish
                // a read spanning a long sleep or a backwards wall-clock change.
                if !dirty && started.elapsed().is_ok_and(|age| age < MAX_GAP) {
                    break Ok::<_, Failure>(view);
                }
            }
        })
        .await
        .map_err(|_| Failure::Lost)??;
        first = false;
        if emit(Notice::Snapshot(view)).is_err() || emit(Notice::Heartbeat).is_err() {
            return Ok(());
        }
    }
}

pub async fn run(emit: impl FnMut(Notice) -> io::Result<()>) -> Result<(), Failure> {
    let mut client = ipc::open().await?;
    let events = timeout(PERIOD, client.listen_to_events(()))
        .await
        .map_err(|_| Failure::Lost)??
        .into_inner();
    monitor(events, async || state::refresh(&mut client).await, emit).await
}
