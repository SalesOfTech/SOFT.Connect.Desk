use chrono::{Datelike, Duration, Utc};
use hbb_common::{
    base64::{engine::general_purpose::{STANDARD, URL_SAFE_NO_PAD}, Engine},
    rand::{rngs::OsRng, RngCore},
};
use rcgen::{date_time_ymd, CertificateParams, DnType, ExtendedKeyUsagePurpose, KeyPair, KeyUsagePurpose};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::{net::Ipv4Addr, sync::Mutex};

const SERVICE: &str = "tech.salesof.soft-connect-desk.mcp";
const KEY: &str = "operator-mcp-bearer";
const TLS: &str = "operator-mcp-tls";
#[cfg(windows)]
const STORE_ERROR: &str = "Windows Credential Manager could not access the MCP credentials.";
#[cfg(target_os = "linux")]
const STORE_ERROR: &str = "Linux Secret Service is unavailable or locked in this desktop session.";
#[cfg(target_os = "macos")]
const STORE_ERROR: &str = "macOS Keychain could not access the MCP credentials.";
const CERT_ERROR: &str = "Could not generate the MCP HTTPS certificate.";
static CREDENTIALS: Mutex<()> = Mutex::new(());

#[cfg(not(target_os = "macos"))]
fn entry(name: &str) -> Result<keyring::Entry, &'static str> {
    keyring::Entry::new(SERVICE, name).map_err(|_| STORE_ERROR)
}

#[cfg(not(target_os = "macos"))]
fn read(name: &str) -> Result<Option<String>, &'static str> {
    match entry(name)?.get_password() {
        Ok(value) => Ok(Some(value)),
        Err(keyring::Error::NoEntry) => Ok(None),
        Err(_) => Err(STORE_ERROR),
    }
}

#[cfg(not(target_os = "macos"))]
fn write(name: &str, value: &str) -> Result<(), &'static str> {
    entry(name)?.set_password(value).map_err(|_| STORE_ERROR)
}

#[cfg(target_os = "macos")]
fn read(name: &str) -> Result<Option<String>, &'static str> {
    match security_framework::passwords::get_generic_password(SERVICE, name) {
        Ok(bytes) => String::from_utf8(bytes).map(Some).map_err(|_| STORE_ERROR),
        Err(error) if error.code() == -25300 => Ok(None), // errSecItemNotFound
        Err(_) => Err(STORE_ERROR),
    }
}

#[cfg(target_os = "macos")]
fn write(name: &str, value: &str) -> Result<(), &'static str> {
    security_framework::passwords::set_generic_password(SERVICE, name, value.as_bytes())
        .map_err(|_| STORE_ERROR)
}

fn valid_key(key: &str) -> bool {
    key.len() == 43 && URL_SAFE_NO_PAD.decode(key).is_ok_and(|bytes| bytes.len() == 32)
}

pub(super) fn key(rotate: bool) -> Result<Value, &'static str> {
    let _guard = CREDENTIALS.lock().map_err(|_| STORE_ERROR)?;
    if !rotate {
        if let Some(key) = read(KEY)? {
            if !valid_key(&key) {
                return Err("The MCP key is invalid. Reissue it in Operator settings.");
            }
            return Ok(json!({ "key": key }));
        }
    }
    let mut bytes = [0; 32];
    OsRng.try_fill_bytes(&mut bytes).map_err(|_| STORE_ERROR)?;
    let key = URL_SAFE_NO_PAD.encode(bytes);
    write(KEY, &key)?;
    Ok(json!({ "key": key }))
}

#[derive(Deserialize, Serialize)]
struct Certificate {
    host_hash: String,
    cert_der: String,
    key_der: String,
    expires: String,
}

fn valid_host(host: &str) -> bool {
    if let Ok(ip) = host.parse::<Ipv4Addr>() {
        return ip.is_private() || (ip.octets()[0] == 100 && (64..=127).contains(&ip.octets()[1]));
    }
    host.len() <= 253 && host != "localhost" && host.split('.').all(|label| {
        (1..=63).contains(&label.len())
            && !label.starts_with('-') && !label.ends_with('-')
            && label.bytes().all(|c| c.is_ascii_alphanumeric() || c == b'-')
    }) && host.bytes().any(|c| c.is_ascii_alphabetic())
}

