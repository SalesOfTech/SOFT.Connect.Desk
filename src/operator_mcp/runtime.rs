use super::{
    frame,
    input::Input,
    lease::{Cleanup, Lease, LeaseError},
};
use crate::{
    client::{Data, Interface},
    flutter::{sessions, FlutterSession},
    flutter_ffi::SessionID,
};
use base::message_proto::{option_message::BoolOption, Message, Misc, OptionMessage};
use hbb_common::tokio::sync::mpsc::UnboundedSender;
use serde::Deserialize;
use serde_json::{json, Value};
use std::{
    collections::HashMap,
    sync::{atomic::{AtomicBool, Ordering}, Mutex, MutexGuard},
    thread,
    time::{Duration, Instant},
};
use uuid::Uuid;

const WATCH_TICK: Duration = Duration::from_millis(200);
const MAX_FRAME_AGE: Duration = Duration::from_secs(30);
const INPUT_INTERVAL: Duration = Duration::from_millis(120);
const NOT_SHARED: &str = "This session is not shared with Codex.";
const SESSION_CLOSED: &str = "This session is closed or no longer exists. Run desk_sessions again.";
const SERVER_OFF: &str = "Enable the Codex (MCP) server in Operator settings first.";
const TARGET_UNAVAILABLE: &str = "The original Windows connection is not available.";
const OPERATOR_UNAUTHORIZED: &str = "Sign in to Operator first.";

#[derive(Clone, Copy)]
pub(crate) enum WireKind {
    Frame,
    Lock,
    Input,
}

#[derive(Clone)]
pub(crate) struct WireCommand {
    pub grant: Uuid,
    pub kind: WireKind,
    pub messages: Vec<Message>,
}

struct RecentFrame {
    id: Uuid,
    width: u32,
    height: u32,
    captured: Instant,
}

struct Active {
    grant: Uuid,
    window: SessionID,
    session: FlutterSession,
    connection: UnboundedSender<Data>,
    lease: Lease<SessionID>,
    last_frame: Option<RecentFrame>,
    last_input: Option<Instant>,
}

lazy_static::lazy_static! {
    static ref ACTIVE: Mutex<HashMap<SessionID, Active>> = Mutex::new(HashMap::new());
}
static LISTENING: AtomicBool = AtomicBool::new(false);

fn active() -> Result<MutexGuard<'static, HashMap<SessionID, Active>>, &'static str> {
    ACTIVE.lock().map_err(|_| "MCP sharing is unavailable.")
}

pub(super) fn set_listening(listening: bool) -> Result<Value, &'static str> {
    let mut shares = active()?;
    LISTENING.store(listening, Ordering::Release);
    if !listening {
        for (_, share) in shares.drain() {
            share.close();
        }
    }
    Ok(json!({ "listening": listening }))
}

fn require_operator() -> Result<(), &'static str> {
    if !LISTENING.load(Ordering::Acquire) {
        return Err(SERVER_OFF);
    }
    if !crate::operator_auth::is_authorized() {
        return Err(OPERATOR_UNAUTHORIZED);
    }
    Ok(())
}

fn connected(session: &FlutterSession) -> bool {
    session
        .connection_round_state
        .lock()
        .is_ok_and(|round| round.is_connected())
}

fn primary_display(session: &FlutterSession) -> bool {
    session.lc.read().is_ok_and(|config| {
        config.peer_info.as_ref().is_some_and(|peer| {
            matches!(peer.displays.as_slice(), [display] if display.x == 0 && display.y == 0
                && display.width > 0 && display.height > 0)
        })
    })
}

impl Active {
    fn is_same_connection(&self) -> bool {
        !self.connection.is_closed()
            && self
                .session
                .sender
                .read()
                .ok()
                .and_then(|current| {
                    current
                        .as_ref()
                        .map(|connection| connection.same_channel(&self.connection))
                })
                .unwrap_or(false)
    }

