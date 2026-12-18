mod action;
mod ipc;
mod state;
mod watch;

mod proto {
    tonic::include_proto!("nym_vpn_service");
}

#[cfg(test)]
#[path = "../tests/helper.rs"]
mod tests;

use std::io::{self, Write};

use serde::Serialize;

fn emit(value: impl Serialize) -> io::Result<()> {
    let mut out = io::stdout().lock();
    serde_json::to_writer(&mut out, &value)?;
    out.write_all(b"\n")?;
    out.flush()
}

#[tokio::main(flavor = "current_thread")]
async fn main() {
    let mut args = std::env::args_os().skip(1);
    let Some(command) = args.next() else {
        std::process::exit(2);
    };
    if args.next().is_some() {
        std::process::exit(2);
    }

    let result = match command.to_str() {
        Some("watch") => {
            use watch::Notice;
            if emit(Notice::Authorizing).is_ok()
                && let Err(reason) = watch::run(emit).await
            {
                let _ = emit(Notice::Unavailable { reason });
            }
            return;
        }
        Some("restart-service") => action::restart().await,
        other => match other.and_then(action::Action::parse) {
            Some(action) => action.request().await,
            None => std::process::exit(2),
        },
    };
    let _ = emit(action::Reply { result });
}
