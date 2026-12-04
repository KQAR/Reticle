//! The device's own cross-process accessibility tree (remoteAX), read over DTX.
//!
//! Wire shape, measured on iOS 27.0.1: every DTX message's first auxiliary value
//! is an NSKeyedArchive whose root is NSData holding a SECOND archive. A tree
//! arrives as an `AXPTranslatorResponse` with `associatedRequestType == 11` whose
//! `resultData.treeDump` is a list of further responses:
//!
//! * type 4 — an application root (`objectID`, `pid`)
//! * type 5 — one element: `associatedTranslationObject.objectID` plus a
//!   dictionary of integer attribute -> value (see `apply`)
//!
//! A subscription is pushed these dumps once, when it opens: the first carries
//! elements, frames and labels; a second one ~0.5 s later adds the element types
//! and identifiers for the same object ids (and sometimes never comes). A screen
//! change pushes nothing (measured; see docs/roadmap.md). So `read` opens a new
//! subscription per tree, while `Subscription::walk` asks the same questions
//! itself — one request per element, the answers shaped like the dump's entries
//! — and can do so again on the same subscription. Request layout and request
//! type numbers follow Pinky's notes (Apache-2.0, a design reference).

use futures::FutureExt;
use idevice::{
    ReadWrite,
    dvt::message::{Aux, AuxValue, Message, MessageHeader, PayloadHeader},
    rsd::RsdHandshake,
    tcp::handle::AdapterHandle,
};
use plist::Value;
use serde_json::{Map, Value as Json, json};
use std::collections::BTreeMap;
use std::panic::AssertUnwindSafe;
use std::time::{Duration, Instant};
use tokio::io::AsyncWriteExt;

use crate::R;

pub const SERVICE: &str = "com.apple.accessibility.axAuditDaemon.remoteAXService";

// ---- archive access ---------------------------------------------------------

/// One NSKeyedArchive, UIDs left in place and resolved on access. A generic
/// NSObject decoder would lose the translation-object graph the ids live in.
pub struct Archive {
    objects: Vec<Value>,
    root: Value,
}

impl Archive {
    pub fn parse(bytes: &[u8]) -> Option<Archive> {
        let v = Value::from_reader(std::io::Cursor::new(bytes)).ok()?;
        let d = v.as_dictionary()?;
        Some(Archive { objects: d.get("$objects")?.as_array()?.clone(), root: d.get("$top")?.as_dictionary()?.get("root")?.clone() })
    }

    fn resolve<'a>(&'a self, v: &'a Value) -> &'a Value {
        match v {
            Value::Uid(u) => self.objects.get(u.get() as usize).unwrap_or(v),
            _ => v,
        }
    }

    pub fn root(&self) -> &Value {
        self.resolve(&self.root)
    }

    /// An object's own field, or — for an archived NSDictionary — the value
    /// under that string key.
    fn field<'a>(&'a self, v: &'a Value, name: &str) -> Option<&'a Value> {
        let d = self.resolve(v).as_dictionary()?;
        if let Some(x) = d.get(name) {
            return Some(self.resolve(x));
        }
        self.entries(v).into_iter().find(|(k, _)| k.as_string() == Some(name)).map(|(_, x)| x)
    }

    pub fn data<'a>(&'a self, v: &'a Value) -> Option<&'a [u8]> {
        let v = self.resolve(v);
        v.as_data().or_else(|| self.field(v, "NS.data")?.as_data())
    }

    /// Object ids exceed i64, so integers are read unsigned-first.
    fn uint(&self, v: &Value) -> Option<u64> {
        match self.resolve(v) {
            Value::Integer(i) => i.as_unsigned().or_else(|| i.as_signed().map(|s| s as u64)),
            Value::Boolean(b) => Some(*b as u64),
            Value::Real(r) if *r >= 0.0 => Some(*r as u64),
            _ => None,
        }
    }

    fn text(&self, v: &Value) -> Option<String> {
        let v = self.resolve(v);
        match v {
            Value::String(s) => Some(s.clone()),
            Value::Integer(i) => Some(i.to_string()),
            Value::Real(r) => Some(r.to_string()),
            Value::Dictionary(_) => ["NS.string", "NS.rectval", "NS.pointval", "NS.sizeval"]
                .iter()
                .find_map(|k| self.field(v, k).and_then(|s| s.as_string().map(str::to_owned))),
            _ => None,
        }
    }

    fn array<'a>(&'a self, v: &'a Value) -> Vec<&'a Value> {
        match self.resolve(v) {
            Value::Array(items) => items.iter().map(|x| self.resolve(x)).collect(),
            d @ Value::Dictionary(_) => self
                .field(d, "NS.objects")
                .and_then(Value::as_array)
                .map(|items| items.iter().map(|x| self.resolve(x)).collect())
                .unwrap_or_default(),
            _ => vec![],
        }
    }

