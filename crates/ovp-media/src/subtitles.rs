//! Subtitle decoding (BOM -> response charset -> UTF-8) and SRT -> UTF-8 WebVTT conversion,
//! bounded to 8 MiB input and output.

use encoding_rs::Encoding;
use ovp_model::{OvpError, Result};

pub const MAX_SUBTITLE_BYTES: usize = 8 * 1024 * 1024;

/// Decodes raw subtitle bytes respecting BOM first, then optional HTTP charset, then UTF-8.
pub fn decode_subtitle_text(raw: &[u8], response_charset: Option<&str>) -> Result<String> {
    if raw.len() > MAX_SUBTITLE_BYTES {
        return Err(OvpError::invalid(format!(
            "subtitle input exceeds {MAX_SUBTITLE_BYTES} bytes"
        )));
    }
    if let Some((enc, bom_len)) = Encoding::for_bom(raw) {
        let (decoded, _, _) = enc.decode(&raw[bom_len..]);
        return Ok(decoded.into_owned());
    }
    if let Some(label) = response_charset.map(str::trim).filter(|s| !s.is_empty()) {
        if let Some(enc) = Encoding::for_label(label.as_bytes()) {
            let (decoded, _, _) = enc.decode(raw);
            return Ok(decoded.into_owned());
        }
    }
    if let Ok(utf8) = std::str::from_utf8(raw) {
        return Ok(utf8.to_string());
    }
    // Fallback to GB18030 for legacy CJK SRT files lacking charset headers.
    let (decoded, _, _) = encoding_rs::GB18030.decode(raw);
    Ok(decoded.into_owned())
}

/// Converts raw SRT bytes to UTF-8 WebVTT bytes.
pub fn convert_srt_to_vtt(raw: &[u8], response_charset: Option<&str>) -> Result<Vec<u8>> {
    let text = decode_subtitle_text(raw, response_charset)?;
    let normalized = text.replace("\r\n", "\n").replace('\r', "\n");

    let mut out = String::with_capacity(normalized.len() + 32);
    out.push_str("WEBVTT\n\n");

    let mut cue_count = 0usize;
    for block in normalized.split("\n\n") {
        let lines: Vec<&str> = block
            .lines()
            .map(str::trim_end)
            .filter(|l| !l.trim().is_empty())
            .collect();
        if lines.is_empty() {
            continue;
        }
        let Some(time_idx) = lines.iter().position(|l| l.contains("-->")) else {
            continue;
        };
        let Some(vtt_time) = convert_srt_timestamp_line(lines[time_idx]) else {
            continue;
        };
        let body = &lines[time_idx + 1..];
        if body.is_empty() {
            continue;
        }
        if cue_count > 0 {
            out.push('\n');
        }
        out.push_str(&vtt_time);
        out.push('\n');
        for b in body {
            out.push_str(b);
            out.push('\n');
        }
        cue_count += 1;
        if out.len() > MAX_SUBTITLE_BYTES {
            return Err(OvpError::invalid(format!(
                "converted VTT exceeds {MAX_SUBTITLE_BYTES} bytes"
            )));
        }
    }

    if cue_count == 0 {
        return Err(OvpError::invalid("SRT subtitle contained no valid cues"));
    }

    Ok(out.into_bytes())
}

fn convert_srt_timestamp_line(line: &str) -> Option<String> {
    let (left, right_full) = line.split_once("-->")?;
    let start = normalize_timestamp(left.trim())?;
    let mut right_parts = right_full.trim().split_whitespace();
    let end = normalize_timestamp(right_parts.next()?)?;
    let rest: Vec<&str> = right_parts.collect();
    if rest.is_empty() {
        Some(format!("{start} --> {end}"))
    } else {
        Some(format!("{start} --> {end} {}", rest.join(" ")))
    }
}

fn normalize_timestamp(raw: &str) -> Option<String> {
    let replaced = raw.replace(',', ".");
    let (hms, ms) = match replaced.split_once('.') {
        Some((h, m)) => (h, m),
        None => (replaced.as_str(), "000"),
    };
    let parts: Vec<&str> = hms.split(':').collect();
    if parts.len() != 3 && parts.len() != 2 {
        return None;
    }
    if !parts.iter().all(|p| !p.is_empty() && p.bytes().all(|b| b.is_ascii_digit())) {
        return None;
    }
    if ms.is_empty() || !ms.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    let ms_norm = match ms.len() {
        1 => format!("{ms}00"),
        2 => format!("{ms}0"),
        3 => ms.to_string(),
        _ => ms[..3].to_string(),
    };
    if parts.len() == 3 {
        Some(format!(
            "{:0>2}:{:0>2}:{:0>2}.{ms_norm}",
            parts[0], parts[1], parts[2]
        ))
    } else {
        Some(format!("00:{:0>2}:{:0>2}.{ms_norm}", parts[0], parts[1]))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn converts_gbk_and_utf8_srt_to_webvtt() {
        let srt = "1\r\n00:00:01,500 --> 00:00:04,250\r\nHello World\r\nLine 2\r\n\r\n2\r\n00:00:05,000 --> 00:00:07,000\r\nSecond Cue\r\n";
        let vtt = String::from_utf8(convert_srt_to_vtt(srt.as_bytes(), None).unwrap()).unwrap();
        assert!(vtt.starts_with("WEBVTT\n\n"));
        assert!(vtt.contains("00:00:01.500 --> 00:00:04.250\nHello World\nLine 2\n"));
        assert!(vtt.contains("00:00:05.000 --> 00:00:07.000\nSecond Cue\n"));

        // GBK encoded SRT ("中文" = D6 D0 CE C4)
        let mut gbk_srt = b"1\n00:00:00,100 --> 00:00:01,200\n".to_vec();
        gbk_srt.extend_from_slice(&[0xD6, 0xD0, 0xCE, 0xC4, b'\n']);
        let gbk_vtt = String::from_utf8(convert_srt_to_vtt(&gbk_srt, Some("gbk")).unwrap()).unwrap();
        assert!(gbk_vtt.contains("中文"));
    }
}