    fn keyboard_allowed(&self) -> bool {
        self.session
            .server_keyboard_enabled
            .read()
            .is_ok_and(|allowed| *allowed)
            && !self.session.get_toggle_option("view-only".to_owned())
            && self.session.lc.read().is_ok_and(|config|
                config.peer_info.as_ref().is_some_and(super::input::ordinary_input_supported))
    }

    fn has_input_authority(&self, now: Instant) -> bool {
        self.lease.owns_input(now) || self.lease.can_control(&self.window, true, now)
    }

    fn ordinary_lock_allowed(&self) -> bool {
        self.keyboard_allowed()
            && self.session.lc.read().is_ok_and(|config|
                config.peer_info.as_ref().is_some_and(super::input::ordinary_lock_supported))
    }

    fn local_clipboard_allowed(&self) -> bool {
        self.session.get_toggle_option("disable-clipboard".to_owned()) &&
            self.session.server_clipboard_enabled.read().is_ok_and(|allowed| *allowed) &&
            self.session.lc.read().is_ok_and(|config|
                config.peer_info.as_ref().is_some_and(super::input::local_clipboard_supported))
    }

    fn allow_assistance(&mut self, now: Instant) -> Result<(), &'static str> {
        let keyboard_allowed = self.keyboard_allowed();
        self.lease.allow_assisted_input(&self.window, keyboard_allowed, now)
            .map_err(|error| match error {
                LeaseError::LockUnavailable => "The session does not allow keyboard and mouse input.",
                _ => "Input cannot be approved in the current sharing state.",
            })
    }

    fn wire(&self, kind: WireKind, messages: Vec<Message>) -> Result<(), &'static str> {
        self.connection
            .send(Data::OperatorMcp(WireCommand {
                grant: self.grant,
                kind,
                messages,
            }))
            .map_err(|_| TARGET_UNAVAILABLE)
    }

    fn close(mut self) {
        if self.lease.end() == Cleanup::UnblockAndClose {
            release_input(&self.connection);
        }
    }
}

fn release_input(connection: &UnboundedSender<Data>) {
    let _ = connection.send(Data::Message(block_input(false)));
    let _ = connection.send(Data::Close);
}

fn block_input(block: bool) -> Message {
    let mut misc = Misc::new();
    misc.set_option(OptionMessage {
        block_input: (if block { BoolOption::Yes } else { BoolOption::No }).into(),
        ordinary_desktop_block_input: true,
        ..Default::default()
    });
    let mut message = Message::new();
    message.set_misc(misc);
    message
}

fn open(window: SessionID, assist: bool) -> Result<Value, &'static str> {
    require_operator()?;
    let session = sessions::get_session_by_session_id(&window).ok_or(SESSION_CLOSED)?;
    if !session.is_default()
        || session.peer_platform() != crate::PLATFORM_WINDOWS
        || !session.is_screenshot_supported()
        || !connected(&session)
        || !primary_display(&session)
    {
        return Err("Open a connected Windows desktop session with one primary display first.");
    }
    let connection = session
        .sender
        .read()
        .ok()
        .and_then(|sender| sender.clone())
        .filter(|sender| !sender.is_closed())
        .ok_or(TARGET_UNAVAILABLE)?;
    let mut state = active()?;
    require_operator()?;
    sessions::get_session_by_session_id(&window).ok_or(SESSION_CLOSED)?;
    let now = Instant::now();
    if assist && state.values().any(|share| share.window != window && share.has_input_authority(now)) {
        return Err("Return control in the other session first.");
    }
    if let Some(share) = state.get_mut(&window) {
        if assist {
            share.allow_assistance(now)?;
        }
        return Ok(json!({ "grant": share.grant.to_string() }));
    }
    if state.values().any(|share| share.connection.same_channel(&connection)) {
        return Err("This connection is already shared in another tab.");
    }
    let grant = Uuid::new_v4();
    let mut share = Active {
        grant,
        window,
        session,
        connection,
        lease: Lease::new(window, now),
        last_frame: None,
        last_input: None,
    };
    if assist {
        share.allow_assistance(now)?;
    }
    thread::Builder::new()
        .name("operator-mcp-expiry".into())
        .spawn(move || {
            while watch(window, grant) {
                thread::sleep(WATCH_TICK);
            }
        })
        .map_err(|_| "Could not start the sharing safety timer.")?;
    state.insert(window, share);
    Ok(json!({ "grant": grant.to_string() }))
}