    fn entries<'a>(&'a self, v: &'a Value) -> Vec<(&'a Value, &'a Value)> {
        let Some(d) = self.resolve(v).as_dictionary() else { return vec![] };
        let keys = d.get("NS.keys").map(|x| self.resolve(x)).and_then(Value::as_array);
        let vals = d.get("NS.objects").map(|x| self.resolve(x)).and_then(Value::as_array);
        match (keys, vals) {
            (Some(k), Some(o)) => k.iter().zip(o).map(|(k, o)| (self.resolve(k), self.resolve(o))).collect(),
            _ => vec![],
        }
    }
}

/// Numbers out of a Foundation geometry string: "{{0, 0}, {428, 926}}".
fn numbers(s: &str) -> Vec<f64> {
    s.split(|c: char| !(c.is_ascii_digit() || matches!(c, '.' | '-' | 'e' | 'E' | '+')))
        .filter_map(|t| t.parse::<f64>().ok())
        .filter(|n| n.is_finite())
        .collect()
}

// ---- tree -------------------------------------------------------------------

#[derive(Default)]
pub struct Node {
    attrs: Map<String, Json>,
    children: Vec<Target>,
    visible_children: Vec<Target>,
}

#[derive(Default)]
pub struct Tree {
    pub nodes: BTreeMap<u64, Node>,
    /// Application roots in the order the device reported them, with their pid.
    pub apps: Vec<(u64, Option<u64>)>,
    /// How many subscriptions it took to get the tree.
    pub subscriptions: u32,
}

impl Tree {
    /// Fold one inner archive in. Returns whether it carried a tree dump.
    pub fn absorb(&mut self, a: &Archive) -> bool {
        let root = a.root();
        if a.field(root, "associatedRequestType").and_then(|v| a.uint(v)) != Some(11) {
            return false;
        }
        let Some(dump) = a.field(root, "resultData").and_then(|r| a.field(r, "treeDump")) else {
            return false;
        };
        for response in a.array(dump) {
            let Some(data) = a.field(response, "resultData") else { continue };
            match a.field(response, "associatedRequestType").and_then(|v| a.uint(v)) {
                Some(4) => {
                    let Some(id) = a.field(data, "objectID").and_then(|v| a.uint(v)) else { continue };
                    let pid = a.field(data, "pid").and_then(|v| a.uint(v));
                    if !self.apps.iter().any(|(r, _)| *r == id) {
                        self.apps.push((id, pid));
                    }
                }
                Some(5) => {
                    let Some(id) =
                        a.field(response, "associatedTranslationObject").and_then(|o| a.field(o, "objectID")).and_then(|v| a.uint(v))
                    else {
                        continue;
                    };
                    let node = self.nodes.entry(id).or_default();
                    for (key, value) in a.entries(data) {
                        if let Some(attribute) = a.uint(key) {
                            apply(a, node, attribute, value);
                        }
                    }
                }
                _ => {}
            }
        }
        true
    }

    /// At least one application root with something under it.
    pub fn ready(&self) -> bool {
        self.apps.iter().any(|(id, _)| self.nodes.contains_key(id)) && self.nodes.len() > 1
    }

    pub fn json(&self) -> Json {
        let apps: Vec<Json> = self
            .apps
            .iter()
            .map(|(id, pid)| {
                let mut app = json!({"id": id.to_string(), "pid": pid});
                // A walk asks the application element for its bundle id.
                if let Some(bundle) = self.nodes.get(id).and_then(|n| n.attrs.get("bundleId")) {
                    app["bundleId"] = bundle.clone();
                }
                app
            })
            .collect();
        let nodes: Map<String, Json> = self
            .nodes
            .iter()
            .map(|(id, n)| {
                let mut o = n.attrs.clone();
                // On-screen children when the device names them; the full list
                // otherwise. The full list on SpringBoard includes every page.
                let kids = if n.visible_children.is_empty() { &n.children } else { &n.visible_children };
                o.insert("children".into(), json!(kids.iter().map(|k| k.id.to_string()).collect::<Vec<_>>()));
                (id.to_string(), Json::Object(o))
            })
            .collect();
        json!({"apps": apps, "nodes": nodes})
    }
}

