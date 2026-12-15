use crate::common::input::{
    MOUSE_BUTTON_LEFT, MOUSE_BUTTON_RIGHT, MOUSE_TYPE_CLICK, MOUSE_TYPE_MOVE,
    MOUSE_TYPE_WHEEL,
};
use base::message_proto::{ControlKey, KeyEvent, KeyboardMode, Message, MouseEvent, PeerInfo};
use serde::Deserialize;

#[derive(Deserialize)]
#[serde(tag = "action", rename_all = "snake_case", deny_unknown_fields)]
pub(super) enum Input {
    Move { x: i32, y: i32 },
    Click { x: i32, y: i32, button: Button },
    Scroll { x: i32, y: i32, ticks: i32 },
    Key { key: Key },
    Shortcut { shortcut: Shortcut },
    Text { text: String },
}

#[derive(Clone, Copy, Deserialize)]
#[serde(rename_all = "snake_case")]
pub(super) enum Shortcut {
    SelectAll,
    Save,
    Find,
    Undo,
    CopySelection,
    PasteClipboard,
}

#[derive(Deserialize)]
#[serde(rename_all = "snake_case")]
pub(super) enum Button {
    Left,
    Right,
}

#[derive(Deserialize)]
#[serde(rename_all = "snake_case")]
pub(super) enum Key {
    Enter,
    Escape,
    Tab,
    Backspace,
    Delete,
    Space,
    Home,
    End,
    PageUp,
    PageDown,
    Up,
    Down,
    Left,
    Right,
}

impl Input {
    pub(super) fn uses_local_clipboard(&self) -> bool {
        matches!(self, Self::Shortcut { shortcut: Shortcut::CopySelection | Shortcut::PasteClipboard })
    }

    pub(super) fn messages(self, width: u32, height: u32) -> Result<Vec<Message>, &'static str> {
        let validate_position = |x: i32, y: i32| {
            if x < 0 || y < 0 || x as u32 >= width || y as u32 >= height {
                Err("The point is outside the last shared frame.")
            } else {
                Ok(())
            }
        };
        Ok(match self {
            Self::Move { x, y } => {
                validate_position(x, y)?;
                vec![mouse(MOUSE_TYPE_MOVE, x, y)]
            }
            Self::Click { x, y, button } => {
                validate_position(x, y)?;
                let button = match button {
                    Button::Left => MOUSE_BUTTON_LEFT,
                    Button::Right => MOUSE_BUTTON_RIGHT,
                } << 3;
                vec![mouse(MOUSE_TYPE_CLICK | button, x, y)]
            }
            Self::Scroll { x, y, ticks } => {
                validate_position(x, y)?;
                if ticks == 0 || !(-5..=5).contains(&ticks) {
                    return Err("Scroll ticks must be between -5 and 5, excluding zero.");
                }
                vec![
                    mouse(MOUSE_TYPE_MOVE, x, y),
                    mouse(MOUSE_TYPE_WHEEL, 0, ticks),
                ]
            }
            Self::Key { key } => {
                let mut event = KeyEvent::new();
                event.press = true;
                event.mode = KeyboardMode::Legacy.into();
                event.set_control_key(match key {
                    Key::Enter => ControlKey::Return,
                    Key::Escape => ControlKey::Escape,
                    Key::Tab => ControlKey::Tab,
                    Key::Backspace => ControlKey::Backspace,
                    Key::Delete => ControlKey::Delete,
                    Key::Space => ControlKey::Space,
                    Key::Home => ControlKey::Home,
                    Key::End => ControlKey::End,
                    Key::PageUp => ControlKey::PageUp,
                    Key::PageDown => ControlKey::PageDown,
                    Key::Up => ControlKey::UpArrow,
                    Key::Down => ControlKey::DownArrow,
                    Key::Left => ControlKey::LeftArrow,
                    Key::Right => ControlKey::RightArrow,
                });
                vec![keyboard(event)]
            }
            Self::Shortcut { shortcut } => {
                let mut event = KeyEvent::new();
                event.press = true;
                event.mode = KeyboardMode::Legacy.into();
                event.local_clipboard_shortcut = matches!(shortcut, Shortcut::CopySelection | Shortcut::PasteClipboard);
                event.modifiers.push(ControlKey::Control.into());
                event.set_chr(match shortcut {
                    Shortcut::SelectAll => 'a',
                    Shortcut::Save => 's',
                    Shortcut::Find => 'f',
                    Shortcut::Undo => 'z',
                    Shortcut::CopySelection => 'c',
                    Shortcut::PasteClipboard => 'v',
                } as u32);
                vec![keyboard(event)]
            }
            Self::Text { text } => {
                if text.is_empty() || text.len() > 2048 || text.chars().any(char::is_control) {
                    return Err("Send 1–2048 UTF-8 bytes of text without control characters.");
                }
                let mut event = KeyEvent::new();
                event.set_seq(text);
                vec![keyboard(event)]
            }
        })
    }
}