fn watch(window: SessionID, grant: Uuid) -> bool {
    let Ok(mut state) = active() else {
        return false;
    };
    let Some(share) = state.get_mut(&window).filter(|share| share.grant == grant) else {
        return false;
    };
    if !share.is_same_connection()
        || !primary_display(&share.session)
        || require_operator().is_err()
        || (share.has_input_authority(Instant::now()) && !share.keyboard_allowed())
    {
        if let Some(share) = state.remove(&window) {
            share.close();
        }
        return false;
    }
    let now = Instant::now();
    if !share.lease.can_view(&share.window, now) {
        if share.lease.end_if_expired(now) == Cleanup::UnblockAndClose {
            release_input(&share.connection);
        }
        state.remove(&window);
        return false;
    }
    true
}

pub(crate) fn revoke_window(window: &SessionID) {
    if let Ok(mut state) = active() {
        if let Some(share) = state.remove(window) {
            share.close();
        }
    }
}

pub(crate) fn revoke_connection(connection: &UnboundedSender<Data>) {
    if let Ok(mut state) = active() {
        let window = state.values().find(|share| share.connection.same_channel(connection))
            .map(|share| share.window);
        if let Some(window) = window {
            if let Some(share) = state.remove(&window) {
                share.close();
            }
        }
    }
}

pub(crate) fn blocks_operator_input(connection: &UnboundedSender<Data>) -> bool {
    active().ok().is_some_and(|state| {
        state.values().any(|share| {
            share.connection.same_channel(connection) && share.lease.owns_input(Instant::now())
        })
    })
}

pub(crate) fn permits_wire(connection: &UnboundedSender<Data>, command: &WireCommand) -> bool {
    if require_operator().is_err() {
        return false;
    }
    active().ok().is_some_and(|state| {
        state.values().any(|share| {
            if share.grant != command.grant
                || !share.connection.same_channel(connection)
                || sessions::get_session_by_session_id(&share.window).is_none()
                || !primary_display(&share.session)
            {
                return false;
            }
            let now = Instant::now();
            match command.kind {
                WireKind::Frame => share.lease.can_view(&share.window, now),
                WireKind::Lock => share.lease.owns_input(now) && share.ordinary_lock_allowed(),
                WireKind::Input => share
                    .lease
                    .can_control(&share.window, share.keyboard_allowed(), now),
            }
        })
    })
}

fn with_share<T>(
    window: SessionID,
    grant: Uuid,
    f: impl FnOnce(&mut Active) -> Result<T, &'static str>,
) -> Result<T, &'static str> {
    require_operator()?;
    let mut state = active()?;
    f(live_share(&mut state, window, grant)?)
}

fn live_share(
    state: &mut HashMap<SessionID, Active>,
    window: SessionID,
    grant: Uuid,
) -> Result<&mut Active, &'static str> {
    sessions::get_session_by_session_id(&window).ok_or(SESSION_CLOSED)?;
    let share = state
        .get_mut(&window)
        .filter(|share| share.grant == grant)
        .filter(|share| share.lease.can_view(&window, Instant::now()))
        .ok_or(NOT_SHARED)?;
    if !share.is_same_connection() || !primary_display(&share.session) {
        return Err(TARGET_UNAVAILABLE);
    }
    Ok(share)
}

fn capture(window: SessionID, grant: Uuid) -> Result<Value, &'static str> {
    let connection = with_share(window, grant, |share| Ok(share.connection.clone()))?;
    let capture = frame::capture(&connection, grant, 0);
    let frame_id = Uuid::new_v4();
    let captured = with_share(window, grant, |share| {
        let captured = capture?;
        share.last_frame = Some(RecentFrame {
            id: frame_id,
            width: captured.width,
            height: captured.height,
            captured: Instant::now(),
        });
        Ok(captured)
    })?;
    use hbb_common::base64::{engine::general_purpose::STANDARD, Engine};
    Ok(json!({
        "session_id": window.to_string(),
        "frame": frame_id.to_string(),
        "width": captured.width,
        "height": captured.height,
        "png": STANDARD.encode(&captured.png),
    }))
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct InputRequest {
    frame: String,
    input: Input,
}

