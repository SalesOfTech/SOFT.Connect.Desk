use super::{
    frame,
    input::Input,
    lease::{Cleanup, Lease, LeaseError},
};
use crate::{
    client::Data,
    flutter::{sessions, FlutterSession},
    flutter_ffi::SessionID,
};
use base::message_proto::{option_message::BoolOption, Message, Misc, OptionMessage};
use hbb_common::tokio::sync::mpsc::UnboundedSender;
use serde::Deserialize;
use serde_json::{json, Value};
use std::{
    sync::{Mutex, MutexGuard},
    thread,
    time::{Duration, Instant},
};
use uuid::Uuid;

const WATCH_TICK: Duration = Duration::from_millis(200);
const MAX_FRAME_AGE: Duration = Duration::from_secs(30);
const INPUT_INTERVAL: Duration = Duration::from_millis(120);
const NOT_SHARED: &str = "This session is not shared with Codex.";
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

static ACTIVE: Mutex<Option<Active>> = Mutex::new(None);

fn active() -> Result<MutexGuard<'static, Option<Active>>, &'static str> {
    ACTIVE.lock().map_err(|_| "MCP sharing is unavailable.")
}

impl Active {
    fn primary_display(&self) -> bool {
        self.session.lc.read().is_ok_and(|config| {
            config.peer_info.as_ref().is_some_and(|peer| {
                matches!(peer.displays.as_slice(), [display] if display.x == 0 && display.y == 0
                    && display.width > 0 && display.height > 0)
            })
        })
    }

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
        ..Default::default()
    });
    let mut message = Message::new();
    message.set_misc(misc);
    message
}

fn open(window: SessionID) -> Result<Value, &'static str> {
    if !crate::operator_auth::is_authorized() {
        return Err(OPERATOR_UNAUTHORIZED);
    }
    let session = sessions::get_session_by_session_id(&window).ok_or(NOT_SHARED)?;
    if !session.is_default()
        || session.peer_platform() != crate::PLATFORM_WINDOWS
        || !session.is_screenshot_supported()
        || !session
            .connection_round_state
            .lock()
            .is_ok_and(|round| round.is_connected())
    {
        return Err("Open a supported Windows desktop session first.");
    }
    let connection = session
        .sender
        .read()
        .ok()
        .and_then(|sender| sender.clone())
        .filter(|sender| !sender.is_closed())
        .ok_or(TARGET_UNAVAILABLE)?;
    let mut state = active()?;
    if state.is_some() {
        return Err("End the existing Codex share before starting another.");
    }
    let grant = Uuid::new_v4();
    thread::Builder::new()
        .name("operator-mcp-expiry".into())
        .spawn(move || {
            while watch(grant) {
                thread::sleep(WATCH_TICK);
            }
        })
        .map_err(|_| "Could not start the sharing safety timer.")?;
    *state = Some(Active {
        grant,
        window,
        session,
        connection,
        lease: Lease::new(window, Instant::now()),
        last_frame: None,
        last_input: None,
    });
    Ok(json!({ "grant": grant.to_string() }))
}

fn watch(grant: Uuid) -> bool {
    let Ok(mut state) = active() else {
        return false;
    };
    let Some(share) = state.as_mut().filter(|share| share.grant == grant) else {
        return false;
    };
    if !share.is_same_connection()
        || !share.primary_display()
        || !crate::operator_auth::is_authorized()
        || (share.lease.owns_input(Instant::now()) && !share.keyboard_allowed())
    {
        if let Some(share) = state.take() {
            share.close();
        }
        return false;
    }
    let now = Instant::now();
    if !share.lease.can_view(&share.window, now) {
        if share.lease.end_if_expired(now) == Cleanup::UnblockAndClose {
            release_input(&share.connection);
        }
        state.take();
        return false;
    }
    true
}

pub(crate) fn revoke_window(window: &SessionID) {
    if let Ok(mut state) = active() {
        if state.as_ref().is_some_and(|share| &share.window == window) {
            if let Some(share) = state.take() {
                share.close();
            }
        }
    }
}

pub(crate) fn revoke_connection(connection: &UnboundedSender<Data>) {
    if let Ok(mut state) = active() {
        if state
            .as_ref()
            .is_some_and(|share| share.connection.same_channel(connection))
        {
            if let Some(share) = state.take() {
                share.close();
            }
        }
    }
}

pub(crate) fn blocks_operator_input(connection: &UnboundedSender<Data>) -> bool {
    active().ok().is_some_and(|state| {
        state.as_ref().is_some_and(|share| {
            share.connection.same_channel(connection) && share.lease.owns_input(Instant::now())
        })
    })
}

