use std::{process::Stdio, time::Duration};

use serde::Serialize;
use tokio::{process::Command, time::timeout};
use tonic::Code;

use crate::{
    ipc::{self, Client, Failure},
    proto::{BoolValue, tunnel_state::State},
    state::{self, Account, Mode},
};

#[derive(Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "kebab-case")]
pub enum Outcome {
    Accepted,
    Denied,
    Unavailable,
    Rejected,
    Failed,
    NotFound,
    Unknown,
}

#[derive(Serialize)]
pub struct Reply {
    pub result: Outcome,
}

impl From<Failure> for Outcome {
    fn from(error: Failure) -> Self {
        match error {
            Failure::Denied => Self::Denied,
            Failure::Unavailable | Failure::Incompatible | Failure::Lost => Self::Unavailable,
        }
    }
}

#[derive(Clone, Copy)]
pub enum Action {
    Connect,
    Disconnect,
    Cancel,
    Reconnect,
    Mode(Mode),
}

impl Action {
    pub fn parse(name: &str) -> Option<Self> {
        Some(match name {
            "connect" => Self::Connect,
            "disconnect" => Self::Disconnect,
            "cancel" => Self::Cancel,
            "reconnect" => Self::Reconnect,
            "mode-dvpn" => Self::Mode(Mode::Dvpn),
            "mode-mixnet" => Self::Mode(Mode::Mixnet),
            _ => return None,
        })
    }

    pub fn permits(self, tunnel: State, account: Option<Account>, mode: Option<Mode>) -> bool {
        match self {
            Self::Connect => {
                matches!(tunnel, State::Disconnected(()) | State::Error(_))
                    && account == Some(Account::Ready)
            }
            Self::Disconnect => matches!(tunnel, State::Connected(_) | State::Error(_)),
            Self::Cancel => {
                matches!(tunnel, State::Connecting(_))
                    || matches!(tunnel, State::Offline(info) if info.reconnect)
            }
            Self::Reconnect => {
                matches!(tunnel, State::Connected(_)) && account == Some(Account::Ready)
            }
            Self::Mode(target) => {
                matches!(tunnel, State::Disconnected(())) && mode.is_some_and(|m| m != target)
            }
        }
    }

    async fn check(self, client: &mut Client) -> Result<bool, Failure> {
        let account = if matches!(self, Self::Connect | Self::Reconnect) {
            state::account(client.get_account_state(()).await?.into_inner())
        } else {
            None
        };
        let mode = if matches!(self, Self::Mode(_)) {
            let config = client.get_config(()).await?.into_inner();
            config.config.as_ref().map(Mode::configured)
        } else {
            None
        };
        // Last read after authorization. Nym has no atomic check-and-set RPC.
        let tunnel = client.get_tunnel_state(()).await?.into_inner();
        Ok(self.permits(tunnel.state.ok_or(Failure::Incompatible)?, account, mode))
    }

    async fn send(self, client: &mut Client) -> Result<bool, tonic::Status> {
        let response = match self {
            Self::Connect => client.connect_tunnel(()).await?,
            Self::Disconnect | Self::Cancel => client.disconnect_tunnel(()).await?,
            Self::Reconnect => client.reconnect_tunnel(()).await?,
            Self::Mode(target) => {
                client
                    .set_enable_two_hop(BoolValue {
                        value: target == Mode::Dvpn,
                    })
                    .await?;
                return Ok(true);
            }
        };
        Ok(response.into_inner().value)
    }

    pub async fn request(self) -> Outcome {
        let mut client = match ipc::open().await {
            Ok(client) => client,
            Err(failure) => return failure.into(),
        };
        match timeout(Duration::from_secs(3), self.check(&mut client)).await {
            Ok(Ok(true)) => {}
            Ok(Ok(false)) => return Outcome::Rejected,
            Ok(Err(failure)) => return failure.into(),
            Err(_) => return Outcome::Unavailable,
        }
        match timeout(Duration::from_secs(5), self.send(&mut client)).await {
            Ok(Ok(true)) => Outcome::Accepted,
            Ok(Ok(false)) => Outcome::Rejected,
            Ok(Err(status)) => match status.code() {
                Code::PermissionDenied | Code::Unauthenticated => Outcome::Denied,
                Code::InvalidArgument | Code::FailedPrecondition => Outcome::Rejected,
                Code::Unimplemented => Outcome::Unavailable,
                _ => Outcome::Unknown,
            },
            Err(_) => Outcome::Unknown,
        }
    }
}

pub async fn restart_result(
    job: impl Future<Output = std::io::Result<std::process::ExitStatus>>,
) -> Outcome {
    // Killing systemctl cannot retract a job already handed to the manager.
    match timeout(Duration::from_secs(54), job).await {
        Ok(Ok(status)) => match status.code() {
            Some(0) => Outcome::Accepted,
            Some(4) => Outcome::Denied,
            Some(5) => Outcome::NotFound,
            Some(_) => Outcome::Failed,
            None => Outcome::Unknown,
        },
        Ok(Err(_)) | Err(_) => Outcome::Unknown,
    }
}

pub async fn restart() -> Outcome {
    let Ok(mut child) = Command::new(env!("SYSTEMCTL"))
        .args(["--system", "--no-pager", "restart", "nym-vpnd.service"])
        .env_clear()
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .kill_on_drop(true)
        .spawn()
    else {
        return Outcome::Unavailable;
    };
    restart_result(child.wait()).await
}
