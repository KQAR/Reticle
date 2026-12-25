//! reticle-device: the host side of the iOS system channel on a REAL device.
//!
//! Every call answers with a single JSON line on stdout (`{"ok":true,…}` /
//! `{"ok":false,"error":…}`):
//!
//!   reticle-device <udid> probe
//!   reticle-device <udid> tree [fresh]         `fresh` skips the walk (see `tree`)
//!   reticle-device <udid> tap <x> <y>          normalized 0..=65535
//!   reticle-device <udid> swipe <x1> <y1> <x2> <y2> <move-ms> <hold-ms>
//!                                              one finger: down, hold, move, up
//!   reticle-device <udid> home
//!   reticle-device <udid> button <name>        see BUTTONS
//!   reticle-device <udid> launch <bundle-id>   foregrounds without restarting
//!   reticle-device <udid> screenshot <out.png>
//!   reticle-device <udid> paste <text> <save>  pasteboard := text, then Cmd+V
//!   reticle-device <udid> pasteboard-restore <saved> <uti|-> <save>
//!   reticle-device <udid> stop                 end the resident session
//!
//! The first call starts a RESIDENT session for that device (`serve`, detached)
//! and every later call is forwarded to it over a unix socket. The session holds
//! the tunnel, the display media stream, both HID connections and the remoteAX
//! subscription `tree` walks on. Then a tap is one report on a connection
//! backboardd already opened, rather than a new connection that creates five
//! virtual HID services and has to wait for them, and a tree is a walk of
//! requests rather than a new subscription's dumps.
//! The session exits after IDLE without a request, or on the first error. The
//! next call then starts a fresh one. `RETICLE_DEVICE_ONESHOT=1` skips it and
//! opens a tunnel per call.
//!
//! Each tap appends a timing line to `$TMPDIR/reticle-device-<udid>.log`.
//!
//! Needs developer mode and a mounted developer disk image; no app on the device.

mod ax;

use idevice::{
    IdeviceService, ReadWrite, RsdService,
    core_device::{
        CallInfoBlob, DisplayServiceClient, GENERAL_PASTEBOARD, ImageFormat, PasteboardServiceClient, ScreenCaptureServiceClient,
        build_screen_audio_offer, build_screen_video_offer, build_start_audio_parameters, build_start_video_parameters,
        hid::{ButtonState, IndigoHidClient, TOUCHSCREEN_STATE_CONTACT, TOUCHSCREEN_STATE_RELEASE, UniversalHidServiceClient},
    },
    core_device_proxy::CoreDeviceProxy,
    dvt::{
        application_listing::ApplicationListingClient, device_info::DeviceInfoClient, process_control::ProcessControlClient,
        remote_server::RemoteServerClient,
    },
    rsd::RsdHandshake,
    tcp::handle::{AdapterHandle, UdpSocketHandle},
    usbmuxd::{UsbmuxdAddr, UsbmuxdConnection},
};
use serde_json::{Value as Json, json};
use std::collections::HashMap;
use std::path::PathBuf;
use std::time::{Duration, Instant};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::net::{UnixListener, UnixStream};

pub type R<T> = Result<T, Box<dyn std::error::Error + Send + Sync>>;

/// backboardd opens the virtual touchscreen a few hundred ms after the HID
/// connection is made; a report sent before that is queued, and dropped if the
/// connection closes first. Measured (iOS 27.0.1, USB, 76 taps): sending at once
/// and disconnecting at once lost 17/17; waiting OPEN or holding HOLD before
/// disconnecting each delivered every tap. A resident session pays OPEN once.
const MEDIA_SETTLE: Duration = Duration::from_millis(1000);
const OPEN: Duration = Duration::from_millis(500);
const HOLD: Duration = Duration::from_millis(300);
/// How long a tap's finger stays down; idevice's own `tap` uses the same.
const HOLD_TAP: Duration = Duration::from_millis(50);
/// One request's bound, and how long a resident session waits for the next one.
const CALL: Duration = Duration::from_secs(60);
const IDLE: Duration = Duration::from_secs(120);

