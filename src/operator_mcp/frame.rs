use super::runtime::{WireCommand, WireKind};
use crate::client::Data;
use base::message_proto::{Message, ScreenshotRequest};
use bytes::Bytes;
use hbb_common::tokio::sync::mpsc::UnboundedSender;
use std::{
    sync::{mpsc, Mutex},
    time::Duration,
};

const PREFIX: &str = "operator-mcp-frame:";
const CAPTURE_TIMEOUT: Duration = Duration::from_secs(8);
const MAX_PNG_BYTES: usize = 8 * 1024 * 1024;
const MAX_PIXELS: u64 = 32 * 1024 * 1024;

pub(super) struct Frame {
    pub png: Bytes,
    pub width: u32,
    pub height: u32,
}

impl Frame {
    fn from_response(png: Bytes, error: &str) -> Result<Self, &'static str> {
        if !error.is_empty() {
            return Err("The remote computer could not capture this display.");
        }
        if !(33..=MAX_PNG_BYTES).contains(&png.len())
            || &png[..8] != b"\x89PNG\r\n\x1a\n"
            || &png[8..16] != b"\0\0\0\rIHDR"
        {
            return Err("The remote frame is not a supported PNG.");
        }
        let width = u32::from_be_bytes([png[16], png[17], png[18], png[19]]);
        let height = u32::from_be_bytes([png[20], png[21], png[22], png[23]]);
        if width == 0 || height == 0 || u64::from(width) * u64::from(height) > MAX_PIXELS {
            return Err("The remote display is too large to share.");
        }
        Ok(Self { png, width, height })
    }
}

struct Pending {
    id: String,
    connection: UnboundedSender<Data>,
    reply: mpsc::SyncSender<Result<Frame, &'static str>>,
}

static PENDING: Mutex<Option<Pending>> = Mutex::new(None);

struct Request<'a>(&'a str);

impl Drop for Request<'_> {
    fn drop(&mut self) {
        if let Ok(mut pending) = PENDING.lock() {
            if pending.as_ref().map(|value| value.id.as_str()) == Some(self.0) {
                pending.take();
            }
        }
    }
}

pub(super) fn capture(
    connection: &UnboundedSender<Data>,
    grant: uuid::Uuid,
    display: i32,
) -> Result<Frame, &'static str> {
    let id = format!("{PREFIX}{}", uuid::Uuid::new_v4());
    let (reply, result) = mpsc::sync_channel(1);
    {
        let mut pending = PENDING.lock().map_err(|_| "Capture is unavailable.")?;
        if pending.is_some() {
            return Err("A frame request is already in progress.");
        }
        *pending = Some(Pending {
            id: id.clone(),
            connection: connection.clone(),
            reply,
        });
    }
    let _request = Request(&id);
    let mut message = Message::new();
    message.set_screenshot_request(ScreenshotRequest {
        display,
        sid: id.clone(),
        ..Default::default()
    });
    connection
        .send(Data::OperatorMcp(WireCommand {
            grant,
            kind: WireKind::Frame,
            messages: vec![message],
        }))
        .map_err(|_| "The shared session has disconnected.")?;
    result
        .recv_timeout(CAPTURE_TIMEOUT)
        .map_err(|_| "The shared session did not return a frame in time.")?
}

pub(crate) fn accept_response(
    connection: &UnboundedSender<Data>,
    id: &str,
    error: &str,
    png: &Bytes,
) -> bool {
    if !id.starts_with(PREFIX) {
        return false;
    }
    if let Ok(mut pending) = PENDING.lock() {
        let matches = pending
            .as_ref()
            .is_some_and(|request| request.id == id && request.connection.same_channel(connection));
        if matches {
            if let Some(request) = pending.take() {
                let _ = request.reply.try_send(Frame::from_response(png.clone(), error));
            }
        }
    }
    // Never let an expired or mismatched MCP frame enter the regular screenshot cache.
    true
}
