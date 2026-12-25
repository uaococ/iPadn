//! Native installation for iPadn.
//!
//! Talks to this device's own installation service, the one desktop tools
//! reach over USB, through a loopback VPN and a remote pairing file. Unlike a
//! manifest (`itms-services`) install, the system keeps the package's App
//! Store purchase record and replaces an App Store copy in place.
//!
//! On iOS 27 and later the pairing file itself can be made on the device; see
//! [`pairing`].
//!
//! Every entry point takes a JSON request and returns a JSON reply the caller
//! frees with `iPadnNativeFree`; nothing here aborts or unwinds into Swift.

use std::ffi::{CStr, CString, c_char, c_void};
use std::net::{IpAddr, SocketAddr};
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use idevice::Idevice;
use idevice::afc::{AfcClient, opcode::AfcFopenMode};
use idevice::installation_proxy::InstallationProxyClient;
use idevice::pairing_file::PairingFile;
use idevice::remote_pairing::{
    RemotePairingClient, RpPairingFile, RpPairingSocket, connect_tls_psk_tunnel_native,
};
use idevice::rsd::RsdHandshake;
use idevice::services::heartbeat::HeartbeatClient;
use idevice::services::lockdown::LockdownClient;
use idevice::tcp::{adapter::Adapter, handle::AdapterHandle};
use idevice::{IdeviceError, RsdService};
use serde::Deserialize;
use serde_json::{Value as Json, json};
use tokio::io::AsyncReadExt;

mod pairing;

const STAGING_DIRECTORY: &str = "PublicStaging";
const STAGED_PACKAGE: &str = "PublicStaging/ipadn-native.ipa";
const UPLOAD_CHUNK: usize = 1024 * 1024;
const CONNECT_TIMEOUT: Duration = Duration::from_secs(6);
const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(6);
const LOOKUP_TIMEOUT: Duration = Duration::from_secs(30);
const UNINSTALL_TIMEOUT: Duration = Duration::from_secs(60);
const MAX_REPLY: u32 = 64 * 1024 * 1024;

pub const PHASE_CONNECT: i32 = 0;
pub const PHASE_UPLOAD: i32 = 1;
pub const PHASE_INSTALL: i32 = 2;

static CANCELLED: AtomicBool = AtomicBool::new(false);
static CANCEL_NOTIFY: tokio::sync::Notify = tokio::sync::Notify::const_new();

async fn wait_cancelled() {
    while !CANCELLED.load(Ordering::SeqCst) {
        CANCEL_NOTIFY.notified().await;
    }
}

async fn cancellable<T, Fut>(fut: Fut) -> Result<T, Failure>
where
    Fut: std::future::Future<Output = Result<T, Failure>>,
{
    if CANCELLED.load(Ordering::SeqCst) {
        return Err(failure("cancelled", "cancelled"));
    }
    tokio::select! {
        biased;
        _ = wait_cancelled() => Err(failure("cancelled", "cancelled")),
        result = fut => result,
    }
}

pub type ProgressCallback = extern "C" fn(context: *mut c_void, phase: i32, done: u64, total: u64);

#[derive(Clone, Copy)]
struct Progress {
    callback: Option<ProgressCallback>,
    context: *mut c_void,
}
// The caller guarantees `context` outlives the call and may be used from any thread.
unsafe impl Send for Progress {}
unsafe impl Sync for Progress {}

impl Progress {
    fn report(&self, phase: i32, done: u64, total: u64) {
        if let Some(callback) = self.callback {
            callback(self.context, phase, done, total);
        }
    }
}

#[derive(Deserialize)]
pub(crate) struct Request {
    /// Path of the pairing file (RPPairing for `"rsd"`, classic lockdown for `"lockdown"`).
    pairing_file: String,
    /// Target address (`10.7.0.1` for loopback `"rsd"`, `::ffff:<en0_ipv4>` for Wi-Fi/hotspot direct `"lockdown"`).
    host: String,
    /// Port of `_remotepairing._tcp` (`"rsd"`) or `62078` (`"lockdown"`).
    port: u16,
    bundle_id: String,
    /// `"rsd"` (iOS 17.4+ external loopback, default) or `"lockdown"`
    /// (classic pairing over `::ffff:<en0|bridge100_ipv4>:62078`, no loopback).
    #[serde(default)]
    transport: Option<String>,
    #[serde(default)]
    bundle_ids: Option<Vec<String>>,
    #[serde(default)]
    ipa: Option<String>,
    #[serde(default)]
    hostname: Option<String>,
    /// A replacement purchase record (iTunesMetadata.plist, base64). The
    /// system keeps it instead of the package's own; iPadn uses it to mark
    /// the installed version as the newest so the App Store offers no update.
    #[serde(default)]
    metadata: Option<String>,
}

/// A failure tagged with the step it happened in, so the app can explain it.
pub(crate) struct Failure {
    stage: &'static str,
    message: String,
}