const SPRINGBOARD: &str = "com.apple.springboard";
const SPRINGBOARD_EXE: &str = "/SpringBoard.app/SpringBoard";

#[tokio::main]
async fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    if let [udid, op] = args.as_slice()
        && op == "serve"
    {
        if let Err(e) = serve(udid).await {
            eprintln!("reticle-device serve: {e}");
            std::process::exit(1);
        }
        return;
    }
    let started = Instant::now();
    let out = match dispatch(&args).await {
        Ok(mut v) => {
            v["ok"] = true.into();
            v["ms"] = (started.elapsed().as_millis() as u64).into();
            v
        }
        Err(e) => json!({"ok": false, "error": e.to_string()}),
    };
    println!("{out}");
    if out["ok"] != true {
        std::process::exit(1);
    }
}

const USAGE: &str =
    "usage: reticle-device <udid> <probe|tree|tap|swipe|home|button|launch|screenshot|paste|pasteboard-restore|stop> …";

/// How often a moving finger reports its position: one 60 Hz frame. A slower
/// stream makes a fast flick read as a jump; a faster one only adds reports.
const FRAME: Duration = Duration::from_millis(16);

/// Hardware buttons by name: (HID Consumer page 0x0C usage, how long it is held).
const BUTTONS: &[(&str, u64, u64)] = &[
    ("home", 0x40, 80),
    ("lock", 0x30, 100),
    ("volume-up", 0xE9, 80),
    ("volume-down", 0xEA, 80),
    ("play-pause", 0xCD, 80),
];

async fn dispatch(args: &[String]) -> R<Json> {
    let (udid, op) = match args {
        [u, op, ..] => (u.as_str(), op.as_str()),
        _ => return Err(USAGE.into()),
    };
    let resident = std::env::var("RETICLE_DEVICE_ONESHOT").as_deref() != Ok("1");
    match op {
        "stop" => Ok(json!({"stopped": stop(udid).await})),
        "probe" => one_shot(udid, &args[1..]).await,
        _ if resident => match forward(udid, &args[1..]).await {
            Ok(Some(answer)) => answer,
            // No session could be reached or started: do it in this process.
            Ok(None) | Err(_) => one_shot(udid, &args[1..]).await,
        },
        _ => one_shot(udid, &args[1..]).await,
    }
}

async fn one_shot(udid: &str, request: &[String]) -> R<Json> {
    tokio::time::timeout(CALL, async {
        let mut s = Session::new(connect(udid).await?, udid);
        let out = s.run(request).await;
        // A one-shot connection must outlive its last report, or the report is lost.
        if s.touch.is_some() || s.buttons.is_some() {
            tokio::time::sleep(HOLD).await;
        }
        s.close().await;
        out
    })
    .await
    .unwrap_or_else(|_| Err("the device stopped answering (60 s)".into()))
}

// ---- resident session --------------------------------------------------------

/// Every tap appends one timing line here, to tell a touch the device dropped
/// from one that went out late. Started over once it passes `TAP_LOG_CAP`.
fn tap_log_path(udid: &str) -> PathBuf {
    std::env::temp_dir().join(format!("reticle-device-{udid}.log"))
}
const TAP_LOG_CAP: u64 = 1 << 20;

fn socket_path(udid: &str) -> PathBuf {
    std::env::temp_dir().join(format!("reticle-device-{udid}.sock"))
}

