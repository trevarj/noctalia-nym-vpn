use std::time::{SystemTime, UNIX_EPOCH};

use isocountry::CountryCode;
use serde::Serialize;

use crate::{
    ipc::{Client, Failure},
    proto::{
        AccountControllerState, EstablishConnectionState, GatewayLightInfo, TunnelState,
        VpnServiceConfig, account_controller_state, entry_node, exit_node, tunnel_connection_data,
        tunnel_state::{ActionAfterDisconnect, ErrorStateReason, State},
    },
};

#[derive(Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum Mode {
    Dvpn,
    Mixnet,
}

impl Mode {
    pub fn configured(config: &VpnServiceConfig) -> Self {
        if config.enable_two_hop {
            Self::Dvpn
        } else {
            Self::Mixnet
        }
    }
}

#[derive(PartialEq, Eq, Serialize)]
#[serde(rename_all = "kebab-case")]
pub enum Account {
    Ready,
    SignedOut,
    NotReady,
}

pub fn account(value: AccountControllerState) -> Option<Account> {
    use account_controller_state::State::*;
    Some(match value.state? {
        LoggedOut(()) => Account::SignedOut,
        ReadyToConnect(()) | Decentralised(()) => Account::Ready,
        Syncing(()) | Error(()) | Offline(()) | PendingSubscription(()) => Account::NotReady,
    })
}

// Only fixed labels and ISO table lookups may reach the widget. No raw fields,
// error strings, identifiers or guessed routes, even in a partial response.
#[derive(Serialize)]
pub struct Snapshot {
    state: &'static str,
    #[serde(skip_serializing_if = "Option::is_none")]
    account: Option<Account>,
    #[serde(skip_serializing_if = "Option::is_none")]
    mode: Option<Mode>,
    #[serde(skip_serializing_if = "Option::is_none")]
    entry: Option<&'static str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    exit: Option<&'static str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    configured_entry: Option<&'static str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    configured_exit: Option<&'static str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    connected_at: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    phase: Option<&'static str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    reason: Option<&'static str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    retries_exhausted: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    will_reconnect: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    reconnecting: Option<bool>,
}

fn country(code: &str) -> Option<&'static str> {
    let mut letters: [u8; 2] = code.as_bytes().try_into().ok()?;
    letters.make_ascii_uppercase();
    let code = CountryCode::for_alpha2(str::from_utf8(&letters).ok()?).ok()?;
    Some(match code {
        CountryCode::GBR => "United Kingdom",
        CountryCode::USA => "United States",
        CountryCode::KOR => "South Korea",
        CountryCode::RUS => "Russia",
        CountryCode::VNM => "Vietnam",
        CountryCode::TWN => "Taiwan",
        _ => code.name(),
    })
}

fn gateway(value: GatewayLightInfo) -> Option<&'static str> {
    country(&value.country_code?)
}

fn entry(choice: entry_node::Choice) -> Option<&'static str> {
    use entry_node::Choice::*;
    match choice {
        Country(value) => country(&value.code),
        Automatic(()) => Some("Automatic"),
        Random(()) => Some("Random"),
        Gateway(()) => Some("Specific gateway"),
        Region(()) => Some("Specific region"),
    }
}

fn exit(choice: exit_node::Choice) -> Option<&'static str> {
    use exit_node::Choice::*;
    match choice {
        Country(value) => country(&value.code),
        Automatic(()) => Some("Automatic"),
        Random(()) => Some("Random"),
        Gateway(()) => Some("Specific gateway"),
        Region(()) => Some("Specific region"),
        Address(()) => Some("Specific address"),
    }
}

fn phase(value: i32) -> Option<&'static str> {
    use EstablishConnectionState::*;
    Some(match EstablishConnectionState::try_from(value).ok()? {
        ResolvingApiAddresses => return None,
        AwaitingAccountReadiness => "checking-account",
        AwaitingCredentialsAvailability => "waiting-for-credentials",
        RefreshingGateways | SelectingGateways => "choosing-gateways",
        RegisteringWithGateways => "registering",
        ConnectingTunnel => "starting-tunnel",
    })
}