pub(super) fn ordinary_input_supported(peer: &PeerInfo) -> bool {
    peer.platform.eq_ignore_ascii_case("windows") && peer.platform_additions.len() <= 16_384 &&
        serde_json::from_str::<serde_json::Value>(&peer.platform_additions).ok()
            .and_then(|caps| caps.get("soft_desk_ordinary_input_v1").and_then(|value| value.as_bool())) == Some(true)
}

pub(super) fn ordinary_lock_supported(peer: &PeerInfo) -> bool {
    ordinary_input_supported(peer) &&
        serde_json::from_str::<serde_json::Value>(&peer.platform_additions).ok()
            .and_then(|caps| caps.get("soft_desk_ordinary_lock_v1").and_then(|value| value.as_bool())) == Some(true)
}

pub(super) fn local_clipboard_supported(peer: &PeerInfo) -> bool {
    ordinary_input_supported(peer) &&
        serde_json::from_str::<serde_json::Value>(&peer.platform_additions).ok()
            .and_then(|caps| caps.get("soft_desk_local_clipboard_v1").and_then(|value| value.as_bool())) == Some(true)
}

fn keyboard(mut event: KeyEvent) -> Message {
    event.ordinary_desktop_only = true;
    let mut message = Message::new();
    message.set_key_event(event);
    message
}

fn mouse(mask: i32, x: i32, y: i32) -> Message {
    let mut message = Message::new();
    message.set_mouse_event(MouseEvent {
        mask,
        x,
        y,
        ordinary_desktop_only: true,
        ..Default::default()
    });
    message
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn shortcut_accepts_only_named_application_actions() {
        let save = serde_json::from_str::<Input>(r#"{"action":"shortcut","shortcut":"save"}"#)
            .unwrap().messages(1920, 1080).unwrap();
        assert_eq!(save.len(), 1);
        let event = save[0].key_event();
        assert!(event.press);
        assert!(event.ordinary_desktop_only);
        assert_eq!(event.modifiers.len(), 1);
        assert_eq!(event.modifiers[0].enum_value_or(ControlKey::Unknown), ControlKey::Control);
        assert_eq!(event.chr(), 's' as u32);
        assert!(serde_json::from_str::<Input>(r#"{"action":"shortcut","shortcut":"ctrl_alt_delete"}"#).is_err());
        assert!(serde_json::from_str::<Input>(r#"{"action":"shortcut","shortcut":"save","modifiers":["meta"]}"#).is_err());
    }

    #[test]
    fn clicks_are_one_guarded_packet_for_updated_windows_only() {
        let packets = Input::Click {x: 2, y: 3, button: Button::Right}.messages(100, 100).unwrap();
        assert_eq!(packets.len(), 1);
        assert!(packets[0].mouse_event().ordinary_desktop_only);
        assert_eq!(packets[0].mouse_event().mask, MOUSE_TYPE_CLICK | (MOUSE_BUTTON_RIGHT << 3));
        let mut peer = PeerInfo {platform: "Windows".into(), ..PeerInfo::default()};
        assert!(!ordinary_input_supported(&peer));
        peer.platform_additions = r#"{"soft_desk_ordinary_input_v1":true}"#.into();
        assert!(ordinary_input_supported(&peer));
        peer.platform = "Linux".into();
        assert!(!ordinary_input_supported(&peer));
    }

    #[test]
    fn local_clipboard_shortcuts_mark_only_copy_and_paste_keys() {
        for (command, key) in [(Shortcut::CopySelection, b'c'), (Shortcut::PasteClipboard, b'v')] {
            let request = Input::Shortcut { shortcut: command };
            assert!(request.uses_local_clipboard());
            let packets = request.messages(1, 1).unwrap();
            let event = packets[0].key_event();
            assert!(event.ordinary_desktop_only && event.local_clipboard_shortcut && event.press);
            assert_eq!(event.chr(), u32::from(key));
        }
        assert!(!Input::Shortcut { shortcut: Shortcut::Save }.uses_local_clipboard());
    }

    #[test]
    fn exclusive_lock_requires_the_new_windows_capability() {
        let mut peer = PeerInfo {platform: "Windows".into(), ..PeerInfo::default()};
        peer.platform_additions = r#"{"soft_desk_ordinary_input_v1":true}"#.into();
        assert!(ordinary_input_supported(&peer));
        assert!(!ordinary_lock_supported(&peer));
        peer.platform_additions =
            r#"{"soft_desk_ordinary_input_v1":true,"soft_desk_ordinary_lock_v1":true}"#.into();
        assert!(ordinary_lock_supported(&peer));
        peer.platform = "macOS".into();
        assert!(!ordinary_lock_supported(&peer));
    }
}