fn parse_id(raw: &str) -> Result<Uuid, &'static str> {
    Uuid::parse_str(raw).map_err(|_| "Invalid sharing identifier.")
}

fn send_input(window: SessionID, grant: Uuid, request: InputRequest) -> Result<Value, &'static str> {
    let expected_frame = parse_id(&request.frame)?;
    with_share(window, grant, |share| {
        let now = Instant::now();
        if !share.lease.can_control(&window, share.keyboard_allowed(), now) {
            return Err("Input needs a current Windows Support build and approval in Operator.");
        }
        if request.input.uses_local_clipboard() && !share.local_clipboard_allowed() {
            return Err("Local copy/paste needs updated Windows Support, clipboard permission, and clipboard sync disabled in this connection.");
        }
        if share.last_input.is_some_and(|last| now - last < INPUT_INTERVAL) {
            return Err("Input is rate limited; try again shortly.");
        }
        let frame = share
            .last_frame
            .as_ref()
            .filter(|frame| frame.id == expected_frame && now - frame.captured < MAX_FRAME_AGE)
            .ok_or("Capture a new frame before sending input.")?;
        let messages = request.input.messages(frame.width, frame.height)?;
        share.last_frame = None;
        share.wire(WireKind::Input, messages)?;
        share.last_input = Some(now);
        Ok(json!({ "session_id": window.to_string(), "queued": true }))
    })
}

fn get_grant(window: SessionID) -> Result<Uuid, &'static str> {
    require_operator()?;
    sessions::get_session_by_session_id(&window).ok_or(SESSION_CLOSED)?;
    let shares = active()?;
    shares
        .get(&window)
        .filter(|share| share.lease.can_view(&window, Instant::now()))
        .map(|share| share.grant)
        .ok_or(NOT_SHARED)
}

fn describe(window: SessionID, session: &FlutterSession, share: Option<&Active>, current: SessionID) -> Value {
    let now = Instant::now();
    let is_connected = connected(session);
    let share = share.filter(|share| {
        is_connected && share.is_same_connection() && primary_display(session)
            && share.lease.can_view(&window, now)
    });
    let controlling = share.is_some_and(|share| {
        share.lease.can_control(&window, share.keyboard_allowed(), now)
    });
    let waiting = share.is_some_and(|share| share.lease.owns_input(now)) && !controlling;
    let (name, state) = session.lc.read().map(|config| {
        let name: String = config.peer_info.as_ref().map(|peer| {
            peer.hostname.chars().filter(|ch| !ch.is_control()).take(120).collect()
        }).unwrap_or_default();
        let state = if is_connected { "connected" } else if config.peer_info.is_some() {
            "disconnected_or_reconnecting"
        } else { "connecting" };
        (name, state)
    }).unwrap_or_default();
    json!({
        "session_id": window.to_string(),
        "computer_name": if name.trim().is_empty() { session.get_id() } else { name.trim().to_owned() },
        "state": state,
        "connected": is_connected,
        "active": window == current,
        "view": share.is_some(),
        "input": controlling,
        "clipboard_actions": controlling && share.is_some_and(|share| share.local_clipboard_allowed()),
        "exclusive_input": controlling && share.is_some_and(|share| share.lease.owns_input(now)),
        "awaiting_confirmation": waiting,
        "actions": if controlling { &["desk_status", "desk_frame", "desk_input", "desk_release"][..] }
            else if share.is_some() { &["desk_status", "desk_frame", "desk_release"][..] }
            else { &["desk_status"][..] },
    })
}

