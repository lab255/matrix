//! matrix-clipd: runs on a machine controlled through Matrix and sends its clipboard text out
//! through the Matrix HID bridge's vendor interface. No network access is needed on the target.
//!
//!   matrix-clipd                 watch the clipboard and send every new text
//!   matrix-clipd --once          send the current clipboard text and exit
//!   matrix-clipd --vid 1209 --pid 0001 --interval-ms 300
//!
//! NOTE: the framing is unit tested; the HID and clipboard access have not been run against a
//! real bridge yet.

// Installed builds start at logon; without this Windows opens a console window for them.
#![cfg_attr(all(windows, not(debug_assertions)), windows_subsystem = "windows")]

mod framing;

use std::{
    process::ExitCode,
    thread::sleep,
    time::{Duration, Instant},
};

use hidapi::{HidApi, HidDevice};

const USAGE_PAGE_VENDOR: u16 = 0xFF00;

struct Options {
    vid: u16,
    pid: u16,
    interval: Duration,
    once: bool,
}

fn parse_args() -> Result<Options, String> {
    let mut o = Options { vid: 0x1209, pid: 0x0001, interval: Duration::from_millis(300), once: false };
    let mut args = std::env::args().skip(1);
    while let Some(a) = args.next() {
        let mut value = |name: &str| args.next().ok_or(format!("{name} needs a value"));
        match a.as_str() {
            "--once" => o.once = true,
            "--vid" => o.vid = u16::from_str_radix(&value("--vid")?, 16).map_err(|e| format!("--vid: {e}"))?,
            "--pid" => o.pid = u16::from_str_radix(&value("--pid")?, 16).map_err(|e| format!("--pid: {e}"))?,
            "--interval-ms" => {
                o.interval = Duration::from_millis(value("--interval-ms")?.parse().map_err(|e| format!("--interval-ms: {e}"))?)
            }
            "-h" | "--help" => return Err("usage: matrix-clipd [--once] [--vid hex] [--pid hex] [--interval-ms n]".into()),
            other => return Err(format!("unknown option {other}")),
        }
    }
    Ok(o)
}

/// The product name the bridge firmware reports (firmware/avr/Descriptors.c).
const BRIDGE_PRODUCT: &str = "Matrix HID Bridge";

/// Open the bridge's vendor interface. The bridge has three HID interfaces; pick the one with the vendor usage page.
///
/// The bridge uses a shared test vendor and product ID, so those alone do not say a device is a
/// Matrix bridge, and whatever is picked hears every clipboard change. So it must also call itself
/// one, and when two devices do, neither is used: one of them is not the bridge, and there is no
/// telling which. (A device plugged into this machine can already act as a keyboard; this keeps the
/// clipboard from going to one that merely shares the IDs.)
fn open_bridge(api: &HidApi, o: &Options) -> Option<HidDevice> {
    let candidates: Vec<_> = api
        .device_list()
        .filter(|d| d.vendor_id() == o.vid && d.product_id() == o.pid)
        .filter(|d| d.product_string() == Some(BRIDGE_PRODUCT))
        .collect();
    let vendor: Vec<_> = {
        let by_page: Vec<_> = candidates.iter().filter(|d| d.usage_page() == USAGE_PAGE_VENDOR).collect();
        // Some platforms do not report usage pages; the vendor interface is the third one.
        if by_page.is_empty() { candidates.iter().filter(|d| d.interface_number() == 2).collect() } else { by_page }
    };
    match vendor.as_slice() {
        [one] => one.open_device(api).ok(),
        [] => None,
        many => {
            eprintln!("matrix-clipd: {} devices call themselves a Matrix HID bridge; using none of them", many.len());
            None
        }
    }
}

/// A report carrying only the reset byte: "the daemon is here, and nothing is half sent".
fn announce() -> [u8; framing::REPORT_SIZE + 1] {
    let mut report = [0u8; framing::REPORT_SIZE + 1];
    report[1] = 1;
    report[2] = framing::RESET;
    report
}