pub(crate) fn fail<E: std::fmt::Debug>(stage: &'static str) -> impl FnOnce(E) -> Failure {
    move |error| Failure { stage, message: format!("{error:?}") }
}

pub(crate) fn failure(stage: &'static str, message: impl Into<String>) -> Failure {
    Failure { stage, message: message.into() }
}

enum Session {
    Rsd {
        adapter: AdapterHandle,
        handshake: RsdHandshake,
        developer_mode: Option<bool>,
    },
    Lockdown {
        ip: IpAddr,
        hostname: String,
        lockdown: LockdownClient,
        pairing: PairingFile,
        legacy: bool,
        heartbeat: Option<tokio::task::JoinHandle<()>>,
        developer_mode: Option<bool>,
    },
}

impl Session {
    fn developer_mode(&self) -> Option<bool> {
        match self {
            Session::Rsd { developer_mode, .. } => *developer_mode,
            Session::Lockdown { developer_mode, .. } => *developer_mode,
        }
    }
}

/// Developer Mode as BariStore asks it: lockdown GetValue
/// `com.apple.security.mac.amfi` / `DeveloperModeStatus`.
/// None when the device does not say; never blocks on its own.
async fn developer_mode(lockdown: &mut LockdownClient) -> Option<bool> {
    let value = tokio::time::timeout(
        HANDSHAKE_TIMEOUT,
        lockdown.get_value(
            Some("DeveloperModeStatus"),
            Some("com.apple.security.mac.amfi"),
        ),
    )
    .await
    .ok()?
    .ok()?;
    value.as_boolean()
}

impl Drop for Session {
    fn drop(&mut self) {
        if let Session::Lockdown { heartbeat: Some(handle), .. } = self {
            handle.abort();
        }
    }
}

impl Session {
    async fn open_installation_proxy(&mut self) -> Result<InstallationProxyClient, IdeviceError> {
        match self {
            Session::Rsd { adapter, handshake, .. } => {
                InstallationProxyClient::connect_rsd(adapter, handshake).await
            }
            Session::Lockdown { ip, hostname, lockdown, pairing, legacy, .. } => {
                let idev = open_lockdown_service(
                    lockdown,
                    pairing,
                    *legacy,
                    *ip,
                    hostname,
                    "com.apple.mobile.installation_proxy",
                )
                .await?;
                Ok(InstallationProxyClient::new(idev))
            }
        }
    }

    async fn open_afc(&mut self) -> Result<AfcClient, IdeviceError> {
        match self {
            Session::Rsd { adapter, handshake, .. } => AfcClient::connect_rsd(adapter, handshake).await,
            Session::Lockdown { ip, hostname, lockdown, pairing, legacy, .. } => {
                let idev = open_lockdown_service(
                    lockdown,
                    pairing,
                    *legacy,
                    *ip,
                    hostname,
                    "com.apple.afc",
                )
                .await?;
                Ok(AfcClient::new(idev))
            }
        }
    }
}

const DIAL_TIMEOUT: Duration = Duration::from_secs(3);
/// Every direct dial in the app follows one rule (ucoooa,
/// 2026-12-25): plain dial, twice, 3 s each. No lo0-bound variant.
const DIAL_ATTEMPTS: usize = 2;

/// One plain dial to `::ffff:<ipv4>:port`.
async fn dial(ip: IpAddr, port: u16) -> Result<tokio::net::TcpStream, IdeviceError> {
    tokio::time::timeout(DIAL_TIMEOUT, tokio::net::TcpStream::connect(SocketAddr::new(ip, port)))
        .await
        .map_err(|_| IdeviceError::InternalError("connect timed out".into()))?
        .map_err(|e| IdeviceError::InternalError(format!("connect: {e}")))
}

async fn open_lockdown_service(
    lockdown: &mut LockdownClient,
    pairing: &PairingFile,
    legacy: bool,
    ip: IpAddr,
    hostname: &str,
    service_name: &str,
) -> Result<Idevice, IdeviceError> {
    let (port, enable_ssl) = tokio::time::timeout(
        HANDSHAKE_TIMEOUT,
        lockdown.start_service(service_name),
    )
    .await
    .map_err(|_| IdeviceError::InternalError(format!("{service_name}: StartService timed out")))??;

    // Same dial rule as everywhere: plain, twice, 3 s each.
    let mut last_error = None;
    for _ in 0..DIAL_ATTEMPTS {
        let stream = match dial(ip, port).await {
            Ok(stream) => stream,
            Err(e) => { last_error = Some(e); continue; }
        };
        let mut idev = Idevice::new(Box::new(stream), hostname.to_string());
        if enable_ssl {
            match tokio::time::timeout(HANDSHAKE_TIMEOUT, idev.start_session(pairing, legacy)).await {
                Ok(Ok(_)) => {}
                Ok(Err(e)) => { last_error = Some(e); continue; }
                Err(_) => {
                    last_error = Some(IdeviceError::InternalError(format!("{service_name}: TLS timed out")));
                    continue;
                }
            }
        }
        return Ok(idev);
    }
    Err(last_error.unwrap_or_else(|| IdeviceError::InternalError(format!("{service_name}: connect failed"))))
}