pub(super) fn list() -> Result<Value, &'static str> {
    require_operator()?;
    let all = sessions::get_sessions();
    let current = crate::flutter::get_cur_session_id();
    let shares = active()?;
    let mut entries = vec![];
    let mut selected = None;
    for session in all.iter().filter(|session| session.is_default()) {
        for id in sessions::operator_mcp_tab_ids(session) {
            if id == current {
                selected = Some(id.to_string());
            }
            entries.push(describe(id, session, shares.get(&id), current));
        }
    }
    entries.sort_by(|first, second| {
        first["computer_name"].as_str().cmp(&second["computer_name"].as_str())
            .then_with(|| first["session_id"].as_str().cmp(&second["session_id"].as_str()))
    });
    Ok(json!({ "active_session_id": selected, "sessions": entries }))
}

fn status(window: SessionID, local_ui: bool) -> Result<Value, &'static str> {
    require_operator()?;
    let session = sessions::get_session_by_session_id(&window)
        .filter(|session| session.is_default()).ok_or(SESSION_CLOSED)?;
    let current = crate::flutter::get_cur_session_id();
    let shares = active()?;
    let share = shares.get(&window);
    let mut result = describe(window, &session, share, current);
    if local_ui && result["view"] == true {
        if let Some(share) = share {
            result["grant"] = json!(share.grant.to_string());
        }
    }
    Ok(result)
}

pub(crate) fn call(window: SessionID, key: &str, param: &str) -> Option<String> {
    if !key.starts_with("operator-mcp-") {
        return None;
    }
    let run = || -> Result<Value, &'static str> {
        match key {
            "operator-mcp-open" => open(window, false),
            "operator-mcp-assist" => open(window, true),
            "operator-mcp-arm" => {
                require_operator()?;
                let mut shares = active()?;
                let now = Instant::now();
                if shares.values().any(|share| share.window != window && share.has_input_authority(now)) {
                    return Err("Return control in the other session first.");
                }
                let share = live_share(&mut shares, window, parse_id(param)?)?;
                if !share.ordinary_lock_allowed() {
                    return Err("Exclusive control requires an updated Windows Support with ordinary-desktop input locking. You can still use assisted input when allowed.");
                }
                share
                    .lease
                    .request_lock(&window, true, now)
                    .map_err(|error| match error {
                        LeaseError::LockUnavailable => "The session does not allow keyboard input.",
                        _ => "The lock cannot be requested in the current sharing state.",
                    })?;
                share.wire(WireKind::Lock, vec![block_input(true)])?;
                Ok(json!({ "waiting_for_confirmation": true }))
            }
            "operator-mcp-confirm" => with_share(window, parse_id(param)?, |share| {
                if !share.ordinary_lock_allowed() {
                    return Err("The session no longer allows exclusive input.");
                }
                share
                    .lease
                    .confirm_from_operator_ui(&window, Instant::now())
                    .map_err(|_| "The lock request has expired or was rejected.")?;
                Ok(json!({ "controlling": true }))
            }),
            "operator-mcp-close" => {
                let id = parse_id(param)?;
                let mut state = active()?;
                if state.get(&window).is_some_and(|s| s.grant == id) {
                    if let Some(share) = state.remove(&window) {
                        share.close();
                    }
                }
                Ok(json!({ "closed": true }))
            }
            "operator-mcp-revoke" => {
                revoke_window(&window);
                Ok(json!({ "closed": true }))
            }
            "operator-mcp-release" => {
                let id = get_grant(window)?;
                let mut state = active()?;
                if state.get(&window).is_some_and(|s| s.grant == id) {
                    if let Some(share) = state.remove(&window) {
                        share.close();
                        return Ok(json!({ "session_id": window.to_string(), "released": true }));
                    }
                }
                Err(NOT_SHARED)
            }
            "operator-mcp-status" => status(window, false),
            "operator-mcp-ui-status" => status(window, true),
            "operator-mcp-frame" => capture(window, get_grant(window)?),
            "operator-mcp-input" => send_input(
                window,
                get_grant(window)?,
                serde_json::from_str(param).map_err(|_| "Invalid input request.")?,
            ),
            _ => Err("Unknown Operator MCP action."),
        }
    };
    Some(match run() {
        Ok(result) => result.to_string(),
        Err(error) => json!({ "error": error }).to_string(),
    })
}