/// Send `request` to the device's resident session, starting one if none is
/// listening. `Ok(None)` when no session could be reached.
async fn forward(udid: &str, request: &[String]) -> R<Option<R<Json>>> {
    let path = socket_path(udid);
    let conn = match UnixStream::connect(&path).await {
        Ok(c) => c,
        Err(_) => {
            std::process::Command::new(std::env::current_exe()?)
                .args([udid, "serve"])
                .stdin(std::process::Stdio::null())
                .stdout(std::process::Stdio::null())
                .stderr(std::process::Stdio::null())
                .spawn()?;
            // Tunnel + media stream + both HID connections + OPEN: ~2-3 s.
            let deadline = Instant::now() + Duration::from_secs(15);
            loop {
                if let Ok(c) = UnixStream::connect(&path).await {
                    break c;
                }
                if Instant::now() > deadline {
                    return Ok(None);
                }
                tokio::time::sleep(Duration::from_millis(100)).await;
            }
        }
    };
    let (r, mut w) = conn.into_split();
    w.write_all(format!("{}\n", serde_json::to_string(request)?).as_bytes()).await?;
    let mut line = String::new();
    tokio::time::timeout(CALL + Duration::from_secs(5), BufReader::new(r).read_line(&mut line)).await??;
    if line.is_empty() {
        return Ok(None); // the session died mid-request
    }
    let mut answer: Json = serde_json::from_str(&line)?;
    if answer["ok"] == true {
        answer.as_object_mut().map(|o| o.remove("ok"));
        Ok(Some(Ok(answer)))
    } else {
        Ok(Some(Err(answer["error"].as_str().unwrap_or("failed").to_owned().into())))
    }
}

async fn stop(udid: &str) -> bool {
    let Ok(mut conn) = UnixStream::connect(socket_path(udid)).await else { return false };
    let _ = conn.write_all(b"[\"stop\"]\n").await;
    let mut line = String::new();
    let _ = tokio::time::timeout(Duration::from_secs(5), BufReader::new(conn).read_line(&mut line)).await;
    true
}

async fn serve(udid: &str) -> R<()> {
    let path = socket_path(udid);
    if UnixStream::connect(&path).await.is_ok() {
        return Ok(()); // another session already owns this device
    }
    let _ = std::fs::remove_file(&path);
    let mut s = Session::new(connect(udid).await?, udid);
    // Open both HID connections up front, so no request pays OPEN.
    s.touch().await?;
    s.buttons().await?;
    let listener = UnixListener::bind(&path)?;
    let result: R<()> = async {
        loop {
            let Ok(accepted) = tokio::time::timeout(IDLE, listener.accept()).await else { return Ok(()) };
            let (conn, _) = accepted?;
            let (r, mut w) = conn.into_split();
            let mut line = String::new();
            BufReader::new(r).read_line(&mut line).await?;
            let request: Vec<String> = serde_json::from_str(&line).unwrap_or_default();
            if request.first().map(String::as_str) == Some("stop") {
                w.write_all(b"{\"ok\":true}\n").await?;
                return Ok(());
            }
            let started = Instant::now();
            let out =
                tokio::time::timeout(CALL, s.run(&request)).await.unwrap_or_else(|_| Err("the device stopped answering (60 s)".into()));
            let (answer, fatal) = match out {
                Ok(mut v) => {
                    v["ok"] = true.into();
                    v["resident"] = true.into();
                    v["sessionMs"] = (started.elapsed().as_millis() as u64).into();
                    (v, false)
                }
                // Any failure may have left a connection half-dead; a fresh
                // session is cheaper than diagnosing which one.
                Err(e) => (json!({"ok": false, "error": e.to_string()}), true),
            };
            w.write_all(format!("{answer}\n").as_bytes()).await?;
            if fatal {
                return Ok(());
            }
        }
    }
    .await;
    let _ = std::fs::remove_file(&path);
    s.close().await;
    result
}

// ---- actions -----------------------------------------------------------------

struct Device {
    adapter: AdapterHandle,
    rsd: RsdHandshake,
}

async fn connect(udid: &str) -> R<Device> {
    let mut mux = UsbmuxdConnection::default().await?;
    let dev = mux.get_device(udid).await.map_err(|e| format!("device {udid} is not attached over USB: {e}"))?;
    let provider = dev.to_provider(UsbmuxdAddr::from_env_var()?, "reticle-device");
    let proxy = CoreDeviceProxy::connect(&provider)
        .await
        .map_err(|e| format!("CoreDevice tunnel refused ({e}); is the device unlocked, trusted, and in developer mode?"))?;
    let rsd_port = proxy.tunnel_info().server_rsd_port;
    let mut adapter = proxy.create_software_tunnel()?.to_async_handle();
    let rsd = RsdHandshake::new(adapter.connect(rsd_port).await?).await?;
    Ok(Device { adapter, rsd })
}