fn issue(host: &str, host_hash: String) -> Result<Certificate, &'static str> {
    let mut params = CertificateParams::new(vec![host.to_owned()]).map_err(|_| CERT_ERROR)?;
    params.distinguished_name.push(DnType::CommonName, "SOFT.Connect.Desk Operator MCP");
    let today = Utc::now().date_naive();
    let from = today - Duration::days(1);
    let until = today + Duration::days(365);
    params.not_before = date_time_ymd(from.year(), from.month() as u8, from.day() as u8);
    params.not_after = date_time_ymd(until.year(), until.month() as u8, until.day() as u8);
    params.key_usages = vec![KeyUsagePurpose::DigitalSignature];
    params.extended_key_usages = vec![ExtendedKeyUsagePurpose::ServerAuth];
    let private = KeyPair::generate().map_err(|_| CERT_ERROR)?;
    let cert = params.self_signed(&private).map_err(|_| CERT_ERROR)?;
    Ok(Certificate {
        host_hash,
        cert_der: STANDARD.encode(cert.der().as_ref()),
        key_der: STANDARD.encode(private.serialize_der()),
        expires: until.to_string(),
    })
}

fn pem(label: &str, encoded_der: &str) -> Result<String, &'static str> {
    let mut result = format!("-----BEGIN {label}-----\n");
    for row in encoded_der.as_bytes().chunks(64) {
        result.push_str(std::str::from_utf8(row).map_err(|_| CERT_ERROR)?);
        result.push('\n');
    }
    result.push_str(&format!("-----END {label}-----\n"));
    Ok(result)
}

pub(super) fn certificate(host: &str, renew: bool) -> Result<Value, &'static str> {
    let host = host.to_ascii_lowercase();
    if !valid_host(&host) {
        return Err("Enter a valid HTTPS hostname or select a private IP address.");
    }
    let _guard = CREDENTIALS.lock().map_err(|_| STORE_ERROR)?;
    let host_hash = hex::encode(Sha256::digest(host.as_bytes()));
    let cert = if renew {
        None
    } else {
        match read(TLS)? {
            Some(raw) => Some(serde_json::from_str::<Certificate>(&raw).map_err(|_| {
                "The saved MCP certificate is invalid. Reissue it in Operator settings."
            })?),
            None => None,
        }
    };
    let cert = match cert {
        Some(cert) if cert.host_hash == host_hash => cert,
        _ => {
            let cert = issue(&host, host_hash)?;
            let value = serde_json::to_string(&cert).map_err(|_| STORE_ERROR)?;
            write(TLS, &value)?;
            cert
        }
    };
    let der = STANDARD.decode(&cert.cert_der).map_err(|_| CERT_ERROR)?;
    Ok(json!({
        "pem": pem("CERTIFICATE", &cert.cert_der)?,
        "private_key": pem("PRIVATE KEY", &cert.key_der)?,
        "expires": cert.expires,
        "fingerprint": hex::encode(Sha256::digest(&der)),
    }))
}

pub(crate) fn app_call(operation: &str) -> Option<String> {
    let action = operation.strip_prefix("operator-mcp-app-")?;
    let result = match action {
        "key" => key(false),
        "rotate-key" => key(true),
        "started" => super::runtime::set_listening(true),
        "stopped" => super::runtime::set_listening(false),
        "list" => super::runtime::list(),
        _ => {
            if let Some(host) = action.strip_prefix("tls:") {
                certificate(host, false)
            } else if let Some(host) = action.strip_prefix("renew-tls:") {
                certificate(host, true)
            } else {
                Err("Unknown Operator MCP operation.")
            }
        }
    };
    Some(result.unwrap_or_else(|error| json!({ "error": error })).to_string())
}
