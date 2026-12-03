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
//! The first dump carries elements, frames and labels; a second one ~0.5 s later
//! adds the element types and identifiers for the same object ids (and on a
//! system modal, sometimes nothing comes). So a reader keeps folding dumps in
//! after the first tree until they stop changing it or go quiet.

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
    children: Vec<u64>,
    visible_children: Vec<u64>,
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
        let apps: Vec<Json> = self.apps.iter().map(|(id, pid)| json!({"id": id.to_string(), "pid": pid})).collect();
        let nodes: Map<String, Json> = self
            .nodes
            .iter()
            .map(|(id, n)| {
                let mut o = n.attrs.clone();
                // On-screen children when the device names them; the full list
                // otherwise. The full list on SpringBoard includes every page.
                let kids = if n.visible_children.is_empty() { &n.children } else { &n.visible_children };
                o.insert("children".into(), json!(kids.iter().map(u64::to_string).collect::<Vec<_>>()));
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
            let ids =
                a.array(value).into_iter().filter_map(|v| a.uint(v).or_else(|| a.field(v, "objectID").and_then(|x| a.uint(x)))).collect();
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
    // Spike: answer the phone's `hostAPIVersion` with Xcode's 7 (Pinky does).
    if matches!(&m.data, Some(Value::String(s)) if s == "hostAPIVersion") && std::env::var("RETICLE_AX_HOSTAPI").as_deref() == Ok("1") {
        let AuxValue::Array(data) = AuxValue::archived_value(7u64) else { unreachable!() };
        let conv = word(20) + 1;
        let mut b = Vec::with_capacity(48 + data.len());
        for w in [0x1F3D5B79u32, 32] { b.extend_from_slice(&w.to_le_bytes()); }
        b.extend_from_slice(&0u16.to_le_bytes());
        b.extend_from_slice(&1u16.to_le_bytes());
        b.extend_from_slice(&((16 + data.len()) as u32).to_le_bytes());
        b.extend_from_slice(&word(16).to_le_bytes());
        b.extend_from_slice(&conv.to_le_bytes());
        b.extend_from_slice(&(-m.message_header.channel).to_le_bytes());
        b.extend_from_slice(&0u32.to_le_bytes());
        b.extend_from_slice(&[3, 0, 0, 0]);
        b.extend_from_slice(&0u32.to_le_bytes());
        b.extend_from_slice(&(data.len() as u32).to_le_bytes());
        b.extend_from_slice(&0u32.to_le_bytes());
        b.extend_from_slice(&data);
        s.write_all(&b).await?;
        eprintln!("answered hostAPIVersion=7");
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

/// Read the tree. A subscription that yields no tree within `RESUBSCRIBE`, or
/// whose DTX stream the parser cannot read, is dropped and opened again until
/// `wait` runs out; what earlier subscriptions folded in is kept. Once a tree is
/// there, dumps keep being folded in until one adds nothing, none comes for
/// `QUIET`, or `linger` passes. `None` when
/// no tree arrived within `wait`.
pub async fn read(adapter: &mut AdapterHandle, rsd: &RsdHandshake, wait: Duration, linger: Duration) -> R<Option<Tree>> {
    let port = rsd.services.get(SERVICE).ok_or("remoteAX is not advertised (developer disk image not mounted?)")?.port;
    let deadline = Instant::now() + wait;
    let mut tree = Tree::default();
    let mut last_error = None;
    while Instant::now() < deadline {
        tree.subscriptions += 1;
        let window = deadline.min(Instant::now() + RESUBSCRIBE);
        match subscribe(adapter, port, &mut tree, window, linger).await {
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

/// One subscription. `Ok(true)` once a tree arrived (whatever happened after);
/// `Ok(false)` when `window` passed without one.
async fn subscribe(adapter: &mut AdapterHandle, port: u16, tree: &mut Tree, window: Instant, linger: Duration) -> R<bool> {
    let mut s: Box<dyn ReadWrite> = Box::new(adapter.connect(port).await?);
    let mut caps = plist::Dictionary::new();
    caps.insert("com.apple.private.DTXBlockCompression".into(), 0.into());
    caps.insert("com.apple.private.DTXConnection".into(), 1.into());
    call(&mut s, 1, "_notifyOfPublishedCapabilities:", Value::Dictionary(caps), false).await?;
    call(&mut s, 2, "clientNeedsAccessibility:", true.into(), true).await?;

    let mut first: Option<Instant> = None;
    let mut last = Instant::now();
    let result: R<()> = async {
        loop {
            let until = first.map_or(window, |at| (at + linger).min(last + QUIET));
            let left = until.saturating_duration_since(Instant::now());
            if left.is_zero() {
                return Ok(());
            }
            // The parser slices on lengths read off the wire and panics on a short
            // or malformed message; a panic is one more reason to resubscribe.
            let read = AssertUnwindSafe(Message::from_reader(&mut s)).catch_unwind();
            let m = match tokio::time::timeout(left, read).await {
                Err(_) => return Ok(()),
                Ok(Err(_)) => return Err("the remoteAX stream could not be parsed".into()),
                Ok(Ok(m)) => m?,
            };
            acknowledge(&mut s, &m).await?;
            let Some(AuxValue::Array(bytes)) = m.aux.as_ref().and_then(|a| a.values.first()) else { continue };
            let Some(outer) = Archive::parse(bytes) else { continue };
            let Some(inner) = outer.data(outer.root()).and_then(Archive::parse) else { continue };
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
    let _ = call(&mut s, 3, "clientNeedsAccessibility:", false.into(), true).await;
    let _ = s.shutdown().await;
    if first.is_some() {
        return Ok(true);
    }
    result.map(|_| false)
}


/// Spike: an archived AXPTranslatorRequest (Pinky's `archiveAXPRequest` layout).
fn request(kind: u64, target: Option<(u64, u64, bool)>, attrs: &[u64]) -> R<Vec<u8>> {
    use plist::{Dictionary, Uid};
    let class = |n: &str| {
        let mut d = Dictionary::new();
        d.insert("$classname".into(), n.into());
        d.insert("$classes".into(), Value::Array(vec![n.into(), "NSObject".into()]));
        Value::Dictionary(d)
    };
    let o = |objs: &mut Vec<Value>, v: Value| {
        objs.push(v);
        Value::Uid(Uid::new((objs.len() - 1) as u64))
    };
    let mut objs: Vec<Value> = vec!["$null".into(), Value::Boolean(false)];
    let req_class = o(&mut objs, class("AXPTranslatorRequest"));
    let mut root = Dictionary::new();
    for (k, v) in [("requestType", kind), ("attributeType", 0), ("actionType", 0), ("clientType", 2)] {
        root.insert(k.into(), v.into());
    }
    root.insert("translation".into(), Value::Uid(Uid::new(0)));
    root.insert("parameters".into(), Value::Uid(Uid::new(0)));
    if !attrs.is_empty() {
        let arr_class = o(&mut objs, class("NSArray"));
        let dict_class = o(&mut objs, class("NSDictionary"));
        let nums: Vec<Value> = attrs.iter().map(|n| o(&mut objs, (*n).into())).collect();
        let mut arr = Dictionary::new();
        arr.insert("$class".into(), arr_class);
        arr.insert("NS.objects".into(), Value::Array(nums));
        let arr = o(&mut objs, Value::Dictionary(arr));
        let key = o(&mut objs, "attributes".into());
        let mut params = Dictionary::new();
        params.insert("$class".into(), dict_class);
        params.insert("NS.keys".into(), Value::Array(vec![key]));
        params.insert("NS.objects".into(), Value::Array(vec![arr]));
        root.insert("parameters".into(), o(&mut objs, Value::Dictionary(params)));
    }
    if let Some((obj, pid, is_app)) = target {
        let tr_class = o(&mut objs, class("AXPTranslationObject"));
        let oid = o(&mut objs, obj.into());
        let mut tr = Dictionary::new();
        tr.insert("$class".into(), tr_class);
        tr.insert("bridgeDelegateToken".into(), Value::Uid(Uid::new(0)));
        tr.insert("didPopuldateAppInfo".into(), false.into());
        tr.insert("isApplicationElement".into(), is_app.into());
        tr.insert("objectID".into(), oid);
        tr.insert("pid".into(), pid.into());
        tr.insert("rawElementData".into(), Value::Uid(Uid::new(0)));
        root.insert("translation".into(), o(&mut objs, Value::Dictionary(tr)));
    }
    root.insert("$class".into(), req_class);
    objs[1] = Value::Dictionary(root);
    let mut top = Dictionary::new();
    top.insert("root".into(), Value::Uid(Uid::new(1)));
    let mut d = Dictionary::new();
    d.insert("$archiver".into(), "NSKeyedArchiver".into());
    d.insert("$version".into(), 100000u64.into());
    d.insert("$top".into(), Value::Dictionary(top));
    d.insert("$objects".into(), Value::Array(objs));
    let mut bytes = vec![];
    Value::Dictionary(d).to_writer_binary(&mut bytes)?;
    Ok(bytes)
}

/// Attributes a walk asks for: children (visible, all), frame, labels, ids,
/// value, type, traits, enabled, placeholder.
const WALK_ATTRS: [u64; 11] = [9, 8, 21, 33, 3, 25, 53, 61, 77, 27, 42];

// ---- spike: one subscription held open -------------------------------------

/// The `treeDumpType` of a tree response ("AXPTreeDumpTypeInitialDump" /
/// "AXPTreeDumpTypeAdditionalData"), if any.
pub fn dump_kind(a: &Archive) -> Option<String> {
    let root = a.root();
    a.field(root, "resultData").and_then(|r| a.field(r, "treeDumpType")).and_then(|v| a.text(v))
}

/// What a reader would compare two trees by: every framed node's label /
/// identifier / value and its frame, rounded to a point, sorted.
pub fn signature(t: &Tree) -> Vec<String> {
    let mut out: Vec<String> = t
        .nodes
        .values()
        .filter_map(|n| {
            let f = n.attrs.get("frame")?.as_array()?;
            let s = |k: &str| n.attrs.get(k).and_then(Json::as_str).unwrap_or("").to_owned();
            let f: Vec<i64> = f.iter().filter_map(Json::as_f64).map(|x| x.round() as i64).collect();
            Some(format!("{}|{}|{}|{:?}", s("label"), s("identifier"), s("value"), f))
        })
        .collect();
    out.sort();
    out
}

/// A held-open subscription: the stream plus the per-screen tree its pushes
/// build (an initial dump starts a new tree, additional data folds into it).
pub struct Watch {
    s: Box<dyn ReadWrite>,
    pub tree: Tree,
    pub started: Instant,
}

impl Watch {
    pub async fn open(adapter: &mut AdapterHandle, rsd: &RsdHandshake) -> R<Watch> {
        let port = rsd.services.get(SERVICE).ok_or("remoteAX is not advertised")?.port;
        let mut s: Box<dyn ReadWrite> = Box::new(adapter.connect(port).await?);
        let mut caps = plist::Dictionary::new();
        caps.insert("com.apple.private.DTXBlockCompression".into(), 0.into());
        caps.insert("com.apple.private.DTXConnection".into(), 1.into());
        if std::env::var("RETICLE_AX_PINKY").as_deref() == Ok("1") {
            caps.insert("com.apple.private.DTXBlockCompression".into(), 2.into());
        }
        call(&mut s, 1, "_notifyOfPublishedCapabilities:", Value::Dictionary(caps), false).await?;
        if std::env::var("RETICLE_AX_PINKY").as_deref() == Ok("1") {
            let m = Message::new(MessageHeader::new(0, 1, 4, 0, 0, true), PayloadHeader::method_invocation(), None, Some("deviceAPIVersion".into()));
            s.write_all(&m.serialize()).await?;
        }
        call(&mut s, 2, "clientNeedsAccessibility:", true.into(), true).await?;
        Ok(Watch { s, tree: Tree::default(), started: Instant::now() })
    }

    /// Wait up to `until` for the next tree push; fold it in. `Ok(None)` on
    /// silence. Returns (kind, nodes in this dump).
    pub async fn next(&mut self, until: Instant) -> R<Option<(String, usize)>> {
        loop {
            let left = until.saturating_duration_since(Instant::now());
            if left.is_zero() {
                return Ok(None);
            }
            let read = AssertUnwindSafe(Message::from_reader(&mut self.s)).catch_unwind();
            let m = match tokio::time::timeout(left, read).await {
                Err(_) => return Ok(None),
                Ok(Err(_)) => return Err("the remoteAX stream could not be parsed".into()),
                Ok(Ok(m)) => m?,
            };
            acknowledge(&mut self.s, &m).await?;
            eprintln!("{} msg ch={} data={:?} aux={}", self.started.elapsed().as_millis(), m.message_header.channel, m.data, m.aux.as_ref().map_or(0, |a| a.values.len()));
            let Some(AuxValue::Array(bytes)) = m.aux.as_ref().and_then(|a| a.values.first()) else { continue };
            let Some(outer) = Archive::parse(bytes) else { continue };
            let Some(inner) = outer.data(outer.root()).and_then(Archive::parse) else { continue };
            let kind = dump_kind(&inner).unwrap_or_default();
            let mut alone = Tree::default();
            if !alone.absorb(&inner) {
                let r = inner.root();
                let n = |k: &str| inner.field(r, k).and_then(|v| inner.uint(v));
                eprintln!(
                    "{} non-tree: selector={:?} type={:?} notification={:?}",
                    self.started.elapsed().as_millis(),
                    m.data,
                    n("associatedRequestType"),
                    n("notification")
                );
                continue;
            }
            if kind.contains("Initial") {
                self.tree = Tree::default();
            }
            self.tree.absorb(&inner);
            return Ok(Some((kind, alone.nodes.len())));
        }
    }

    /// Spike: request type 4 (the frontmost app), client type 2, as Pinky's
    /// `archiveAXPRequest` lays it out.
    pub async fn poke(&mut self, id: u32) -> R<()> {
        use plist::{Dictionary, Uid};
        let class = |n: &str| {
            let mut d = Dictionary::new();
            d.insert("$classname".into(), n.into());
            d.insert("$classes".into(), Value::Array(vec![n.into(), "NSObject".into()]));
            Value::Dictionary(d)
        };
        let mut root = Dictionary::new();
        for (k, v) in [("requestType", 4u64), ("attributeType", 0), ("actionType", 0), ("clientType", 2)] {
            root.insert(k.into(), v.into());
        }
        root.insert("translation".into(), Value::Uid(Uid::new(0)));
        root.insert("parameters".into(), Value::Uid(Uid::new(0)));
        root.insert("$class".into(), Value::Uid(Uid::new(2)));
        let mut top = Dictionary::new();
        top.insert("root".into(), Value::Uid(Uid::new(1)));
        let mut d = Dictionary::new();
        d.insert("$archiver".into(), "NSKeyedArchiver".into());
        d.insert("$version".into(), 100000u64.into());
        d.insert("$top".into(), Value::Dictionary(top));
        d.insert("$objects".into(), Value::Array(vec!["$null".into(), Value::Dictionary(root), class("AXPTranslatorRequest")]));
        let mut bytes = vec![];
        Value::Dictionary(d).to_writer_binary(&mut bytes)?;
        call(&mut self.s, id, "processDataFromHost:", Value::Data(bytes), false).await
    }

    /// Spike: request type 5 (attributes 8, 21, 33) on every element the held
    /// tree knows, like the start of a Pinky walk.
    pub async fn walk(&mut self, mut id: u32) -> R<usize> {
        use plist::{Dictionary, Uid};
        let Some(&(_, Some(pid))) = self.tree.apps.first() else { return Ok(0) };
        let ids: Vec<u64> = self.tree.nodes.keys().copied().collect();
        let app = self.tree.apps[0].0;
        let mut answered = 0;
        for obj in ids {
            let class = |n: &str| {
                let mut d = Dictionary::new();
                d.insert("$classname".into(), n.into());
                d.insert("$classes".into(), Value::Array(vec![n.into(), "NSObject".into()]));
                Value::Dictionary(d)
            };
            let o = |objs: &mut Vec<Value>, v: Value| { objs.push(v); Value::Uid(Uid::new((objs.len() - 1) as u64)) };
            let mut objs: Vec<Value> = vec!["$null".into(), Value::Boolean(false)];
            let req_class = o(&mut objs, class("AXPTranslatorRequest"));
            let tr_class = o(&mut objs, class("AXPTranslationObject"));
            let arr_class = o(&mut objs, class("NSArray"));
            let dict_class = o(&mut objs, class("NSDictionary"));
            let nums: Vec<Value> = [8u64, 21, 33].iter().map(|n| o(&mut objs, (*n).into())).collect();
            let mut arr = Dictionary::new();
            arr.insert("$class".into(), arr_class);
            arr.insert("NS.objects".into(), Value::Array(nums));
            let arr = o(&mut objs, Value::Dictionary(arr));
            let key = o(&mut objs, "attributes".into());
            let mut params = Dictionary::new();
            params.insert("$class".into(), dict_class);
            params.insert("NS.keys".into(), Value::Array(vec![key]));
            params.insert("NS.objects".into(), Value::Array(vec![arr]));
            let params = o(&mut objs, Value::Dictionary(params));
            let oid = o(&mut objs, obj.into());
            let mut tr = Dictionary::new();
            tr.insert("$class".into(), tr_class);
            tr.insert("bridgeDelegateToken".into(), Value::Uid(Uid::new(0)));
            tr.insert("didPopuldateAppInfo".into(), false.into());
            tr.insert("isApplicationElement".into(), (obj == app).into());
            tr.insert("objectID".into(), oid);
            tr.insert("pid".into(), pid.into());
            tr.insert("rawElementData".into(), Value::Uid(Uid::new(0)));
            let tr = o(&mut objs, Value::Dictionary(tr));
            let mut root = Dictionary::new();
            for (k, v) in [("requestType", 5u64), ("attributeType", 0), ("actionType", 0), ("clientType", 2)] {
                root.insert(k.into(), v.into());
            }
            root.insert("translation".into(), tr);
            root.insert("parameters".into(), params);
            root.insert("$class".into(), req_class);
            objs[1] = Value::Dictionary(root);
            let mut top = Dictionary::new();
            top.insert("root".into(), Value::Uid(Uid::new(1)));
            let mut d = Dictionary::new();
            d.insert("$archiver".into(), "NSKeyedArchiver".into());
            d.insert("$version".into(), 100000u64.into());
            d.insert("$top".into(), Value::Dictionary(top));
            d.insert("$objects".into(), Value::Array(objs));
            let mut bytes = vec![];
            Value::Dictionary(d).to_writer_binary(&mut bytes)?;
            id += 1;
            call(&mut self.s, id, "processDataFromHost:", Value::Data(bytes), false).await?;
            // one at a time: answers carry no request id
            let until = Instant::now() + Duration::from_millis(500);
            loop {
                let left = until.saturating_duration_since(Instant::now());
                let read = AssertUnwindSafe(Message::from_reader(&mut self.s)).catch_unwind();
                let Ok(Ok(m)) = tokio::time::timeout(left, read).await else { break };
                let m = m?;
                acknowledge(&mut self.s, &m).await?;
                let Some(AuxValue::Array(bytes)) = m.aux.as_ref().and_then(|a| a.values.first()) else { continue };
                let Some(outer) = Archive::parse(bytes) else { continue };
                let Some(inner) = outer.data(outer.root()).and_then(Archive::parse) else { continue };
                let t = inner.field(inner.root(), "associatedRequestType").and_then(|v| inner.uint(v));
                if t == Some(5) { answered += 1; break; }
                eprintln!("{} during walk: type {:?}", self.started.elapsed().as_millis(), t);
            }
        }
        Ok(answered)
    }


    /// Send one request and wait for the answer of `kind`.
    async fn ask(&mut self, id: u32, bytes: Vec<u8>, kind: u64) -> R<Option<Archive>> {
        call(&mut self.s, id, "processDataFromHost:", Value::Data(bytes), false).await?;
        let until = Instant::now() + Duration::from_millis(1000);
        loop {
            let left = until.saturating_duration_since(Instant::now());
            let read = AssertUnwindSafe(Message::from_reader(&mut self.s)).catch_unwind();
            let Ok(Ok(m)) = tokio::time::timeout(left, read).await else { return Ok(None) };
            let m = m?;
            acknowledge(&mut self.s, &m).await?;
            let Some(AuxValue::Array(bytes)) = m.aux.as_ref().and_then(|a| a.values.first()) else { continue };
            let Some(outer) = Archive::parse(bytes) else { continue };
            let Some(inner) = outer.data(outer.root()).and_then(Archive::parse) else { continue };
            if inner.field(inner.root(), "associatedRequestType").and_then(|v| inner.uint(v)) == Some(kind) {
                return Ok(Some(inner));
            }
        }
    }

    /// Spike: a request/answer walk from the frontmost app, breadth first.
    pub async fn walk_fresh(&mut self, cap: usize) -> R<Tree> {
        let mut t = Tree::default();
        let app = self.ask(500, request(4, None, &[])?, 4).await?;
        let front = app.as_ref().and_then(|a| {
            let r = a.field(a.root(), "resultData")?;
            Some((a.field(r, "objectID").and_then(|v| a.uint(v))?, a.field(r, "pid").and_then(|v| a.uint(v))?))
        });
        // No frontmost app (the home screen): the root the subscription's dump named.
        let (id, pid) = match front {
            Some(f) => f,
            None => match self.tree.apps.first() {
                Some(&(id, Some(pid))) => { eprintln!("walk: no frontmost app, using the dump's root"); (id, pid) }
                _ => return Err("no frontmost app".into()),
            },
        };
        t.apps.push((id, Some(pid)));
        let mut queue = std::collections::VecDeque::from([id]);
        let mut n = 600u32;
        while let Some(obj) = queue.pop_front() {
            if t.nodes.contains_key(&obj) || t.nodes.len() >= cap {
                continue;
            }
            n += 1;
            let Some(a) = self.ask(n, request(5, Some((obj, pid, obj == id)), &WALK_ATTRS)?, 5).await? else { break };
            let node = t.nodes.entry(obj).or_default();
            if let Some(data) = a.field(a.root(), "resultData") {
                for (key, value) in a.entries(data) {
                    if let Some(attribute) = a.uint(key) {
                        apply(&a, node, attribute, value);
                    }
                }
            }
            let kids = if node.visible_children.is_empty() { node.children.clone() } else { node.visible_children.clone() };
            queue.extend(kids);
        }
        Ok(t)
    }

    pub async fn close(mut self) {
        let _ = call(&mut self.s, 3, "clientNeedsAccessibility:", false.into(), true).await;
        let _ = self.s.shutdown().await;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use plist::{Dictionary, Uid};

    /// Build a keyed archive from a list of objects; index 1 is the root.
    fn archive(objects: Vec<Value>) -> Archive {
        let mut top = Dictionary::new();
        top.insert("root".into(), Value::Uid(Uid::new(1)));
        let mut d = Dictionary::new();
        d.insert("$objects".into(), Value::Array(objects));
        d.insert("$top".into(), Value::Dictionary(top));
        let mut bytes = vec![];
        Value::Dictionary(d).to_writer_binary(&mut bytes).unwrap();
        Archive::parse(&bytes).unwrap()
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
}