async fn connect(request: &Request) -> Result<Session, Failure> {
    if request.transport.as_deref() == Some("lockdown") {
        Box::pin(connect_lockdown(request)).await
    } else {
        Box::pin(connect_rsd(request)).await
    }
}

/// Classic lockdown direct: TCP to `::ffff:<en0|bridge100_ipv4>:62078`
/// (lockdownd), classic pair record `start_session`, heartbeat keepalive.
/// No RSD, no remote pairing, no loopback VPN. One attempt, no retries;
/// the Swift router decides whether a failure falls back to the loopback.
async fn connect_lockdown(request: &Request) -> Result<Session, Failure> {
    let ip: IpAddr = request.host.parse().map_err(fail("request"))?;
    let port = if request.port == 0 { 62078 } else { request.port };
    // Validate the record once before dialling.
    PairingFile::read_from_file(&request.pairing_file).map_err(fail("pairing_file"))?;
    let hostname = request.hostname.as_deref().unwrap_or("iPadn").to_string();

    // Same dial rule as everywhere: plain, twice, 3 s each.
    let mut last_error: Option<Failure> = None;
    for _ in 0..DIAL_ATTEMPTS {
        match open_classic_session(ip, port, &request.pairing_file, &hostname).await {
            Ok(session) => return Ok(session),
            Err(e) => last_error = Some(e),
        }
    }
    Err(last_error.unwrap_or_else(|| failure("connect", "direct connection failed")))
}

async fn open_classic_session(
    ip: IpAddr,
    port: u16,
    pairing_file: &str,
    hostname: &str,
) -> Result<Session, Failure> {
    let pairing = PairingFile::read_from_file(pairing_file).map_err(fail("pairing_file"))?;
    let stream = dial(ip, port).await.map_err(fail("connect"))?;
    let mut lockdown = LockdownClient::new(Idevice::new(Box::new(stream), hostname.to_string()));
    let legacy = tokio::time::timeout(HANDSHAKE_TIMEOUT, lockdown.start_session(&pairing))
        .await
        .map_err(|_| failure("pairing", "timed out"))?
        .map_err(fail("pairing"))?;
    let developer_mode = developer_mode(&mut lockdown).await;

    // Heartbeat strict: the session is usable only when the
    // heartbeat service starts and its first Marco is answered
    // with Polo within 3 s; otherwise this attempt fails and the
    // caller retries / falls back, instead of dying mid-install.
    let idev = tokio::time::timeout(
        Duration::from_secs(6),
        open_lockdown_service(&mut lockdown, &pairing, legacy, ip, hostname, "com.apple.mobile.heartbeat"),
    )
    .await
    .map_err(|_| failure("tunnel", "heartbeat timed out"))?
    .map_err(fail("tunnel"))?;
    let mut hb = HeartbeatClient::new(idev);
    let first = tokio::time::timeout(Duration::from_secs(3), hb.get_marco(20))
        .await
        .map_err(|_| failure("tunnel", "heartbeat did not answer"))?
        .map_err(fail("tunnel"))?;
    hb.send_polo().await.map_err(fail("tunnel"))?;
    let heartbeat = Some(tokio::spawn(async move {
        let mut interval = first.clamp(5, 60);
        loop {
            match hb.get_marco(interval + 5).await {
                Ok(next) => {
                    interval = next.clamp(5, 60);
                    if hb.send_polo().await.is_err() {
                        break;
                    }
                }
                Err(_) => break,
            }
        }
    }));

    Ok(Session::Lockdown {
        ip,
        hostname: hostname.to_string(),
        lockdown,
        pairing,
        legacy,
        heartbeat,
        developer_mode,
    })
}

/// Remote pairing verdict only (BariStore): pair-verify over the
/// loopback, no tunnel, no installation_proxy. Installing still
/// opens the full tunnel through `connect_rsd`.
async fn verify_remote_pairing(request: &Request) -> Result<(), Failure> {
    let mut client = remote_pairing_client(request).await?;
    let mut pairing = RpPairingFile::read_from_file(&request.pairing_file)
        .await
        .map_err(fail("pairing_file"))?;
    tokio::time::timeout(HANDSHAKE_TIMEOUT, async {
        client.attempt_pair_verify().await?;
        client.validate_pairing(&mut pairing).await
    })
    .await
    .map_err(|_| failure("pairing", "timed out"))?
    .map_err(fail("pairing"))
}

async fn remote_pairing_client(
    request: &Request,
) -> Result<RemotePairingClient<RpPairingSocket<tokio::net::TcpStream>>, Failure> {
    let ip: IpAddr = request.host.parse().map_err(fail("request"))?;
    let address = SocketAddr::new(ip, request.port);
    let hostname = request.hostname.as_deref().unwrap_or("iPadn");
    let stream = tokio::time::timeout(CONNECT_TIMEOUT, tokio::net::TcpStream::connect(address))
        .await
        .map_err(|_| failure("connect", "timed out"))?
        .map_err(fail("connect"))?;
    Ok(RemotePairingClient::new(RpPairingSocket::new(stream), hostname))
}