fn send_text(device: &HidDevice, text: &str) -> Result<(), hidapi::HidError> {
    for report in framing::reports(&framing::stream_bytes(text)) {
        // hidapi wants the report ID first; this interface has none, so it is zero.
        let mut buf = [0u8; framing::REPORT_SIZE + 1];
        buf[1..].copy_from_slice(&report);
        device.write(&buf)?;
    }
    Ok(())
}

fn main() -> ExitCode {
    let options = match parse_args() {
        Ok(o) => o,
        Err(message) => {
            eprintln!("{message}");
            return ExitCode::from(2);
        }
    };
    let mut clipboard = match arboard::Clipboard::new() {
        Ok(c) => c,
        Err(e) => {
            eprintln!("cannot access the clipboard: {e}");
            return ExitCode::FAILURE;
        }
    };
    let mut api = match HidApi::new() {
        Ok(a) => a,
        Err(e) => {
            eprintln!("cannot initialise HID access: {e}");
            return ExitCode::FAILURE;
        }
    };

    let mut device: Option<HidDevice> = None;
    let mut inbound = framing::Inbound::default();
    let mut last_sent: Option<String> = None;
    let mut last_announce = Instant::now();
    let mut announced_missing = false;
    loop {
        if device.is_none() {
            let _ = api.refresh_devices();
            device = open_bridge(&api, &options);
            match &device {
                Some(d) => {
                    eprintln!("connected to the Matrix HID bridge");
                    announced_missing = false;
                    // If an earlier send was cut short, make the server drop the fragment it holds.
                    let _ = d.write(&announce());
                    inbound = framing::Inbound::default();
                    last_announce = Instant::now();
                }
                None if options.once => {
                    eprintln!("no Matrix HID bridge found ({:04x}:{:04x})", options.vid, options.pid);
                    return ExitCode::FAILURE;
                }
                None => {
                    if !announced_missing {
                        eprintln!("waiting for the Matrix HID bridge ({:04x}:{:04x})", options.vid, options.pid);
                        announced_missing = true;
                    }
                    sleep(Duration::from_secs(2));
                    continue;
                }
            }
        }
        // Say "still here" now and then: the server forgets the daemon whenever the bridge blips, and
        // an idle clipboard would otherwise never remind it. Sent only between texts, so it cannot cut one short.
        if last_announce.elapsed() >= Duration::from_secs(5) {
            last_announce = Instant::now();
            if device.as_ref().expect("device is open").write(&announce()).is_err() {
                eprintln!("lost the bridge");
                device = None;
                sleep(Duration::from_secs(1));
                continue;
            }
        }
        // Anything that is not text (images, files) reads as an error and is skipped.
        let text = clipboard.get_text().unwrap_or_default();
        if framing::should_send(&text, last_sent.as_deref()) {
            match send_text(device.as_ref().expect("device is open"), &text) {
                Ok(()) => last_sent = Some(text),
                Err(e) => {
                    eprintln!("lost the bridge: {e}");
                    device = None;       // the same text is retried once the bridge is back
                    if options.once {
                        return ExitCode::FAILURE;
                    }
                    sleep(Duration::from_secs(1));      // do not spin if the device opens but cannot be written
                    continue;
                }
            }
        }
        if options.once {
            return ExitCode::SUCCESS;
        }
        // Wait for the next poll by listening: text sent by a Matrix client for this machine's clipboard arrives here.
        let mut report = [0u8; framing::REPORT_SIZE];
        let wait_ms = options.interval.as_millis().min(i32::MAX as u128) as i32;
        match device.as_ref().expect("device is open").read_timeout(&mut report, wait_ms) {
            Ok(n) if n > 0 => {
                for text in inbound.feed(&report[..n]) {
                    if clipboard.set_text(text.clone()).is_ok() {
                        last_sent = Some(text);      // do not echo it straight back
                    }
                }
            }
            Ok(_) => {}
            Err(e) => {
                eprintln!("lost the bridge: {e}");
                device = None;
                sleep(Duration::from_secs(1));
            }
        }
    }
}
