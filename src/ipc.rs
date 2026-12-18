use std::{io, time::Duration};

use hyper_util::rt::TokioIo;
use serde::Serialize;
use tokio::{
    io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt},
    net::UnixStream,
    time::timeout,
};
use tonic::{Code, Status, transport::Channel};

use crate::proto::nym_vpn_service_client::NymVpnServiceClient;

pub type Client = NymVpnServiceClient<Channel>;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum Failure {
    Denied,
    Unavailable,
    Incompatible,
    Lost,
}

impl From<Status> for Failure {
    fn from(status: Status) -> Self {
        match status.code() {
            Code::PermissionDenied | Code::Unauthenticated => Self::Denied,
            Code::Unimplemented | Code::InvalidArgument => Self::Incompatible,
            _ => Self::Lost,
        }
    }
}

// nym-ipc/src/auth_result.rs: only a status query precedes the HTTP/2 preface.
pub async fn authorize(stream: &mut (impl AsyncRead + AsyncWrite + Unpin)) -> Result<(), Failure> {
    stream.write_u8(1).await.map_err(|_| Failure::Unavailable)?;
    match stream.read_u8().await {
        Ok(1) => Ok(()),
        Ok(0) | Err(_) => Err(Failure::Unavailable),
        Ok(_) => Err(Failure::Denied),
    }
}

pub async fn open() -> Result<Client, Failure> {
    // Leave time for the guard and action RPCs inside Noctalia's 60s budget.
    timeout(Duration::from_secs(45), async {
        let mut socket = UnixStream::connect("/var/run/nym-vpn.sock")
            .await
            .map_err(|e| match e.kind() {
                io::ErrorKind::PermissionDenied => Failure::Denied,
                _ => Failure::Unavailable,
            })?;
        if socket.peer_cred().map_err(|_| Failure::Unavailable)?.uid() != 0 {
            return Err(Failure::Denied);
        }
        authorize(&mut socket).await?;

        // The URI supplies only :authority. Even if tonic attempts to reconnect,
        // the connector owns just this socket and cannot authorize a second one.
        let mut once = Some(TokioIo::new(socket));
        let channel = Channel::from_static("http://localhost")
            .connect_with_connector(tower::service_fn(move |_| {
                std::future::ready(
                    once.take()
                        .ok_or_else(|| io::Error::from(io::ErrorKind::NotConnected)),
                )
            }))
            .await
            .map_err(|_| Failure::Unavailable)?;
        Ok(Client::new(channel).max_decoding_message_size(1024 * 1024))
    })
    .await
    .map_err(|_| Failure::Unavailable)?
}