fn reason(value: ErrorStateReason) -> &'static str {
    use ErrorStateReason::*;
    match value {
        SetFirewallPolicy => "Firewall setup failed",
        SetRouting => "Route setup failed",
        SetDns | SetLocalDnsResolverConfig => "DNS setup failed",
        TunDevice => "Tunnel device unavailable",
        TunnelProvider => "Tunnel provider failed",
        Ipv6Unavailable => "IPv6 unavailable",
        SameEntryAndExitGateway => "Entry and exit must differ",
        PerformantEntryGatewayUnavailable
        | InvalidEntryGatewayCountry
        | InvalidEntryGatewayIdentity => "No matching entry gateway",
        PerformantExitGatewayUnavailable
        | InvalidExitGatewayCountry
        | InvalidExitGatewayIdentity => "No matching exit gateway",
        CredentialWastedOnEntryGateway | CredentialWastedOnExitGateway => "Gateway login failed",
        BandwidthExceeded => "Bandwidth limit reached",
        InactiveSubscription => "Subscription inactive",
        InactiveAccount => "Account inactive",
        MaxDevicesReached => "Device limit reached",
        DeviceLoggedOut => "Device signed out",
        NeedFullDiskPermissions => "Disk access required",
        SplitTunnel => "Split tunnel setup failed",
        NeedsRelaxedIndependenceCriteria => "No independent gateway pair",
        CredentialFetchingFailed | NoCredentialAvailable => "Credentials unavailable",
        NeedsDeviceLocation => "Device location required",
        ConnectionAttemptsExceeded => "Too many connection attempts",
        EntryGatewayHasNoBridge => "No bridge at entry gateway",
        Internal => "Internal VPN error",
    }
}

pub fn snapshot(
    tunnel: TunnelState,
    config: Option<VpnServiceConfig>,
    status: AccountControllerState,
) -> Result<Snapshot, Failure> {
    let mode = config.as_ref().map(Mode::configured);
    let config = config.unwrap_or_default();
    let mut view = Snapshot {
        state: "disconnected",
        account: account(status),
        mode,
        configured_entry: config
            .entry_point
            .and_then(|node| node.choice)
            .and_then(entry),
        configured_exit: config
            .exit_point
            .and_then(|node| node.choice)
            .and_then(exit),
        entry: None,
        exit: None,
        connected_at: None,
        phase: None,
        reason: None,
        retries_exhausted: None,
        will_reconnect: None,
        reconnecting: None,
    };
    match tunnel.state.ok_or(Failure::Incompatible)? {
        State::Disconnected(()) => {}
        State::Connecting(info) => {
            view.state = "connecting";
            view.phase = phase(info.state);
        }
        State::Connected(info) => {
            use tunnel_connection_data::State::*;
            view.state = "connected";
            let data = info.connection_data.unwrap_or_default();
            view.mode = data.tunnel.and_then(|t| t.state).map(|mode| match mode {
                Wireguard(()) => Mode::Dvpn,
                Mixnet(()) => Mode::Mixnet,
            });
            view.entry = data.entry_gateway.and_then(gateway);
            view.exit = data.exit_gateway.and_then(gateway);
            view.connected_at = data.connected_at.and_then(|at| {
                let now = SystemTime::now().duration_since(UNIX_EPOCH).ok()?.as_secs();
                (at.seconds > 0
                    && at.seconds as u64 <= now
                    && (0..1_000_000_000).contains(&at.nanos))
                .then_some(at.seconds)
            });
        }
        State::Disconnecting(info) => {
            view.state = "disconnecting";
            view.reconnecting = ActionAfterDisconnect::try_from(info.after_disconnect)
                .ok()
                .map(|action| action == ActionAfterDisconnect::Reconnect);
        }
        State::Offline(info) => {
            view.state = "offline";
            view.will_reconnect = Some(info.reconnect);
        }
        State::Error(info) => {
            view.state = "error";
            if let Ok(value) = ErrorStateReason::try_from(info.reason) {
                view.reason = Some(reason(value));
                view.retries_exhausted =
                    (value == ErrorStateReason::ConnectionAttemptsExceeded).then_some(true);
            }
        }
    }
    Ok(view)
}

pub async fn refresh(client: &mut Client) -> Result<Snapshot, Failure> {
    let config = client.get_config(()).await?.into_inner().config;
    let status = client.get_account_state(()).await?.into_inner();
    let tunnel = client.get_tunnel_state(()).await?.into_inner();
    snapshot(tunnel, config, status)
}