async fn connect_rsd(request: &Request) -> Result<Session, Failure> {
    let ip: IpAddr = request.host.parse().map_err(fail("request"))?;
    let address = SocketAddr::new(ip, request.port);
    let mut pairing = RpPairingFile::read_from_file(&request.pairing_file)
        .await
        .map_err(fail("pairing_file"))?;
    let mut client = remote_pairing_client(request).await?;

    // Verify only. A rejected file must not start a new pairing: that would
    // raise a trust prompt and silently replace the user's file.
    tokio::time::timeout(HANDSHAKE_TIMEOUT, async {
        client.attempt_pair_verify().await?;
        client.validate_pairing(&mut pairing).await
    })
    .await
    .map_err(|_| failure("pairing", "timed out"))?
    .map_err(fail("pairing"))?;

    tokio::time::timeout(HANDSHAKE_TIMEOUT, Box::pin(open_tunnel(&mut client, address)))
        .await
        .map_err(|_| failure("tunnel", "timed out"))?
        .map_err(fail("tunnel"))
}

async fn open_tunnel(
    client: &mut RemotePairingClient<RpPairingSocket<tokio::net::TcpStream>>,
    mut address: SocketAddr,
) -> Result<Session, IdeviceError> {
    address.set_port(client.create_tcp_listener().await?);
    let stream = tokio::net::TcpStream::connect(address).await?;
    let tunnel = Box::pin(connect_tls_psk_tunnel_native(stream, client.encryption_key())).await?;

    let invalid = |what: &str| IdeviceError::InternalError(format!("invalid tunnel {what}"));
    let client_ip: IpAddr =
        tunnel.info.client_address.parse().map_err(|_| invalid("client address"))?;
    let server_ip: IpAddr =
        tunnel.info.server_address.parse().map_err(|_| invalid("server address"))?;
    let mtu = tunnel.info.mtu as usize;
    let rsd_port = tunnel.info.server_rsd_port;

    let mut adapter = Adapter::new(Box::new(tunnel.into_inner()), client_ip, server_ip);
    adapter.set_mss(mtu.clamp(576, 8192) - 60);
    let mut adapter = adapter.to_async_handle();
    let stream = Box::pin(adapter.connect(rsd_port)).await?;
    let mut handshake = Box::pin(RsdHandshake::new(stream)).await?;
    let developer_mode = match LockdownClient::connect_rsd(&mut adapter, &mut handshake).await {
        Ok(mut lockdown) => developer_mode(&mut lockdown).await,
        Err(_) => None,
    };
    Ok(Session::Rsd { adapter, handshake, developer_mode })
}

/// installation_proxy frames each plist with a big-endian length. The crate
/// keeps its plist helpers private and its lookup cannot ask for attributes.
async fn exchange(
    client: &mut InstallationProxyClient,
    message: &plist::Value,
) -> Result<plist::Dictionary, IdeviceError> {
    let mut body = Vec::new();
    plist::to_writer_xml(&mut body, message)
        .map_err(|error| IdeviceError::InternalError(error.to_string()))?;
    let mut frame = (body.len() as u32).to_be_bytes().to_vec();
    frame.extend(body);
    client.idevice.send_raw(&frame).await?;

    let header = client.idevice.read_raw(4).await?;
    let length = u32::from_be_bytes([header[0], header[1], header[2], header[3]]);
    if length > MAX_REPLY {
        return Err(IdeviceError::UnexpectedResponse("oversized reply".into()));
    }
    let reply = client.idevice.read_raw(length as usize).await?;
    plist::from_bytes(&reply).map_err(|error| IdeviceError::UnexpectedResponse(error.to_string()))
}

async fn lookup(session: &mut Session, bundle_id: &str) -> Result<Json, IdeviceError> {
    let mut client = session.open_installation_proxy().await?;
    let attributes = [
        "CFBundleIdentifier",
        "CFBundleShortVersionString",
        "CFBundleVersion",
        "SignerIdentity",
        "IsPlaceholder",
        "IsDemotedApp",
        "iTunesMetadata",
    ];
    let mut options = plist::Dictionary::new();
    options.insert("ApplicationType".into(), "Any".into());
    options.insert("ShowPlaceholders".into(), true.into());
    options.insert("BundleIDs".into(), plist::Value::Array(vec![bundle_id.into()]));
    options.insert(
        "ReturnAttributes".into(),
        plist::Value::Array(attributes.into_iter().map(Into::into).collect()),
    );
    let mut message = plist::Dictionary::new();
    message.insert("Command".into(), "Lookup".into());
    message.insert("ClientOptions".into(), plist::Value::Dictionary(options));

    let mut reply = exchange(&mut client, &plist::Value::Dictionary(message)).await?;
    if let Some(error) = reply.get("Error").and_then(|value| value.as_string()) {
        return Err(IdeviceError::UnexpectedResponse(error.to_string()));
    }
    // An unreadable inventory must never be reported as "not installed".
    let Some(plist::Value::Dictionary(mut result)) = reply.remove("LookupResult") else {
        return Err(IdeviceError::UnexpectedResponse("missing LookupResult".into()));
    };
    let Some(plist::Value::Dictionary(app)) = result.remove(bundle_id) else {
        return Ok(json!({ "installed": false }));
    };
    Ok(describe(&app))
}