/// One tunnel and whatever connections have been opened on it.
struct Session {
    d: Device,
    stream: Option<MediaStream>,
    touch: Option<UniversalHidServiceClient<Box<dyn ReadWrite>>>,
    buttons: Option<IndigoHidClient<Box<dyn ReadWrite>>>,
    log: PathBuf,
    /// The remoteAX subscription `tree` walks on, kept for the next read.
    ax: Option<ax::Subscription>,
    /// Bundle id by pid, as `bundle_ids` found it. A pid is not reused while a
    /// session lives (iOS hands them out in increasing order and a session ends
    /// after `IDLE`), and a relaunched app gets a new pid, so an entry is never
    /// stale; an app that could not be identified is not cached, so a later
    /// read tries again.
    owners: HashMap<u64, String>,
}

impl Session {
    fn new(d: Device, udid: &str) -> Session {
        Session { d, stream: None, touch: None, buttons: None, log: tap_log_path(udid), ax: None, owners: HashMap::new() }
    }

    async fn close(&mut self) {
        self.touch = None;
        self.buttons = None;
        if let Some(sub) = self.ax.take() {
            sub.close().await;
        }
        if let Some(stream) = self.stream.take() {
            stream.stop().await;
        }
    }

    /// The tree, walked on the held subscription (one is opened when there is
    /// none). Answers `Err` when the walk could not be completed; a
    /// subscription that can no longer be trusted is closed on the way out.
    async fn walk(&mut self) -> R<ax::Tree> {
        let mut sub = match self.ax.take() {
            Some(sub) => sub,
            None => ax::Subscription::open(&mut self.d.adapter, &self.d.rsd).await?,
        };
        let walked = match sub.walk(None).await {
            // Answered with no application. The spike behind this recorded the
            // home screen that way once; measured since, the home screen
            // answers SpringBoard's element. Either way, read SpringBoard's.
            Err(ax::WalkError::NoFront) => match self.springboard().await {
                Ok(pid) => sub.walk(Some(pid)).await,
                Err(e) => Err(ax::WalkError::Failed(format!("no frontmost application, and SpringBoard was not found: {e}"))),
            },
            other => other,
        };
        if sub.usable() {
            self.ax = Some(sub);
        } else {
            sub.close().await;
        }
        Ok(walked?)
    }

    /// SpringBoard's pid, from the process list.
    async fn springboard(&mut self) -> R<u64> {
        if let Some((&pid, _)) = self.owners.iter().find(|(_, b)| b.as_str() == SPRINGBOARD) {
            return Ok(pid);
        }
        let mut remote: RemoteServerClient<Box<dyn ReadWrite>> =
            RemoteServerClient::connect_rsd(&mut self.d.adapter, &mut self.d.rsd).await?;
        let procs = DeviceInfoClient::new(&mut remote).await?.running_processes().await?;
        let pid = procs.iter().find(|p| p.real_app_name.ends_with(SPRINGBOARD_EXE)).ok_or("SpringBoard is not running")?.pid as u64;
        self.owners.insert(pid, SPRINGBOARD.to_owned());
        Ok(pid)
    }

    async fn media(&mut self) -> R<()> {
        if self.stream.is_none() {
            self.stream = Some(MediaStream::start(&mut self.d).await?);
        }
        Ok(())
    }

    async fn touch(&mut self) -> R<&mut UniversalHidServiceClient<Box<dyn ReadWrite>>> {
        if self.touch.is_none() {
            self.media().await?;
            self.touch = Some(UniversalHidServiceClient::connect_rsd(&mut self.d.adapter, &mut self.d.rsd).await?);
            tokio::time::sleep(OPEN).await;
        }
        Ok(self.touch.as_mut().unwrap())
    }