/// Attribute ids, measured: 3/33 label (33 wins), 6 bundle id, 25 identifier,
/// 42 placeholder, 53 value, 8 children, 9 visible children, 21 frame,
/// 27 enabled, 61 element type (XCUIElementType numbering), 77 traits.
fn apply(a: &Archive, node: &mut Node, attribute: u64, value: &Value) {
    let text_field = match attribute {
        33 => Some("label"),
        3 if !node.attrs.contains_key("label") => Some("label"),
        6 => Some("bundleId"),
        25 => Some("identifier"),
        42 => Some("placeholder"),
        53 => Some("value"),
        _ => None,
    };
    if let Some(name) = text_field {
        if let Some(t) = a.text(value).filter(|t| !t.is_empty()) {
            node.attrs.insert(name.into(), t.into());
        }
        return;
    }
    match attribute {
        8 | 9 => {
            let ids = a.array(value).into_iter().filter_map(|v| object(a, v)).collect();
            if attribute == 8 { node.children = ids } else { node.visible_children = ids }
        }
        21 => {
            let n = a.text(value).map(|s| numbers(&s)).unwrap_or_default();
            if n.len() == 4 {
                node.attrs.insert("frame".into(), json!(n));
            }
        }
        27 => {
            if let Some(b) = a.uint(value) {
                node.attrs.insert("enabled".into(), (b != 0).into());
            }
        }
        61 | 77 => {
            if let Some(n) = a.uint(value) {
                node.attrs.insert((if attribute == 61 { "elementType" } else { "traits" }).into(), n.into());
            }
        }
        _ => {}
    }
}

// ---- DTX session ------------------------------------------------------------

async fn call(s: &mut Box<dyn ReadWrite>, id: u32, selector: &str, arg: Value, reply: bool) -> R<()> {
    let m = Message::new(
        MessageHeader::new(0, 1, id, 0, 0, reply),
        PayloadHeader::method_invocation(),
        Some(Aux::from_values(vec![AuxValue::archived_value(arg)])),
        Some(selector.into()),
    );
    s.write_all(&m.serialize()).await?;
    Ok(())
}

/// Answer a message that expects a reply; the daemon stops sending otherwise.
/// Header words: 16 identifier, 20 conversation index, 28 expects-reply.
async fn acknowledge(s: &mut Box<dyn ReadWrite>, m: &Message) -> R<()> {
    let h = m.message_header.serialize();
    let word = |o: usize| u32::from_le_bytes(h[o..o + 4].try_into().unwrap());
    if word(28) == 0 {
        return Ok(());
    }
    let ack = Message::new(
        MessageHeader::new(0, 1, word(16), word(20) + 1, -m.message_header.channel, false),
        PayloadHeader::default(),
        None,
        None,
    );
    s.write_all(&ack.serialize()).await?;
    Ok(())
}

/// How long one subscription may stay silent before it is dropped and opened
/// again. Measured: the first tree arrives about 1.1 s after subscribing.
const RESUBSCRIBE: Duration = Duration::from_secs(3);

/// After a tree, how long a silence ends the read. Measured: the follow-up dump
/// comes ~0.5 s after the first.
const QUIET: Duration = Duration::from_millis(800);

/// Read the tree from the dumps a NEW subscription is pushed. A subscription
/// that yields no tree within `RESUBSCRIBE`, or whose DTX stream the parser
/// cannot read, is dropped and opened again until `wait` runs out; what earlier
/// subscriptions folded in is kept. Once a tree is there, dumps keep being
/// folded in until one adds nothing, none comes for `QUIET`, or `linger` passes.
/// `None` when no tree arrived within `wait`.
pub async fn read(adapter: &mut AdapterHandle, rsd: &RsdHandshake, wait: Duration, linger: Duration) -> R<Option<Tree>> {
    let deadline = Instant::now() + wait;
    let mut tree = Tree::default();
    let mut last_error = None;
    while Instant::now() < deadline {
        tree.subscriptions += 1;
        let window = deadline.min(Instant::now() + RESUBSCRIBE);
        let got = match Subscription::open(adapter, rsd).await {
            Ok(mut sub) => {
                let got = sub.dumps(&mut tree, window, linger).await;
                sub.close().await;
                got
            }
            Err(e) => Err(e),
        };
        match got {
            Ok(true) => return Ok(Some(tree)),
            Ok(false) => {}
            Err(e) => last_error = Some(e),
        }
    }
    match last_error {
        Some(e) => Err(format!("no accessibility tree within {} ms: {e}", wait.as_millis()).into()),
        None => Ok(None),
    }
}

/// How long one request may go unanswered. Answers come in 5–60 ms over USB.
/// An answer carries no request id, so one that comes after this would be read
/// as the answer to the NEXT request: a subscription that missed one is never
/// asked again (`Subscription::broken`).
const ANSWER: Duration = Duration::from_secs(2);

/// A walk that runs longer than this stops between two requests, so no answer
/// is left in flight, and the read falls back to the dumps of a new
/// subscription (~2 s whatever the screen holds), which is then the cheaper path.
const WALK_BUDGET: Duration = Duration::from_millis(1500);

/// A new subscription is pushed two dumps (~1.1 s and ~0.5 s after it opens),
/// and while the device builds them a request waits behind them: measured
/// 240–680 ms answers instead of ~8 ms, which pushed a 55-element walk past
/// `WALK_BUDGET`. The first walk on a subscription goes before they start; a
/// later one first lets them arrive, waiting at most until this long after the
/// subscription opened.
const SETTLE: Duration = Duration::from_secs(3);