/// What iPadn reports about one installed app.
fn describe(app: &plist::Dictionary) -> Json {
    let text = |key: &str| app.get(key).and_then(|value| value.as_string()).map(str::to_string);
    let metadata = match app.get("iTunesMetadata") {
        Some(plist::Value::Data(data)) => plist::from_bytes::<plist::Dictionary>(data).ok(),
        Some(plist::Value::Dictionary(dictionary)) => Some(dictionary.clone()),
        _ => None,
    }
    .unwrap_or_default();
    let number = |key: &str| {
        metadata.get(key).and_then(|value| {
            value
                .as_unsigned_integer()
                .map(|number| number.to_string())
                .or_else(|| value.as_signed_integer().map(|number| number.to_string()))
                .or_else(|| value.as_string().map(str::to_string))
        })
    };
    json!({
        "installed": true,
        "bundle_id": text("CFBundleIdentifier"),
        "name": text("CFBundleDisplayName").or_else(|| text("CFBundleName")),
        "version": text("CFBundleShortVersionString"),
        "build": text("CFBundleVersion"),
        "signer": text("SignerIdentity"),
        "placeholder": app.get("IsPlaceholder").and_then(|value| value.as_boolean()).unwrap_or(false),
        "demoted": app.get("IsDemotedApp").and_then(|value| value.as_boolean()).unwrap_or(false),
        "store_item_id": number("itemId"),
        "store_version_id": number("softwareVersionExternalIdentifier"),
        "has_purchase_record": metadata.contains_key("com.apple.iTunesStore.downloadInfo"),
        "manifest_install": metadata.contains_key("enterpriseInstallURL"),
    })
}

/// Every app the user installed, with the same details as `lookup`.
async fn list(session: &mut Session) -> Result<Json, IdeviceError> {
    let mut client = session.open_installation_proxy().await?;
    let attributes = [
        "CFBundleIdentifier",
        "CFBundleDisplayName",
        "CFBundleName",
        "CFBundleShortVersionString",
        "CFBundleVersion",
        "SignerIdentity",
        "IsPlaceholder",
        "iTunesMetadata",
    ];
    let mut options = plist::Dictionary::new();
    options.insert("ApplicationType".into(), "User".into());
    options.insert(
        "ReturnAttributes".into(),
        plist::Value::Array(attributes.into_iter().map(Into::into).collect()),
    );
    let mut message = plist::Dictionary::new();
    message.insert("Command".into(), "Lookup".into());
    message.insert("ClientOptions".into(), plist::Value::Dictionary(options));

    let mut reply = exchange(&mut client, &plist::Value::Dictionary(message)).await?;
    if let Some(error) = reply.get("Error").and_then(|value| value.as_string()) {
        return Err(IdeviceError::UnexpectedResponse(error.to_string()));
    }
    let Some(plist::Value::Dictionary(result)) = reply.remove("LookupResult") else {
        return Err(IdeviceError::UnexpectedResponse("missing LookupResult".into()));
    };
    let apps: Vec<Json> = result
        .iter()
        .filter_map(|(bundle_id, value)| {
            let plist::Value::Dictionary(app) = value else { return None };
            let mut entry = describe(app);
            if entry["bundle_id"].is_null() {
                entry["bundle_id"] = json!(bundle_id);
            }
            Some(entry)
        })
        .collect();
    Ok(json!(apps))
}

