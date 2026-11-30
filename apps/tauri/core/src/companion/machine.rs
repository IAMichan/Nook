//! Another computer as a machine for sessions, reached through Nook instead of Tailscale or an open port
//! (docs/WORKSPACE-AGENTS.md, "A Nook computer as a machine").
//!
//! The computer that runs the sessions (Windows with WSL, or Linux) shows a machine code (`nook://machine?…`). The
//! computer you work on pairs with it like a phone does (`hello` proves the key), then asks `machine` with its SSH public
//! key, which the other side adds to the login there. From then on every SSH connection to that machine goes through a
//! tunnel: a companion connection (straight to the computer, or through the relay) whose first request is `tunnel`;
//! after its answer the connection carries SSH's own bytes, which are encrypted and authenticated by SSH itself.
//!
//! This is the side that asks; `CompanionServer` answers (`MachineHost`). The Mac has its own copy (`MachineTunnels`).

use super::client::{open_frame, sealed_frame, ClientError, HostResolver};
use super::models::{
    CompanionEndpoint, CompanionError, CompanionOp, CompanionRequest, CompanionResponse, FrameReader, MachineDigest, PairingLink,
};
use super::transport::{self, Conn, Route};

/// How long one route may take to answer `tunnel` (opening the SSH server there can start WSL first).
const TUNNEL_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(40);

/// Every way to the machine: the code's address and alternates, the addresses it reported since, and the relay last.
pub fn routes(link: &PairingLink, endpoints: &[CompanionEndpoint]) -> Vec<Route> {
    let mut out: Vec<Route> = Vec::new();
    let mut push = |r: Route| {
        if !out.contains(&r) {
            out.push(r);
        }
    };
    push(Route::Direct { host: link.host.clone(), port: link.port });
    for a in &link.alternates {
        push(Route::Direct { host: a.clone(), port: link.port });
    }
    for e in endpoints {
        push(Route::Direct { host: e.host.clone(), port: e.port });
    }
    if let Some(relay) = &link.relay {
        push(Route::Relay { relay: relay.clone(), room: transport::relay_room(&link.key) });
    }
    out
}

/// Why the machine said no, in words (`message` of its answer: "unsupported", or what failed there).
#[derive(Debug, Clone, PartialEq)]
pub enum MachineError {
    Client(ClientError),
    Refused {
        error: CompanionError,
        message: Option<String>,
    },
    /// Not a machine code (a phone's `nook://pair`).
    NotAMachineCode,
}

impl std::fmt::Display for MachineError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            MachineError::Client(e) => write!(f, "{e}"),
            MachineError::Refused { message: Some(m), .. } if m == "unsupported" => {
                write!(f, "That computer cannot run sessions for another one.")
            }
            MachineError::Refused { message: Some(m), .. } => write!(f, "{m}"),
            MachineError::Refused { error, .. } => write!(f, "The computer refused ({error:?})."),
            MachineError::NotAMachineCode => write!(f, "That is not a machine code."),
        }
    }
}

impl From<ClientError> for MachineError {
    fn from(e: ClientError) -> Self {
        MachineError::Client(e)
    }
}

fn refused(r: &CompanionResponse) -> MachineError {
    MachineError::Refused { error: r.error.unwrap_or(CompanionError::Failed), message: r.message.clone() }
}

/// What pairing with a machine code learned.
#[derive(Debug, Clone, PartialEq)]
pub struct Paired {
    pub machine: MachineDigest,
    pub endpoints: Vec<CompanionEndpoint>,
    pub relay: Option<String>,
}

/// Pairs with a machine code as `name` and lets `ssh_key` (an OpenSSH public key line) log in there.
pub async fn pair(link: &PairingLink, name: &str, ssh_key: &str, resolver: &dyn HostResolver) -> Result<Paired, MachineError> {
    if !link.machine {
        return Err(MachineError::NotAMachineCode);
    }
    let routes = routes(link, &[]);
    let hello = CompanionRequest { text: Some(name.into()), ..CompanionRequest::new(CompanionOp::Hello) };
    let (said, route) = super::client::request(link, &routes, &hello, None, resolver).await?;
    if !said.ok {
        return Err(refused(&said));
    }
    let ask = CompanionRequest { text: Some(ssh_key.trim().into()), ..CompanionRequest::new(CompanionOp::Machine) };
    let (answer, _) = super::client::request(link, &[route], &ask, None, resolver).await?;
    let machine = answer.machine.clone().filter(|_| answer.ok).ok_or_else(|| refused(&answer))?;
    Ok(Paired { machine, endpoints: said.endpoints.unwrap_or_default(), relay: said.relay.filter(|r| !r.is_empty()) })
}

/// Asks the machine how it is now (who logs in, whether it is ready, which agents it has).
pub async fn describe(link: &PairingLink, routes: &[Route], resolver: &dyn HostResolver) -> Result<MachineDigest, MachineError> {
    let ask = CompanionRequest::new(CompanionOp::Machine);
    let (answer, _) = super::client::request(link, routes, &ask, None, resolver).await?;
    answer.machine.clone().filter(|_| answer.ok).ok_or_else(|| refused(&answer))
}

/// Opens a tunnel over the first route that takes one. Returns the connection, the bytes that already came after the
/// answer (the SSH server speaks first), and the route.
pub async fn open_tunnel(
    link: &PairingLink,
    routes: &[Route],
    resolver: &dyn HostResolver,
) -> Result<(Conn, Vec<u8>, Route), MachineError> {
    let mut last = MachineError::Client(ClientError::Unreachable(link.host.clone()));
    for route in routes {
        let mut conn = match transport::connect(route, resolver).await {
            Ok(c) => c,
            Err(e) => {
                last = e.into();
                continue;
            }
        };
        match tokio::time::timeout(TUNNEL_TIMEOUT, ask_tunnel(&mut conn, link)).await {
            Ok(Ok(rest)) => return Ok((conn, rest, route.clone())),
            Ok(Err(MachineError::Client(e))) if e.is_unreachable() => last = e.into(),
            Ok(Err(e)) => return Err(e),
            Err(_) => last = ClientError::Timeout.into(),
        }
    }
    Err(last)
}

async fn ask_tunnel(conn: &mut Conn, link: &PairingLink) -> Result<Vec<u8>, MachineError> {
    let request = CompanionRequest::new(CompanionOp::Tunnel);
    conn.send(&sealed_frame(link, &request, None)?).await?;
    let mut reader = FrameReader::default();
    loop {
        let bytes = conn.recv().await?;
        // Only the answer is a frame: the SSH server may speak right after it, in the same bytes.
        let frame = reader.first_frame(&bytes);
        if reader.overflowed() {
            return Err(ClientError::BadResponse.into());
        }
        if let Some(frame) = frame {
            let response: CompanionResponse = open_frame(link, &frame)?;
            if response.id != request.id {
                return Err(ClientError::BadResponse.into());
            }
            if !response.ok {
                return Err(refused(&response));
            }
            // Whatever followed is the tunnel's.
            return Ok(reader.take_rest());
        }
    }
}