/// Deeper than this a walk does not descend (a cycle the id check missed).
const WALK_DEPTH: usize = 40;

/// Attributes a walk asks of every element: everything `apply` reads but the
/// bundle id (6), which is asked only of an application element and of an
/// element of another process, where it names the owner.
const WALK_ATTRS: [u64; 11] = [8, 9, 21, 33, 3, 25, 53, 61, 77, 27, 42];
const ATTR_BUNDLE_ID: u64 = 6;

/// Request types (`-[AXPTranslator processTranslatorRequest:]`, as Pinky's notes
/// list them): 1 an application's element by pid, 4 the frontmost application's
/// element, 5 several attributes of one element, 11 a tree dump.
const REQ_APP: u64 = 1;
const REQ_FRONTMOST: u64 = 4;
const REQ_ATTRIBUTES: u64 = 5;
const REQ_TREE_DUMP: u64 = 11;

/// Why a walk did not produce a tree.
#[derive(Debug)]
pub enum WalkError {
    /// The device answered, but named no application in front; walk from
    /// SpringBoard's element instead (`walk(Some(pid))`).
    NoFront,
    /// The walk ran past `WALK_BUDGET` and stopped cleanly; the subscription is
    /// still usable.
    Budget(usize),
    /// Anything else; the subscription must not be asked again.
    Failed(String),
}

impl std::fmt::Display for WalkError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            WalkError::NoFront => write!(f, "no frontmost application"),
            WalkError::Budget(n) => write!(f, "walk passed {} ms after {n} elements", WALK_BUDGET.as_millis()),
            WalkError::Failed(e) => write!(f, "{e}"),
        }
    }
}

impl std::error::Error for WalkError {}

/// One open remoteAX connection with `clientNeedsAccessibility` on.
///
/// Two ways to read the tree from it: the dumps the device pushes once, when it
/// opens (`dumps`), and a request/answer walk (`walk`) that can be repeated for
/// as long as it stays open. Screen changes are NOT pushed (measured, see
/// docs/roadmap.md), so only the walk answers "what is on screen now" twice.
pub struct Subscription {
    s: Box<dyn ReadWrite>,
    next_id: u32,
    opened: Instant,
    /// Tree dumps seen so far (`SETTLE`), and walks completed.
    dumps: u32,
    walks: u32,
    /// A request went unanswered or was answered with something else; nothing
    /// read from here can be matched to a request any more.
    broken: bool,
}

impl Subscription {
    pub async fn open(adapter: &mut AdapterHandle, rsd: &RsdHandshake) -> R<Subscription> {
        let port = rsd.services.get(SERVICE).ok_or("remoteAX is not advertised (developer disk image not mounted?)")?.port;
        let mut s: Box<dyn ReadWrite> = Box::new(adapter.connect(port).await?);
        let mut caps = plist::Dictionary::new();
        caps.insert("com.apple.private.DTXBlockCompression".into(), 0.into());
        caps.insert("com.apple.private.DTXConnection".into(), 1.into());
        call(&mut s, 1, "_notifyOfPublishedCapabilities:", Value::Dictionary(caps), false).await?;
        call(&mut s, 2, "clientNeedsAccessibility:", true.into(), true).await?;
        Ok(Subscription { s, next_id: 3, opened: Instant::now(), dumps: 0, walks: 0, broken: false })
    }

    pub fn usable(&self) -> bool {
        !self.broken
    }

    pub async fn close(mut self) {
        let id = self.next_id;
        let _ = call(&mut self.s, id, "clientNeedsAccessibility:", false.into(), true).await;
        let _ = self.s.shutdown().await;
    }

    /// The next inner archive the device sends, acknowledged. `None` once
    /// `until` passes.
    async fn next(&mut self, until: Instant) -> R<Option<Archive>> {
        loop {
            let left = until.saturating_duration_since(Instant::now());
            if left.is_zero() {
                return Ok(None);
            }
            // The parser slices on lengths read off the wire and panics on a short
            // or malformed message.
            let read = AssertUnwindSafe(Message::from_reader(&mut self.s)).catch_unwind();
            let m = match tokio::time::timeout(left, read).await {
                Err(_) => return Ok(None),
                Ok(Err(_)) => return Err("the remoteAX stream could not be parsed".into()),
                Ok(Ok(m)) => m?,
            };
            acknowledge(&mut self.s, &m).await?;
            let Some(AuxValue::Array(bytes)) = m.aux.as_ref().and_then(|a| a.values.first()) else { continue };
            let Some(outer) = Archive::parse(bytes) else { continue };
            if let Some(inner) = outer.data(outer.root()).and_then(Archive::parse) {
                return Ok(Some(inner));
            }
        }
    }