async fn upload(session: &mut Session, path: &str, progress: Progress) -> Result<(), Failure> {
    let mut file = tokio::fs::File::open(path).await.map_err(fail("package"))?;
    let total = file.metadata().await.map_err(fail("package"))?.len();
    let mut afc = cancellable(async {
        session.open_afc().await.map_err(fail("upload"))
    })
    .await?;
    cancellable(async {
        if afc.get_file_info(STAGING_DIRECTORY).await.is_err() {
            afc.mk_dir(STAGING_DIRECTORY).await.map_err(fail("upload"))?;
        }
        Ok(())
    })
    .await?;

    let mut buffer = vec![0u8; UPLOAD_CHUNK];
    let mut sent = 0u64;
    progress.report(PHASE_UPLOAD, 0, total);
    let (outcome, closed) = {
        let mut descriptor = cancellable(async {
            afc.open(STAGED_PACKAGE, AfcFopenMode::WrOnly)
                .await
                .map_err(fail("upload"))
        })
        .await?;
        // Streamed in chunks: reading a whole package into memory gets a phone
        // app killed for packages of a few hundred megabytes.
        let outcome: Result<(), Failure> = loop {
            if CANCELLED.load(Ordering::SeqCst) {
                break Err(failure("cancelled", "cancelled"));
            }
            let read = match file.read(&mut buffer).await {
                Ok(0) => break Ok(()),
                Ok(read) => read,
                Err(error) => break Err(fail("package")(error)),
            };
            if let Err(err) = cancellable(async {
                descriptor
                    .write_entire(&buffer[..read])
                    .await
                    .map_err(fail("upload"))
            })
            .await
            {
                break Err(err);
            }
            sent += read as u64;
            progress.report(PHASE_UPLOAD, sent, total);
        };
        // Close even after a failed write, or the device-side descriptor leaks.
        (outcome, descriptor.close().await.map_err(fail("upload")))
    };
    let complete = outcome.is_ok() && closed.is_ok() && sent == total;
    if !complete {
        let _ = afc.remove(STAGED_PACKAGE).await;
    }
    outcome?;
    closed?;
    if sent != total {
        return Err(failure("package", "package changed while uploading"));
    }
    Ok(())
}

async fn remove_staged(session: &mut Session) {
    if let Ok(mut afc) = session.open_afc().await {
        let _ = afc.remove(STAGED_PACKAGE).await;
    }
}

async fn checked_lookup(session: &mut Session, bundle_id: &str) -> Result<Json, Failure> {
    tokio::time::timeout(LOOKUP_TIMEOUT, lookup(session, bundle_id))
        .await
        .map_err(|_| failure("lookup", "timed out"))?
        .map_err(fail("lookup"))
}

async fn checked_list(session: &mut Session) -> Result<Json, Failure> {
    tokio::time::timeout(LOOKUP_TIMEOUT, list(session))
        .await
        .map_err(|_| failure("list", "timed out"))?
        .map_err(fail("list"))
}

fn is_code_46_coordinator_conflict(detail: &str) -> bool {
    let lowered = detail.to_ascii_lowercase();
    lowered.contains("coordinated app install already exists")
        || (lowered.contains("ixerrordomain") && lowered.contains("code=46"))
}

async fn install(request: &Request, progress: Progress) -> Result<Json, Failure> {
    let package = request.ipa.as_deref().ok_or_else(|| failure("request", "missing ipa"))?;
    progress.report(PHASE_CONNECT, 0, 1);
    let mut session = cancellable(Box::pin(connect(request))).await?;
    if session.developer_mode() == Some(false) {
        return Err(failure("developer_mode", "Developer Mode is off"));
    }
    let before = cancellable(Box::pin(checked_lookup(&mut session, &request.bundle_id))).await?;
    progress.report(PHASE_CONNECT, 1, 1);

    Box::pin(upload(&mut session, package, progress)).await?;
    if CANCELLED.load(Ordering::SeqCst) {
        remove_staged(&mut session).await;
        return Err(failure("cancelled", "cancelled"));
    }

    // Upgrade replaces an installed copy in place and keeps its data; the
    // system reads the purchase record and licence from the package itself.
    // Offloaded/demoted or placeholder bundles must use Install directly.
    let installed = before["installed"] == json!(true);
    let placeholder = before["placeholder"] == json!(true);
    let demoted = before["demoted"] == json!(true);
    let upgrade = installed && !placeholder && !demoted;
    let mut options = plist::Dictionary::new();
    options.insert("CFBundleIdentifier".into(), request.bundle_id.clone().into());
    if let Some(encoded) = request.metadata.as_deref() {
        use base64::Engine;
        let record = base64::engine::general_purpose::STANDARD
            .decode(encoded)
            .map_err(fail("request"))?;
        options.insert("iTunesMetadata".into(), plist::Value::Data(record));
    }
    let options = Some(plist::Value::Dictionary(options));
    let mut client = match cancellable(async {
        session.open_installation_proxy().await.map_err(fail("install"))
    })
    .await
    {
        Ok(client) => client,
        Err(err) => {
            remove_staged(&mut session).await;
            return Err(err);
        }
    };
    if CANCELLED.load(Ordering::SeqCst) {
        remove_staged(&mut session).await;
        return Err(failure("cancelled", "cancelled"));
    }
    progress.report(PHASE_INSTALL, 0, 100);
    let report = |(percent, progress): (u64, Progress)| async move {
        progress.report(PHASE_INSTALL, percent.min(100), 100);
    };
    let result = if upgrade {
        client
            .upgrade_with_callback(STAGED_PACKAGE, options.clone(), report, progress)
            .await
    } else {
        client
            .install_with_callback(STAGED_PACKAGE, options.clone(), report, progress)
            .await
    };
    let mut fallback: Option<&'static str> = None;
    if let Err(error) = result {
        let primary_detail = format!("{error:?}");
        let before_tag = format!("before: installed={installed} placeholder={placeholder} demoted={demoted}");
        if is_code_46_coordinator_conflict(&primary_detail) && !CANCELLED.load(Ordering::SeqCst) {
            if upgrade {
                // Keep STAGED_PACKAGE uploaded on AFC and retry once with Command="Install",
                // which replaces an existing app in place while requesting a different
                // InstallCoordination intent than Command="Upgrade".
                // Never auto-uninstall here: iOS can also report IsPlaceholder=true during
                // an in-progress App Store update of an installed app with user data.
                progress.report(PHASE_INSTALL, 0, 100);
                let retry_result = match cancellable(async {
                    session.open_installation_proxy().await.map_err(fail("install"))
                })
                .await
                {
                    Ok(mut retry_client) => retry_client
                        .install_with_callback(STAGED_PACKAGE, options, report, progress)
                        .await
                        .map_err(|err| format!("{err:?}")),
                    Err(err) => Err(err.message),
                };
                match retry_result {
                    Ok(()) => {
                        fallback = Some("install_after_code46");
                    }
                    Err(fallback_detail) => {
                        remove_staged(&mut session).await;
                        let combined = format!(
                            "{primary_detail} [{before_tag}; install-fallback: {fallback_detail}]"
                        );
                        return Err(failure("install", combined));
                    }
                }
            } else {
                remove_staged(&mut session).await;
                let combined = format!("{primary_detail} [{before_tag}]");
                return Err(failure("install", combined));
            }
        } else {
            remove_staged(&mut session).await;
            return Err(fail("install")(error));
        }
    }

    let after = checked_lookup(&mut session, &request.bundle_id).await.ok();
    let mut reply = json!({ "ok": true, "upgraded": upgrade, "before": before, "after": after });
    if let Some(tag) = fallback {
        reply["fallback"] = json!(tag);
    }
    Ok(reply)
}