    async fn buttons(&mut self) -> R<&mut IndigoHidClient<Box<dyn ReadWrite>>> {
        if self.buttons.is_none() {
            self.media().await?;
            self.buttons = Some(IndigoHidClient::connect_rsd(&mut self.d.adapter, &mut self.d.rsd).await?);
            tokio::time::sleep(OPEN).await;
        }
        Ok(self.buttons.as_mut().unwrap())
    }

    /// Contact, `HOLD_TAP`, release (what idevice's `tap` does), timed: one line
    /// per tap in the log, with how long each report took to go out and how long
    /// the finger was really down.
    async fn tap(&mut self, x: u16, y: u16) -> R<()> {
        let opened = self.touch.is_none();
        let t0 = Instant::now();
        let hid = self.touch().await?;
        let t1 = Instant::now();
        hid.send_touchscreen(TOUCHSCREEN_STATE_CONTACT, x, y, None).await?;
        let t2 = Instant::now();
        tokio::time::sleep(HOLD_TAP).await;
        let t3 = Instant::now();
        let sent = hid.send_touchscreen(TOUCHSCREEN_STATE_RELEASE, x, y, None).await;
        let t4 = Instant::now();
        let ms = |a: Instant, b: Instant| b.duration_since(a).as_secs_f64() * 1000.0;
        let wall = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_millis());
        let line = format!(
            "{wall} tap {x},{y} opened={opened} open_ms={:.1} contact_ms={:.1} held_ms={:.1} release_ms={:.1} release={}\n",
            ms(t0, t1),
            ms(t1, t2),
            ms(t2, t4),
            ms(t3, t4),
            if sent.is_ok() { "ok" } else { "error" },
        );
        if std::fs::metadata(&self.log).is_ok_and(|m| m.len() > TAP_LOG_CAP) {
            let _ = std::fs::remove_file(&self.log);
        }
        use std::io::Write;
        if let Ok(mut f) = std::fs::OpenOptions::new().create(true).append(true).open(&self.log) {
            let _ = f.write_all(line.as_bytes());
        }
        Ok(sent?)
    }

    /// One finger: down at `from`, held for `hold` (then reported once more at
    /// `from`, so a long-press recognizer sees a finger that stayed), moved to
    /// `to` over `travel` with one report per `FRAME`, and lifted at `to`.
    /// Reports go out on a schedule from the first contact rather than one sleep
    /// after another, so slow reports do not stretch the gesture.
    /// Answers how many contact reports were sent.
    async fn swipe(&mut self, from: (u16, u16), to: (u16, u16), travel: Duration, hold: Duration) -> R<u32> {
        let hid = self.touch().await?;
        let start = tokio::time::Instant::now();
        hid.send_touchscreen(TOUCHSCREEN_STATE_CONTACT, from.0, from.1, None).await?;
        let mut sent = 1;
        if !hold.is_zero() {
            tokio::time::sleep_until(start + hold).await;
            hid.send_touchscreen(TOUCHSCREEN_STATE_CONTACT, from.0, from.1, None).await?;
            sent += 1;
        }
        let steps = ((travel.as_millis() / FRAME.as_millis()) as u32).max(1);
        let lerp = |a: u16, b: u16, t: f64| (a as f64 + (b as f64 - a as f64) * t).round() as u16;
        for i in 1..=steps {
            tokio::time::sleep_until(start + hold + travel * i / steps).await;
            let t = i as f64 / steps as f64;
            hid.send_touchscreen(TOUCHSCREEN_STATE_CONTACT, lerp(from.0, to.0, t), lerp(from.1, to.1, t), None).await?;
            sent += 1;
        }
        hid.send_touchscreen(TOUCHSCREEN_STATE_RELEASE, to.0, to.1, None).await?;
        Ok(sent)
    }

    /// Press and release a named hardware button (see `BUTTONS`).
    async fn button(&mut self, name: &str) -> R<Json> {
        let &(_, usage, hold) = BUTTONS.iter().find(|b| b.0 == name).ok_or_else(|| {
            format!("unknown button '{name}'; buttons: {}", BUTTONS.iter().map(|b| b.0).collect::<Vec<_>>().join(", "))
        })?;
        let b = self.buttons().await?;
        b.send_button(0x0C, usage, ButtonState::Down).await?;
        tokio::time::sleep(Duration::from_millis(hold)).await;
        b.send_button(0x0C, usage, ButtonState::Up).await?;
        Ok(json!({}))
    }

    /// `request` is the command line after the udid: `[op, args…]`.
    async fn run(&mut self, request: &[String]) -> R<Json> {
        let op = request.first().map(String::as_str).ok_or(USAGE)?;
        let num = |i: usize| -> R<u64> { Ok(request.get(i).ok_or(USAGE)?.parse()?) };
        let d = &mut self.d;
        match op {
            "probe" => {
                let has = |name: &str| d.rsd.services.contains_key(name);
                Ok(json!({"services": {
                    "display": has(&DisplayServiceClient::rsd_service_name()),
                    "touch": has(&UniversalHidServiceClient::rsd_service_name()),
                    "buttons": has(&IndigoHidClient::rsd_service_name()),
                    "accessibility": has(ax::SERVICE),
                    "screenshot": has(&ScreenCaptureServiceClient::rsd_service_name()),
                    "instruments": has(&RemoteServerClient::rsd_service_name()),
                }}))
            }
            "tree" => {
                // A walk on the held subscription first (~0.1-0.3 s); the dumps
                // of a new subscription (~2 s) when the walk fails or `fresh` is
                // asked for. Which one answered is part of the answer.
                let t0 = Instant::now();
                let walked = match request.get(1).map(String::as_str) {
                    Some("fresh") => Err("a fresh read was asked for".into()),
                    _ => self.walk().await,
                };
                let mut out = match walked {
                    Ok(tree) => {
                        let mut out = tree.json();
                        out["via"] = "walk".into();
                        out
                    }
                    Err(e) => {
                        let d = &mut self.d;
                        let fresh = ax::read(&mut d.adapter, &d.rsd, Duration::from_millis(8000), Duration::from_millis(1500))
                            .await
                            .and_then(|t| t.ok_or_else(|| "no accessibility tree within 8000 ms".into()));
                        let tree = fresh.map_err(|f| format!("{f} (the walk before it: {e})"))?;
                        let mut out = tree.json();
                        out["via"] = "fresh".into();
                        out["walkFailed"] = e.to_string().into();
                        out["subscriptions"] = tree.subscriptions.into();
                        out
                    }
                };
                out["readMs"] = (t0.elapsed().as_millis() as u64).into();
                // A dump names a root only by pid; say which app that pid is.
                let unnamed: Vec<u64> = out["apps"]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .filter(|a| a["bundleId"].is_null())
                    .filter_map(|a| a["pid"].as_u64())
                    .filter(|p| !self.owners.contains_key(p))
                    .collect();
                if !unnamed.is_empty() {
                    let found = bundle_ids(&mut self.d, &unnamed).await?;
                    self.owners.extend(found);
                }
                for app in out["apps"].as_array_mut().into_iter().flatten() {
                    if let Some(owner) = app["pid"].as_u64().and_then(|p| self.owners.get(&p)).filter(|_| app["bundleId"].is_null()) {
                        app["bundleId"] = owner.clone().into();
                    }
                }
                Ok(out)
            }
            "tap" => {
                let (x, y) = (num(1)?, num(2)?);
                if x > 65535 || y > 65535 {
                    return Err("tap coordinates are normalized to 0..=65535".into());
                }
                self.tap(x as u16, y as u16).await?;
                Ok(json!({}))
            }
            "swipe" => {
                let (x1, y1, x2, y2) = (num(1)?, num(2)?, num(3)?, num(4)?);
                let (move_ms, hold_ms) = (num(5)?, num(6)?);
                if [x1, y1, x2, y2].iter().any(|&v| v > 65535) {
                    return Err("swipe coordinates are normalized to 0..=65535".into());
                }
                let frames = self
                    .swipe((x1 as u16, y1 as u16), (x2 as u16, y2 as u16), Duration::from_millis(move_ms), Duration::from_millis(hold_ms))
                    .await?;
                Ok(json!({"frames": frames}))
            }
            "home" => self.button("home").await,
            "button" => self.button(request.get(1).ok_or(USAGE)?).await,
            "launch" => {
                let bundle = request.get(1).ok_or(USAGE)?;
                let mut remote: RemoteServerClient<Box<dyn ReadWrite>> =
                    RemoteServerClient::connect_rsd(&mut d.adapter, &mut d.rsd).await?;
                let mut control = ProcessControlClient::new(&mut remote).await?;
                // KillExisting=false: a running app is brought forward as it is.
                let pid = control.launch_app(bundle.as_str(), None, None, false, false).await?;
                Ok(json!({"pid": pid}))
            }
            "screenshot" => {
                let path = request.get(1).ok_or(USAGE)?;
                let mut shot: ScreenCaptureServiceClient<Box<dyn ReadWrite>> =
                    ScreenCaptureServiceClient::connect_rsd(&mut d.adapter, &mut d.rsd).await?;
                let png = shot.take_screenshot(None, ImageFormat::Png).await?;
                std::fs::write(path, &png)?;
                Ok(json!({"bytes": png.len()}))
            }
            "paste" => {
                // Put `text` on the pasteboard and press Cmd+V. What was there is
                // written to `save` first, so `pasteboard-restore` can put it back.
                let (text, save) = (request.get(1).ok_or(USAGE)?, request.get(2).ok_or(USAGE)?);
                let mut pb: PasteboardServiceClient<Box<dyn ReadWrite>> =
                    PasteboardServiceClient::connect_rsd(&mut d.adapter, &mut d.rsd).await?;
                let held = pb.get(GENERAL_PASTEBOARD).await?;
                let types: Vec<String> = held.items.iter().flat_map(|i| i.types.clone()).collect();
                // Only plain text or one image can be written back; anything else
                // the pasteboard held is named, so the caller can say it was lost.
                let (kind, uti) = if let Some(old) = held.text() {
                    std::fs::write(save, old)?;
                    ("text", None)
                } else if let Some((uti, bytes)) = held.image() {
                    std::fs::write(save, bytes)?;
                    ("image", Some(uti))
                } else {
                    ((if types.is_empty() { "empty" } else { "unrestorable" }), None)
                };
                let restorable = |t: &String| match kind {
                    "text" => t.ends_with("plain-text") || t == "public.text",
                    "image" => Some(t.as_str()) == uti,
                    _ => false,
                };
                let lost: Vec<&String> = types.iter().filter(|t| !restorable(t)).collect();
                pb.set_text(text, GENERAL_PASTEBOARD).await?;
                let b = self.buttons().await?;
                // Keyboard page usages: 0xE3 left GUI (Cmd), 0x19 'v'.
                b.send_keyboard(0xE3, ButtonState::Down).await?;
                b.send_keyboard(0x19, ButtonState::Down).await?;
                tokio::time::sleep(Duration::from_millis(50)).await;
                b.send_keyboard(0x19, ButtonState::Up).await?;
                b.send_keyboard(0xE3, ButtonState::Up).await?;
                Ok(json!({"saved": kind, "uti": uti, "lost": lost}))
            }
            "pasteboard-restore" => {
                // pasteboard-restore <saved> <uti|-> <save>, as `paste` reported them.
                let (kind, uti, save) = (request.get(1).ok_or(USAGE)?, request.get(2).ok_or(USAGE)?, request.get(3).ok_or(USAGE)?);
                let mut pb: PasteboardServiceClient<Box<dyn ReadWrite>> =
                    PasteboardServiceClient::connect_rsd(&mut d.adapter, &mut d.rsd).await?;
                match kind.as_str() {
                    "text" => pb.set_text(&std::fs::read_to_string(save)?, GENERAL_PASTEBOARD).await?,
                    "image" => pb.set_image(&std::fs::read(save)?, uti, GENERAL_PASTEBOARD).await?,
                    // There is no "clear"; an empty string is the nearest state.
                    _ => pb.set_text("", GENERAL_PASTEBOARD).await?,
                }
                Ok(json!({}))
            }
            _ => Err(USAGE.into()),
        }
    }
}