    /// Fold the dumps this subscription is pushed into `tree`. `Ok(true)` once a
    /// tree arrived (whatever happened after); `Ok(false)` when `window` passed
    /// without one.
    async fn dumps(&mut self, tree: &mut Tree, window: Instant, linger: Duration) -> R<bool> {
        let mut first: Option<Instant> = None;
        let mut last = Instant::now();
        let result: R<()> = async {
            loop {
                let until = first.map_or(window, |at| (at + linger).min(last + QUIET));
                let Some(inner) = self.next(until).await? else { return Ok(()) };
                let before = first.map(|_| tree.json());
                if !tree.absorb(&inner) {
                    continue;
                }
                last = Instant::now();
                match before {
                    None if tree.ready() => first = Some(Instant::now()),
                    Some(before) if before == tree.json() => return Ok(()),
                    _ => {}
                }
            }
        }
        .await;
        if first.is_some() {
            return Ok(true);
        }
        result.map(|_| false)
    }

    /// Send one request and return its answer. Pushed dumps and notifications
    /// that arrive meanwhile are skipped; anything else, or no answer within
    /// `ANSWER`, breaks the subscription.
    async fn ask(&mut self, kind: u64, target: Option<(Target, bool)>, params: Option<(&str, Value)>) -> R<Archive> {
        if self.broken {
            return Err("this remoteAX subscription lost track of its answers".into());
        }
        self.next_id += 1;
        let id = self.next_id;
        let sent = match request(kind, target, params) {
            Ok(bytes) => call(&mut self.s, id, "processDataFromHost:", Value::Data(bytes), false).await,
            Err(e) => Err(e),
        };
        let answer: R<Archive> = async {
            sent?;
            let until = Instant::now() + ANSWER;
            loop {
                let a =
                    self.next(until).await?.ok_or_else(|| format!("no answer to request type {kind} within {} ms", ANSWER.as_millis()))?;
                let root = a.root();
                let notification = a.field(root, "notification").and_then(|v| a.uint(v)).unwrap_or(0);
                match a.field(root, "associatedRequestType").and_then(|v| a.uint(v)) {
                    _ if notification != 0 => continue,
                    Some(REQ_TREE_DUMP) => self.dumps += 1,
                    None => continue,
                    Some(t) if t == kind => return Ok(a),
                    Some(t) => return Err(format!("answer to request type {t} where {kind} was asked").into()),
                }
            }
        }
        .await;
        if answer.is_err() {
            self.broken = true;
        }
        answer
    }

    /// Let the dumps a young subscription is pushed arrive (see `SETTLE`). A
    /// system modal sometimes gets only one, so after the first a `QUIET`
    /// silence ends the wait too.
    async fn settle(&mut self) -> R<()> {
        let deadline = self.opened + SETTLE;
        while self.dumps < 2 {
            let until = if self.dumps == 0 { deadline } else { deadline.min(Instant::now() + QUIET) };
            let Some(a) = self.next(until).await? else { break };
            if a.field(a.root(), "associatedRequestType").and_then(|v| a.uint(v)) == Some(REQ_TREE_DUMP) {
                self.dumps += 1;
            }
        }
        Ok(())
    }

    /// Read the tree by asking: the frontmost application's element (or, with
    /// `app_pid`, that process's application element), then every element under
    /// it, breadth first, one request at a time (~8 ms each). Elements of
    /// another process that the tree hosts (the keyboard, a widget) are asked
    /// for under their own pid and carry it as `pid`.
    pub async fn walk(&mut self, app_pid: Option<u64>) -> Result<Tree, WalkError> {
        let failed = |e: Box<dyn std::error::Error + Send + Sync>| WalkError::Failed(e.to_string());
        if self.walks > 0 {
            self.settle().await.map_err(|e| {
                self.broken = true;
                failed(e)
            })?;
        }
        let started = Instant::now();
        let answer = match app_pid {
            None => self.ask(REQ_FRONTMOST, None, None).await,
            Some(pid) => self.ask(REQ_APP, None, Some(("pid", pid.into()))).await,
        }
        .map_err(failed)?;
        let object = answer.field(answer.root(), "resultData").and_then(|r| object(&answer, r));
        let Some(Target { id: root, pid: Some(pid) }) = object else {
            return Err(match app_pid {
                None => WalkError::NoFront,
                Some(p) => WalkError::Failed(format!("no application element for pid {p}")),
            });
        };
        let mut tree = Tree { apps: vec![(root, Some(pid))], ..Tree::default() };
        let mut queue = std::collections::VecDeque::from([(Target { id: root, pid: Some(pid) }, 0usize)]);
        while let Some((at, depth)) = queue.pop_front() {
            if tree.nodes.contains_key(&at.id) || depth > WALK_DEPTH {
                continue;
            }
            if started.elapsed() > WALK_BUDGET {
                return Err(WalkError::Budget(tree.nodes.len()));
            }
            let foreign = at.pid.filter(|p| *p != pid);
            let a = self
                .ask(REQ_ATTRIBUTES, Some((at, at.id == root)), Some(("attributes", attributes(at.id == root || foreign.is_some()))))
                .await
                .map_err(failed)?;
            let node = tree.nodes.entry(at.id).or_default();
            if let Some(owner) = foreign {
                node.attrs.insert("pid".into(), owner.into());
            }
            if let Some(data) = a.field(a.root(), "resultData") {
                for (key, value) in a.entries(data) {
                    if let Some(attribute) = a.uint(key) {
                        apply(&a, node, attribute, value);
                    }
                }
            }
            // A child that names no pid belongs to its parent's process.
            let kids = if node.visible_children.is_empty() { &node.children } else { &node.visible_children };
            queue.extend(kids.iter().map(|k| (Target { id: k.id, pid: k.pid.or(at.pid) }, depth + 1)));
        }
        self.walks += 1;
        Ok(tree)
    }
}