pub(crate) fn permits_wire(connection: &UnboundedSender<Data>, command: &WireCommand) -> bool {
    if !crate::operator_auth::is_authorized() {
        return false;
    }
    active().ok().is_some_and(|state| {
        state.as_ref().is_some_and(|share| {
            if share.grant != command.grant
                || !share.connection.same_channel(connection)
                || !share.primary_display()
            {
                return false;
            }
            let now = Instant::now();
            match command.kind {
                WireKind::Frame => share.lease.can_view(&share.window, now),
                WireKind::Lock => share.lease.owns_input(now) && share.keyboard_allowed(),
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
    if !crate::operator_auth::is_authorized() {
        return Err(OPERATOR_UNAUTHORIZED);
    }
    let mut state = active()?;
    let share = state
        .as_mut()
        .filter(|share| share.grant == grant && share.window == window)
        .filter(|share| share.lease.can_view(&window, Instant::now()))
        .ok_or(NOT_SHARED)?;
    if !share.is_same_connection() || !share.primary_display() {
        return Err(TARGET_UNAVAILABLE);
    }
    f(share)
}

fn capture(window: SessionID, grant: Uuid) -> Result<Value, &'static str> {
    let connection = with_share(window, grant, |share| Ok(share.connection.clone()))?;
    let captured = frame::capture(&connection, grant, 0)?;
    let frame_id = Uuid::new_v4();
    with_share(window, grant, |share| {
        share.last_frame = Some(RecentFrame {
            id: frame_id,
            width: captured.width,
            height: captured.height,
            captured: Instant::now(),
        });
        Ok(())
    })?;
    use hbb_common::base64::{engine::general_purpose::STANDARD, Engine};
    Ok(json!({
        "frame": frame_id.to_string(),
        "width": captured.width,
        "height": captured.height,
        "png": STANDARD.encode(&captured.png),
    }))
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct InputRequest {
    grant: String,
    frame: String,
    input: Input,
}

fn parse_id(raw: &str) -> Result<Uuid, &'static str> {
    Uuid::parse_str(raw).map_err(|_| "Invalid sharing identifier.")
}

fn send_input(window: SessionID, request: InputRequest) -> Result<Value, &'static str> {
    let grant = parse_id(&request.grant)?;
    let expected_frame = parse_id(&request.frame)?;
    with_share(window, grant, |share| {
        let now = Instant::now();
        if !share.lease.can_control(&window, share.keyboard_allowed(), now) {
            return Err("Exclusive control has not been confirmed in Operator.");
        }
        if share.last_input.is_some_and(|last| now - last < INPUT_INTERVAL) {
            return Err("Input is rate limited; try again shortly.");
        }
        let frame = share
            .last_frame
            .as_ref()
            .filter(|frame| frame.id == expected_frame && now - frame.captured < MAX_FRAME_AGE)
            .ok_or("Capture a new frame before sending input.")?;
        share.wire(WireKind::Input, request.input.messages(frame.width, frame.height)?)?;
        share.last_input = Some(now);
        Ok(json!({ "queued": true }))
    })
}

pub(crate) fn call(window: SessionID, key: &str, param: &str) -> Option<String> {
    if !key.starts_with("operator-mcp-") {
        return None;
    }
    let run = || -> Result<Value, &'static str> {
        match key {
            "operator-mcp-open" => open(window),
            "operator-mcp-arm" => with_share(window, parse_id(param)?, |share| {
                let keyboard_allowed = share.keyboard_allowed();
                share
                    .lease
                    .request_lock(&window, keyboard_allowed, Instant::now())
                    .map_err(|error| match error {
                        LeaseError::LockUnavailable => "The session does not allow keyboard input.",
                        _ => "The lock cannot be requested in the current sharing state.",
                    })?;
                share.wire(WireKind::Lock, vec![block_input(true)])?;
                Ok(json!({ "waiting_for_confirmation": true }))
            }),
            "operator-mcp-confirm" => with_share(window, parse_id(param)?, |share| {
                if !share.keyboard_allowed() {
                    return Err("The session no longer allows keyboard input.");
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
                if state.as_ref().is_some_and(|s| s.window == window && s.grant == id) {
                    if let Some(share) = state.take() {
                        share.close();
                    }
                }
                Ok(json!({ "closed": true }))
            }
            "operator-mcp-status" => with_share(window, parse_id(param)?, |share| {
                let controlling = share
                    .lease
                    .can_control(&window, share.keyboard_allowed(), Instant::now());
                Ok(json!({ "shared": true, "controlling": controlling }))
            }),
            "operator-mcp-frame" => capture(window, parse_id(param)?),
            "operator-mcp-input" => send_input(
                window,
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