/// Bundle id for each of `pids`, through the instruments service: the pid's
/// executable, matched against the installed apps' bundle paths. Only a read
/// from dumps needs this; a walk asks the application element itself.
/// SpringBoard is not an installed app, so it is recognised by its executable.
/// Neither is any other system app (Settings, Safari, …): the instruments
/// listing holds user apps and plug-ins only (measured on iOS 27.0.1: 94 user
/// apps, 1040 plug-ins, no system app), so such a pid stays unnamed here.
/// (CoreDevice's own process list was measured to hang on a device whose app
/// service had wedged, while instruments kept answering.)
async fn bundle_ids(d: &mut Device, pids: &[u64]) -> R<HashMap<u64, String>> {
    let mut remote: RemoteServerClient<Box<dyn ReadWrite>> = RemoteServerClient::connect_rsd(&mut d.adapter, &mut d.rsd).await?;
    let mut exes = vec![];
    {
        let mut info = DeviceInfoClient::new(&mut remote).await?;
        for &pid in pids {
            exes.push((pid, info.execname_for_pid(pid as u32).await?));
        }
    }
    let installed = ApplicationListingClient::new(&mut remote).await?.installed_applications().await?;
    let mut out = HashMap::new();
    for (pid, exe) in exes {
        let bundle = if exe.ends_with(SPRINGBOARD_EXE) {
            Some(SPRINGBOARD.to_owned())
        } else {
            installed.iter().find_map(|app| {
                let path = app.get("BundlePath")?.as_string()?.trim_end_matches('/');
                exe.starts_with(&format!("{path}/")).then(|| app.get("CFBundleIdentifier")?.as_string().map(str::to_owned))?
            })
        };
        if let Some(b) = bundle {
            out.insert(pid, b);
        }
    }
    Ok(out)
}