/// An element as a request names it.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Target {
    pub id: u64,
    pub pid: Option<u64>,
}

/// An `AXPTranslationObject` (or a bare object id) in an answer.
fn object(a: &Archive, v: &Value) -> Option<Target> {
    match a.uint(v) {
        Some(id) => Some(Target { id, pid: None }),
        None => Some(Target { id: a.field(v, "objectID").and_then(|x| a.uint(x))?, pid: a.field(v, "pid").and_then(|x| a.uint(x)) }),
    }
}

fn attributes(owner: bool) -> Value {
    let extra = owner.then_some(ATTR_BUNDLE_ID);
    Value::Array(WALK_ATTRS.iter().copied().chain(extra).map(Value::from).collect())
}

/// An archived `AXPTranslatorRequest`, laid out as Xcode's client sends it
/// (client type 2, the cached-tree client; layout as Pinky documents it).
fn request(kind: u64, target: Option<(Target, bool)>, params: Option<(&str, Value)>) -> R<Vec<u8>> {
    use plist::{Dictionary, Uid};
    struct Objects(Vec<Value>);
    impl Objects {
        fn add(&mut self, v: Value) -> Value {
            self.0.push(v);
            Value::Uid(Uid::new((self.0.len() - 1) as u64))
        }
        fn class(&mut self, name: &str) -> Value {
            let mut d = Dictionary::new();
            d.insert("$classname".into(), name.into());
            d.insert("$classes".into(), Value::Array(vec![name.into(), "NSObject".into()]));
            self.add(Value::Dictionary(d))
        }
        /// A plist value as archived objects: arrays become NSArrays.
        fn value(&mut self, v: Value) -> Value {
            match v {
                Value::Array(items) => {
                    let items = items.into_iter().map(|x| self.value(x)).collect();
                    let mut d = Dictionary::new();
                    d.insert("$class".into(), self.class("NSArray"));
                    d.insert("NS.objects".into(), Value::Array(items));
                    self.add(Value::Dictionary(d))
                }
                other => self.add(other),
            }
        }
    }
    let null = Value::Uid(Uid::new(0));
    let mut o = Objects(vec!["$null".into(), Value::Boolean(false)]);
    let mut root = Dictionary::new();
    for (k, v) in [("requestType", kind), ("attributeType", 0), ("actionType", 0), ("clientType", 2)] {
        root.insert(k.into(), v.into());
    }
    root.insert("translation".into(), null.clone());
    root.insert("parameters".into(), null.clone());
    if let Some((key, value)) = params {
        let value = o.value(value);
        let key = o.add(key.into());
        let mut d = Dictionary::new();
        d.insert("$class".into(), o.class("NSDictionary"));
        d.insert("NS.keys".into(), Value::Array(vec![key]));
        d.insert("NS.objects".into(), Value::Array(vec![value]));
        root.insert("parameters".into(), o.add(Value::Dictionary(d)));
    }
    if let Some((t, is_app)) = target {
        let mut d = Dictionary::new();
        d.insert("$class".into(), o.class("AXPTranslationObject"));
        d.insert("bridgeDelegateToken".into(), null.clone());
        d.insert("didPopuldateAppInfo".into(), false.into());
        d.insert("isApplicationElement".into(), is_app.into());
        d.insert("objectID".into(), o.add(t.id.into()));
        d.insert("pid".into(), t.pid.unwrap_or(0).into());
        d.insert("rawElementData".into(), null.clone());
        root.insert("translation".into(), o.add(Value::Dictionary(d)));
    }
    root.insert("$class".into(), o.class("AXPTranslatorRequest"));
    o.0[1] = Value::Dictionary(root);
    let mut top = Dictionary::new();
    top.insert("root".into(), Value::Uid(Uid::new(1)));
    let mut d = Dictionary::new();
    d.insert("$archiver".into(), "NSKeyedArchiver".into());
    d.insert("$version".into(), 100000u64.into());
    d.insert("$top".into(), Value::Dictionary(top));
    d.insert("$objects".into(), Value::Array(o.0));
    let mut bytes = vec![];
    Value::Dictionary(d).to_writer_binary(&mut bytes)?;
    Ok(bytes)
}