fn run<R, F, Fut>(request: *const c_char, work: F) -> *mut c_char
where
    R: serde::de::DeserializeOwned + Send + 'static,
    F: FnOnce(R) -> Fut + Send + 'static,
    Fut: std::future::Future<Output = Result<Json, Failure>> + Send + 'static,
{
    let reply = (|| {
        if request.is_null() {
            return Err(failure("request", "null request"));
        }
        let text = unsafe { CStr::from_ptr(request) }.to_str().map_err(fail("request"))?;
        let request: R = serde_json::from_str(text).map_err(fail("request"))?;
        let execute = move || -> Result<Json, Failure> {
            let runtime = tokio::runtime::Builder::new_multi_thread()
                .worker_threads(2)
                .thread_stack_size(4 * 1024 * 1024)
                .enable_all()
                .build()
                .map_err(fail("runtime"))?;
            let reply = runtime.block_on(Box::pin(work(request)));
            // Tunnel tasks hold sockets; do not wait on them indefinitely.
            runtime.shutdown_timeout(Duration::from_secs(2));
            reply
        };
        // iOS cooperative threads carry ~512 KB stacks, which overflow inside
        // TLS-PSK / userspace TCP tunnel futures. Always execute on a 4 MB thread.
        let handle = std::thread::Builder::new()
            .name("ipadn-native".into())
            .stack_size(4 * 1024 * 1024)
            .spawn(execute)
            .map_err(fail("runtime"))?;
        handle.join().map_err(|_| failure("runtime", "native thread panicked"))?
    })();
    let reply = reply.unwrap_or_else(|failure| {
        json!({ "ok": false, "stage": failure.stage, "message": failure.message })
    });
    CString::new(reply.to_string())
        .unwrap_or_else(|_| {
            CString::new(r#"{"ok":false,"stage":"reply","message":"invalid reply"}"#).unwrap()
        })
        .into_raw()
}

/// Installs or upgrades `ipa`. Blocks until the system finishes.
///
/// # Safety
/// `request` must be a valid NUL-terminated string. `context` must stay valid
/// for the whole call; `progress` may be invoked from another thread.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn iPadnNativeInstall(
    request: *const c_char,
    progress: Option<ProgressCallback>,
    context: *mut c_void,
) -> *mut c_char {
    CANCELLED.store(false, Ordering::SeqCst);
    let progress = Progress { callback: progress, context };
    run(request, move |request: Request| async move { install(&request, progress).await })
}

/// Connects and reports what the system has installed for `bundle_id`.
///
/// # Safety
/// `request` must be a valid NUL-terminated string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn iPadnNativeLookup(request: *const c_char) -> *mut c_char {
    CANCELLED.store(false, Ordering::SeqCst);
    run(request, |request: Request| async move {
        let mut session = cancellable(connect(&request)).await?;
        let app = cancellable(checked_lookup(&mut session, &request.bundle_id)).await?;
        Ok(json!({ "ok": true, "app": app }))
    })
}