/// backboardd dispatches reports from the CoreDevice HID services only while a
/// display media stream is open. The RTP is never read; the stream is the gate.
///
/// Adapted from idevice tools/src/coredevice_stream.rs (MIT, jkcoxson/idevice).
struct MediaStream {
    client: DisplayServiceClient<Box<dyn ReadWrite>>,
    _sockets: (UdpSocketHandle, UdpSocketHandle),
}

impl MediaStream {
    async fn start(d: &mut Device) -> R<MediaStream> {
        let mut client = DisplayServiceClient::connect_rsd(&mut d.adapter, &mut d.rsd).await?;
        let audio = d.adapter.bind_udp(0).await?;
        let video = d.adapter.bind_udp(0).await?;
        let (host, peer) = (d.adapter.host_ip().to_string(), d.adapter.peer_ip().to_string());
        let info = CallInfoBlob {
            call_id: 0,
            client_version: 1,
            device_type: "Mac17,7".into(),
            framework_version: "2205.3.1".into(),
            os_version: "25F71".into(),
            device_name: None,
            audio_device_uid: None,
        };
        let session = uuid::Uuid::new_v4();
        let id = || uuid::Uuid::new_v4().to_string().to_uppercase();
        let offer = build_screen_audio_offer(&id(), &info)?;
        client.start_media_stream(build_start_audio_parameters(&host, audio.local_port(), &peer, 50000, offer, 140, session)).await?;
        let offer = build_screen_video_offer(&id(), &info, uuid::Uuid::new_v4().as_u128() as u32)?;
        client.start_media_stream(build_start_video_parameters(&host, video.local_port(), &peer, 50001, offer, 140, 1, session)).await?;
        tokio::time::sleep(MEDIA_SETTLE).await;
        Ok(MediaStream { client, _sockets: (audio, video) })
    }

    async fn stop(mut self) {
        let _ = self.client.stop_media_stream().await;
    }
}