#[cfg(test)]
mod tests {
    use super::*;
    use plist::{Dictionary, Uid};

    /// A keyed archive of a list of objects; index 1 is the root.
    fn keyed(objects: Vec<Value>) -> Vec<u8> {
        let mut top = Dictionary::new();
        top.insert("root".into(), Value::Uid(Uid::new(1)));
        let mut d = Dictionary::new();
        d.insert("$objects".into(), Value::Array(objects));
        d.insert("$top".into(), Value::Dictionary(top));
        let mut bytes = vec![];
        Value::Dictionary(d).to_writer_binary(&mut bytes).unwrap();
        bytes
    }

    fn archive(objects: Vec<Value>) -> Archive {
        Archive::parse(&keyed(objects)).unwrap()
    }

    fn dict(pairs: &[(&str, Value)]) -> Value {
        Value::Dictionary(pairs.iter().map(|(k, v)| ((*k).to_owned(), v.clone())).collect())
    }

    fn uid(i: u64) -> Value {
        Value::Uid(Uid::new(i))
    }

    #[test]
    fn folds_an_app_root_and_an_element_with_its_attributes() {
        // 1 response(11) -> 2 {treeDump: 3} -> 3 [4, 7]
        // 4 response(4) -> 5 app object (id 900, pid 42)
        // 7 response(5) on 5 -> 8 attribute dict
        let objects = vec![
            Value::String("$null".into()),
            dict(&[("associatedRequestType", 11.into()), ("resultData", uid(2))]),
            dict(&[("NS.keys", Value::Array(vec![uid(9)])), ("NS.objects", Value::Array(vec![uid(3)]))]),
            dict(&[("NS.objects", Value::Array(vec![uid(4), uid(7)]))]),
            dict(&[("associatedRequestType", 4.into()), ("resultData", uid(5))]),
            dict(&[("objectID", uid(6)), ("pid", 42.into())]),
            Value::Integer(12155897930250627322u64.into()),
            dict(&[("associatedRequestType", 5.into()), ("associatedTranslationObject", uid(5)), ("resultData", uid(8))]),
            dict(&[
                ("NS.keys", Value::Array(vec![uid(10), uid(11), uid(12), uid(13), uid(14)])),
                ("NS.objects", Value::Array(vec![uid(15), uid(16), uid(17), uid(18), uid(19)])),
            ]),
            Value::String("treeDump".into()),
            Value::Integer(33.into()),
            Value::Integer(21.into()),
            Value::Integer(61.into()),
            Value::Integer(27.into()),
            Value::Integer(8.into()),
            Value::String("Allow".into()),
            dict(&[("NS.rectval", uid(20)), ("NS.special", 3.into())]),
            Value::Integer(9.into()),
            Value::Boolean(false),
            dict(&[("NS.objects", Value::Array(vec![uid(5)]))]),
            Value::String("{{10, 20.5}, {300, 44}}".into()),
        ];
        let mut tree = Tree::default();
        assert!(tree.absorb(&archive(objects)));
        assert_eq!(tree.apps, vec![(12155897930250627322, Some(42))]);
        let out = tree.json();
        let node = &out["nodes"]["12155897930250627322"];
        assert_eq!(node["label"], "Allow");
        assert_eq!(node["frame"], json!([10.0, 20.5, 300.0, 44.0]));
        assert_eq!(node["elementType"], 9);
        assert_eq!(node["enabled"], false);
        assert_eq!(node["children"], json!(["12155897930250627322"]));
    }

    #[test]
    fn ignores_a_response_that_is_not_a_tree() {
        let objects = vec![Value::String("$null".into()), dict(&[("associatedRequestType", 2.into()), ("resultData", uid(0))])];
        let mut tree = Tree::default();
        assert!(!tree.absorb(&archive(objects)));
        assert!(!tree.ready());
    }

    #[test]
    fn reads_foundation_geometry_strings() {
        assert_eq!(numbers("{{0, 0}, {428, 926}}"), vec![0.0, 0.0, 428.0, 926.0]);
        assert_eq!(numbers("{-1.5, 2e1}"), vec![-1.5, 20.0]);
    }

    // ---- a walk against a scripted device ----------------------------------

    /// One message as the device sends it: an archive whose root is NSData
    /// holding the response archive.
    fn pushed(response: Vec<Value>) -> Vec<u8> {
        Message::new(
            MessageHeader::new(0, 1, 99, 0, 0, false),
            PayloadHeader::method_invocation(),
            Some(Aux::from_values(vec![AuxValue::archived_value(Value::Data(keyed(response)))])),
            Some("processDataFromRemoteDevice:".into()),
        )
        .serialize()
    }