/// Classic pairing verdict only (BariStore): dial lockdownd, run
/// `start_session` with the classic pair record and answer the
/// heartbeat's first Marco, then close. No installation_proxy, no
/// app lookup — installing still does the full lookup. The caller
/// caps the wait and cancels through `iPadnNativeCancel`.
///
/// # Safety
/// `request` must be a valid NUL-terminated string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn iPadnNativeVerifyClassicSession(request: *const c_char) -> *mut c_char {
    CANCELLED.store(false, Ordering::SeqCst);
    run(request, |request: Request| async move {
        if request.transport.as_deref() != Some("lockdown") {
            return Err(failure("request", "classic session verify needs lockdown transport"));
        }
        let session = cancellable(Box::pin(connect_lockdown(&request))).await?;
        Ok(json!({ "ok": true, "developer_mode": session.developer_mode() }))
    })
}

/// Remote pairing verdict only: pair-verify, no tunnel.
///
/// # Safety
/// `request` must be a valid NUL-terminated string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn iPadnNativeVerifyRemotePairing(request: *const c_char) -> *mut c_char {
    CANCELLED.store(false, Ordering::SeqCst);
    run(request, |request: Request| async move {
        if request.transport.as_deref() == Some("lockdown") {
            return Err(failure("request", "remote pairing verify needs rsd transport"));
        }
        cancellable(Box::pin(verify_remote_pairing(&request))).await?;
        Ok(json!({ "ok": true }))
    })
}

/// Connects and reports every app the user installed.
///
/// # Safety
/// `request` must be a valid NUL-terminated string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn iPadnNativeList(request: *const c_char) -> *mut c_char {
    CANCELLED.store(false, Ordering::SeqCst);
    run(request, |request: Request| async move {
        let mut session = cancellable(connect(&request)).await?;
        let apps = cancellable(checked_list(&mut session)).await?;
        Ok(json!({ "ok": true, "apps": apps }))
    })
}

/// Uninstalls one or more apps by bundle ID inside a single device session.
///
/// # Safety
/// `request` must be a valid NUL-terminated string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn iPadnNativeUninstall(request: *const c_char) -> *mut c_char {
    CANCELLED.store(false, Ordering::SeqCst);
    run(request, |request: Request| async move {
        let mut targets: Vec<String> = request
            .bundle_ids
            .clone()
            .unwrap_or_default()
            .into_iter()
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty() && s != "*")
            .collect();
        if targets.is_empty() {
            let single = request.bundle_id.trim();
            if !single.is_empty() && single != "*" {
                targets.push(single.to_string());
            }
        }
        if targets.is_empty() {
            return Err(failure("request", "missing bundle_id"));
        }
        let mut session = cancellable(connect(&request)).await?;
        let mut removed: Vec<String> = Vec::new();
        let mut failed: Vec<Json> = Vec::new();
        for bid in targets {
            if CANCELLED.load(Ordering::SeqCst) {
                return Err(failure("cancelled", "cancelled"));
            }
            let mut client = match cancellable(async {
                session.open_installation_proxy().await.map_err(fail("uninstall"))
            })
            .await
            {
                Ok(c) => c,
                Err(err) => {
                    failed.push(json!({ "bundle_id": bid, "message": err.message }));
                    continue;
                }
            };
            match tokio::time::timeout(UNINSTALL_TIMEOUT, client.uninstall(bid.clone(), None)).await
            {
                Ok(Ok(())) => removed.push(bid),
                Ok(Err(err)) => failed.push(json!({ "bundle_id": bid, "message": format!("{err:?}") })),
                Err(_) => failed.push(json!({ "bundle_id": bid, "message": "timed out" })),
            }
        }
        Ok(json!({ "ok": true, "removed": removed, "failed": failed }))
    })
}

/// Lets the device pair with this app as if it were a computer (iOS 27 and
/// later). Blocks until pairing completes, fails, times out or is cancelled.
///
/// `events` receives, in order: ready (JSON with the port, the service
/// identifier and the TXT records to advertise), connected, and the PIN the
/// user types on the device. The reply carries the pairing file as base64.
///
/// # Safety
/// `request` must be a valid NUL-terminated string. `context` must stay valid
/// for the whole call; `events` may be invoked from another thread.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn iPadnNativePair(
    request: *const c_char,
    events: Option<pairing::EventCallback>,
    context: *mut c_void,
) -> *mut c_char {
    let events = pairing::Events { callback: events, context };
    run(request, move |request: pairing::PairRequest| async move { pairing::pair(request, events).await })
}

/// Stops a pairing that is waiting for the device.
#[unsafe(no_mangle)]
pub extern "C" fn iPadnNativePairCancel() {
    pairing::cancel();
}

/// Stops an upload in progress. A started system install cannot be stopped.
#[unsafe(no_mangle)]
pub extern "C" fn iPadnNativeCancel() {
    CANCELLED.store(true, Ordering::SeqCst);
    CANCEL_NOTIFY.notify_waiters();
}

/// Frees a reply returned by this library.
///
/// # Safety
/// `reply` must come from this library and not have been freed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn iPadnNativeFree(reply: *mut c_char) {
    if !reply.is_null() {
        drop(unsafe { CString::from_raw(reply) });
    }
}
