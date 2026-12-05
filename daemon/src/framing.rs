//! Framing of clipboard text for the HID bridge's vendor interface.
//!
//! The bridge exchanges 64-byte HID reports: one length byte, then up to 60 bytes of data. The
//! stream of data bytes is opaque to the bridge; the server reads it as UTF-8 text terminated by
//! a zero byte (see docs/hid-uart.md).

pub const REPORT_SIZE: usize = 64;
pub const MAX_CHUNK: usize = 60;
/// Larger clipboards are not sent: the serial link behind the bridge carries about 10 kB/s.
pub const MAX_TEXT_BYTES: usize = 256 * 1024;

/// Sent alone after (re)connecting: tells the server to discard any partly received text.
pub const RESET: u8 = 0x18;

/// Bytes to put on the stream for one clipboard text: the text without the two control bytes the
/// stream reserves, then a terminator.
pub fn stream_bytes(text: &str) -> Vec<u8> {
    let mut out: Vec<u8> = text.bytes().filter(|&b| b != 0 && b != RESET).collect();
    out.push(0);
    out
}

/// Split stream bytes into HID reports (without the report-ID byte that some APIs prepend).
pub fn reports(stream: &[u8]) -> Vec<[u8; REPORT_SIZE]> {
    stream
        .chunks(MAX_CHUNK)
        .map(|chunk| {
            let mut report = [0u8; REPORT_SIZE];
            report[0] = chunk.len() as u8;
            report[1..=chunk.len()].copy_from_slice(chunk);
            report
        })
        .collect()
}

/// Reassembles text arriving from the server (the same stream format in the other direction).
#[derive(Default)]
pub struct Inbound {
    buf: Vec<u8>,
}

impl Inbound {
    /// Feed one received report. Returns each text completed by it.
    pub fn feed(&mut self, report: &[u8]) -> Vec<String> {
        let mut done = Vec::new();
        let Some((&len, data)) = report.split_first() else { return done };
        for &b in data.iter().take((len as usize).min(MAX_CHUNK)) {
            match b {
                0 => {
                    if let Ok(text) = String::from_utf8(std::mem::take(&mut self.buf)) {
                        if !text.is_empty() {
                            done.push(text);
                        }
                    }
                }
                RESET => self.buf.clear(),
                _ if self.buf.len() < MAX_TEXT_BYTES => self.buf.push(b),
                _ => {}
            }
        }
        done
    }
}

/// Whether a clipboard change should be sent.
pub fn should_send(text: &str, last_sent: Option<&str>) -> bool {
    !text.is_empty() && text.len() <= MAX_TEXT_BYTES && Some(text) != last_sent
}

#[cfg(test)]
mod tests {
    use super::*;

    /// What the server does with the reports: concatenate the data bytes and split on zero.
    fn reassemble(reports: &[[u8; REPORT_SIZE]]) -> Vec<String> {
        let mut texts = Vec::new();
        let mut current = Vec::new();
        for r in reports {
            for &b in &r[1..=r[0] as usize] {
                if b == 0 {
                    texts.push(String::from_utf8(std::mem::take(&mut current)).unwrap());
                } else {
                    current.push(b);
                }
            }
        }
        assert!(current.is_empty(), "unterminated text");
        texts
    }

    #[test]
    fn short_text_is_one_report() {
        let r = reports(&stream_bytes("hi"));
        assert_eq!(r.len(), 1);
        assert_eq!(&r[0][..4], &[3, b'h', b'i', 0]);
        assert!(r[0][4..].iter().all(|&b| b == 0));
    }

    #[test]
    fn long_text_round_trips_across_reports() {
        for len in [0usize, 1, 58, 59, 60, 61, 119, 120, 121, 5000] {
            let text: String = "héllo ✓ wörld ".chars().cycle().take(len).collect();
            let r = reports(&stream_bytes(&text));
            assert!(r.iter().all(|rep| rep[0] as usize <= MAX_CHUNK && rep[0] > 0));
            assert_eq!(reassemble(&r), vec![text.clone()], "length {len}");
            assert_eq!(r.len(), (text.len() + 1).div_ceil(MAX_CHUNK));
        }
    }

    #[test]
    fn consecutive_texts_stay_separate() {
        let mut all = reports(&stream_bytes("first"));
        all.extend(reports(&stream_bytes("second")));
        assert_eq!(reassemble(&all), vec!["first", "second"]);
    }

    #[test]
    fn embedded_zero_bytes_cannot_split_a_text() {
        assert_eq!(reassemble(&reports(&stream_bytes("a\0b\u{18}c"))), vec!["abc"]);
    }

    #[test]
    fn inbound_text_is_reassembled() {
        let mut inbound = Inbound::default();
        let mut got = Vec::new();
        for r in reports(&stream_bytes("první")).iter().chain(reports(&stream_bytes(&"x".repeat(150))).iter()) {
            got.extend(inbound.feed(r));
        }
        assert_eq!(got, vec!["první".to_string(), "x".repeat(150)]);
        // A reset discards a partial text; a length byte larger than the report is not trusted.
        assert!(inbound.feed(&[3, b'a', b'b', b'c']).is_empty());
        assert_eq!(inbound.feed(&[4, RESET, b'o', b'k', 0]), vec!["ok"]);
        assert!(inbound.feed(&[200, b'z']).is_empty());
        assert!(inbound.feed(&[]).is_empty());
        assert_eq!(inbound.feed(&[1, 0]), vec!["z"]);
    }

    #[test]
    fn only_new_non_empty_reasonably_sized_text_is_sent() {
        assert!(should_send("x", None));
        assert!(should_send("x", Some("y")));
        assert!(!should_send("x", Some("x")));
        assert!(!should_send("", None));
        assert!(!should_send(&"a".repeat(MAX_TEXT_BYTES + 1), None));
        assert!(should_send(&"a".repeat(MAX_TEXT_BYTES), None));
    }
}