    fn answer(kind: u64, data: Vec<Value>) -> Vec<u8> {
        let mut objects = vec![Value::String("$null".into()), dict(&[("associatedRequestType", kind.into()), ("resultData", uid(2))])];
        objects.extend(data);
        pushed(objects)
    }

    /// The frontmost application: element 7 of pid 42.
    fn front_app() -> Vec<u8> {
        answer(4, vec![dict(&[("objectID", uid(3)), ("pid", 42.into())]), Value::Integer(7.into())])
    }

    /// An element's attributes: its label and its children's ids.
    fn element(label: &str, children: &[u64]) -> Vec<u8> {
        let kids: Vec<Value> = (0..children.len()).map(|i| uid(7 + i as u64)).collect();
        let mut data = vec![
            dict(&[("NS.keys", Value::Array(vec![uid(3), uid(4)])), ("NS.objects", Value::Array(vec![uid(5), uid(6)]))]),
            Value::Integer(33.into()),
            Value::Integer(8.into()),
            Value::String(label.into()),
            dict(&[("NS.objects", Value::Array(kids))]),
        ];
        data.extend(children.iter().map(|c| Value::Integer((*c).into())));
        answer(5, data)
    }

    /// A subscription whose device side has already sent `script`.
    async fn scripted(script: Vec<Vec<u8>>) -> (Subscription, tokio::io::DuplexStream) {
        let (ours, mut device) = tokio::io::duplex(1 << 20);
        for m in script {
            device.write_all(&m).await.unwrap();
        }
        (Subscription { s: Box::new(ours), next_id: 3, opened: Instant::now(), dumps: 0, walks: 0, broken: false }, device)
    }

    #[tokio::test]
    async fn a_walk_skips_a_pushed_dump_and_matches_each_answer_to_its_request() {
        let dump = answer(11, vec![dict(&[("treeDump", Value::Array(vec![]))])]);
        let (mut sub, _device) = scripted(vec![front_app(), dump, element("App", &[8]), element("Leaf", &[])]).await;
        let tree = sub.walk(None).await.unwrap();
        assert_eq!(tree.apps, vec![(7, Some(42))]);
        let out = tree.json();
        assert_eq!(out["nodes"]["7"]["label"], "App");
        assert_eq!(out["nodes"]["7"]["children"], json!(["8"]));
        assert_eq!(out["nodes"]["8"]["label"], "Leaf");
        assert!(sub.usable());
        assert_eq!(sub.dumps, 1);
    }

    #[tokio::test]
    async fn an_answer_to_another_request_ends_the_subscription() {
        let (mut sub, _device) = scripted(vec![element("App", &[])]).await;
        let Err(e) = sub.walk(None).await else { panic!("a tree") };
        assert!(e.to_string().contains("answer to request type 5 where 4 was asked"), "{e}");
        assert!(!sub.usable());
        // And it is never asked again: a late answer would be misread.
        assert!(sub.walk(None).await.is_err());
    }

    #[tokio::test]
    async fn no_answer_ends_the_subscription() {
        let (mut sub, _device) = scripted(vec![]).await;
        let Err(e) = sub.walk(None).await else { panic!("a tree") };
        assert!(e.to_string().contains("no answer to request type 4"), "{e}");
        assert!(!sub.usable());
    }

    #[tokio::test]
    async fn no_frontmost_application_is_its_own_outcome() {
        let (mut sub, _device) = scripted(vec![answer(4, vec![dict(&[])])]).await;
        assert!(matches!(sub.walk(None).await, Err(WalkError::NoFront)));
        assert!(sub.usable());
    }

    #[test]
    fn a_request_names_its_element_and_the_attributes_asked() {
        let bytes =
            request(5, Some((Target { id: 12155897930250627322, pid: Some(42) }, true)), Some(("attributes", attributes(true)))).unwrap();
        let a = Archive::parse(&bytes).unwrap();
        let root = a.root();
        assert_eq!(a.field(root, "requestType").and_then(|v| a.uint(v)), Some(5));
        assert_eq!(a.field(root, "clientType").and_then(|v| a.uint(v)), Some(2));
        let t = a.field(root, "translation").unwrap();
        assert_eq!(object(&a, t), Some(Target { id: 12155897930250627322, pid: Some(42) }));
        assert_eq!(a.field(t, "isApplicationElement").and_then(|v| a.uint(v)), Some(1));
        let asked: Vec<u64> =
            a.array(a.field(a.field(root, "parameters").unwrap(), "attributes").unwrap()).iter().filter_map(|v| a.uint(v)).collect();
        assert_eq!(asked.last(), Some(&ATTR_BUNDLE_ID));
        assert_eq!(asked.len(), WALK_ATTRS.len() + 1);
    }
}
