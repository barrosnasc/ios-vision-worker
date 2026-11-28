#![cfg_attr(target_arch = "wasm32", no_std)]

//! Text-only OLED HUD; colors, brightness, pixel shift and cancellation belong to the host.
//! Build without Cargo/WASI (release optimization, bounded linear memory):
//! rustc --edition=2021 --target wasm32-unknown-unknown --crate-type=cdylib \
//!   -C opt-level=s -C panic=abort -C strip=symbols \
//!   -C link-arg=--initial-memory=2097152 -C link-arg=--max-memory=4194304 \
//!   ios/VisionWorker/Examples/ui-transparent-hud.rs -o /tmp/ui.wasm
//! Native checks: rustc --edition=2021 --test <this-file> -o /tmp/hud-tests

extern crate alloc;

use alloc::{format, string::String, vec::Vec};

#[cfg(target_arch = "wasm32")]
mod memory {
    use core::{
        alloc::{GlobalAlloc, Layout},
        ptr,
        sync::atomic::{AtomicUsize, Ordering},
    };

    struct Bump;
    static NEXT: AtomicUsize = AtomicUsize::new(0);
    extern "C" {
        static __heap_base: u8;
    }

    // OLEDUIRenderer creates a fresh instance per snapshot. Nothing survives a render.
    // Never hand out a pointer beyond the actual exported memory; OOM traps to fallback.
    unsafe impl GlobalAlloc for Bump {
        unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
            let base = ptr::addr_of!(__heap_base) as usize;
            let mut current = NEXT.load(Ordering::Relaxed);
            loop {
                let Some(address) = base
                    .checked_add(current)
                    .and_then(|p| p.checked_add(layout.align() - 1))
                    .map(|p| p & !(layout.align() - 1))
                else {
                    return ptr::null_mut();
                };
                let Some(end) = address.checked_add(layout.size()) else {
                    return ptr::null_mut();
                };
                if end > core::arch::wasm32::memory_size(0) * 65536 {
                    return ptr::null_mut();
                }
                match NEXT.compare_exchange_weak(
                    current,
                    end - base,
                    Ordering::SeqCst,
                    Ordering::Relaxed,
                ) {
                    Ok(_) => return address as *mut u8,
                    Err(observed) => current = observed,
                }
            }
        }
        unsafe fn dealloc(&self, _pointer: *mut u8, _layout: Layout) {}
    }

    #[global_allocator]
    static ALLOCATOR: Bump = Bump;

    #[panic_handler]
    fn panic(_info: &core::panic::PanicInfo) -> ! {
        core::arch::wasm32::unreachable()
    }

    /// Host ABI: alloc(i32) -> i32. Input JSON is at most 16 KiB.
    #[no_mangle]
    pub extern "C" fn alloc(size: i32) -> i32 {
        if !(1..=16384).contains(&size) {
            return 0;
        }
        let layout = Layout::from_size_align(size as usize, 8).unwrap();
        unsafe { ALLOCATOR.alloc(layout) as i32 }
    }

    /// UTF-8 JSON output, packed as (out_ptr << 32) | out_len. No host imports.
    #[no_mangle]
    pub extern "C" fn render_ui(input_ptr: i32, input_len: i32) -> i64 {
        if input_ptr <= 0 || !(1..=16384).contains(&input_len) {
            return 0;
        }
        let start = input_ptr as usize;
        let capacity = core::arch::wasm32::memory_size(0) * 65536;
        if start > capacity || input_len as usize > capacity - start {
            return 0;
        }
        let bytes = unsafe { core::slice::from_raw_parts(start as *const u8, input_len as usize) };
        let Ok(json) = core::str::from_utf8(bytes) else {
            return 0;
        };
        let output = super::render_layout(json);
        if output.len() > 8192 {
            return 0;
        }
        let packed = ((output.as_ptr() as u32 as u64) << 32) | output.len() as u64;
        core::mem::forget(output);
        packed as i64
    }
}

// Small, zero-copy reader for host-produced JSON. Field lookup stays at the object's
// own depth, honors escaped quotes, and never mistakes an audit field for telemetry.
#[derive(Clone, Copy)]
struct Json<'a>(&'a str);

fn token(input: &str, depth: usize) -> Option<(&str, &str)> {
    if depth > 16 {
        return None;
    }
    let text = input.trim_start();
    let bytes = text.as_bytes();
    let end = match *bytes.first()? {
        b'"' => {
            let mut i = 1;
            loop {
                match *bytes.get(i)? {
                    b'\\' => {
                        i += 2;
                    }
                    b'"' => break i + 1,
                    _ => {
                        i += 1;
                    }
                }
            }
        }
        b'{' | b'[' => {
            let close = if bytes[0] == b'{' { '}' } else { ']' };
            let mut rest = &text[1..];
            loop {
                rest = rest.trim_start();
                if rest.starts_with(close) {
                    break text.len() - rest.len() + 1;
                }
                if rest.starts_with([',', ':']) {
                    rest = &rest[1..];
                    continue;
                }
                rest = token(rest, depth + 1)?.1;
            }
        }
        _ => text
            .find([',', '}', ']', ' ', '\n', '\r', '\t'])
            .unwrap_or(text.len()),
    };
    if end == 0 {
        return None;
    }
    Some((&text[..end], &text[end..]))
}

impl<'a> Json<'a> {
    fn field(self, name: &str) -> Self {
        let Some(mut rest) = self.0.trim().strip_prefix('{') else {
            return Self("");
        };
        while let Some((key, tail)) = token(rest, 0) {
            let Some(tail) = tail.trim_start().strip_prefix(':') else {
                break;
            };
            let Some((value, tail)) = token(tail, 0) else {
                break;
            };
            if key.strip_prefix('"').and_then(|s| s.strip_suffix('"')) == Some(name) {
                return Self(value);
            }
            let Some(tail) = tail.trim_start().strip_prefix(',') else {
                break;
            };
            rest = tail;
        }
        Self("")
    }

    fn items(self) -> impl Iterator<Item = Self> {
        let mut rest = self.0.trim().strip_prefix('[').unwrap_or("");
        core::iter::from_fn(move || {
            if rest.trim_start().starts_with(']') {
                return None;
            }
            let (value, tail) = token(rest, 0)?;
            rest = tail.trim_start().strip_prefix(',').unwrap_or(tail);
            Some(Self(value))
        })
    }

    fn text(self) -> String {
        let raw = self.0.trim();
        if raw.is_empty() || raw == "null" {
            return String::from("--");
        }
        let Some(quoted) = raw.strip_prefix('"').and_then(|s| s.strip_suffix('"')) else {
            return raw.into();
        };
        let mut result = String::new();
        let mut chars = quoted.chars();
        while let Some(c) = chars.next() {
            if c != '\\' {
                result.push(c);
                continue;
            }
            match chars.next() {
                Some('"') => result.push('"'),
                Some('\\') => result.push('\\'),
                Some('/') => result.push('/'),
                Some('n') => result.push('\n'),
                Some('r') => result.push('\r'),
                Some('t') => result.push('\t'),
                Some('b') => result.push('\x08'),
                Some('f') => result.push('\x0c'),
                Some('u') => {
                    let mut code = 0u32;
                    for _ in 0..4 {
                        code = code * 16 + chars.next().and_then(|c| c.to_digit(16)).unwrap_or(0);
                    }
                    if (0xD800..=0xDBFF).contains(&code) {
                        if chars.next() != Some('\\') || chars.next() != Some('u') {
                            return String::from("--");
                        }
                        let mut low = 0u32;
                        for _ in 0..4 {
                            low = low * 16 + chars.next().and_then(|c| c.to_digit(16)).unwrap_or(0);
                        }
                        if !(0xDC00..=0xDFFF).contains(&low) {
                            return String::from("--");
                        }
                        code = 0x10000 + ((code - 0xD800) << 10) + low - 0xDC00;
                    }
                    result.push(char::from_u32(code).unwrap_or('\u{FFFD}'));
                }
                _ => return String::from("--"),
            }
        }
        result
    }

    fn number(self, decimals: usize) -> String {
        match self.0.trim().parse::<f64>() {
            Ok(n) if n.is_finite() && n >= 0.0 => format!("{n:.decimals$}"),
            _ => String::from("--"),
        }
    }
}

// Bound display text by Unicode scalars, then escape JSON (including control chars).
// A shortened value is visibly marked; unknown/null values never look like real zeros.
fn quote(text: &str) -> String {
    let mut out = String::from("\"");
    let shortened = text.chars().count() > 80;
    for c in text.chars().take(if shortened { 79 } else { 80 }) {
        match c {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            c if c.is_control() => out.push(' '),
            c => out.push(c),
        }
    }
    if shortened {
        out.push('…');
    }
    out.push('"');
    out
}

fn row(label: &str, value: &str, tone: &str) -> String {
    format!(
        "{{\"label\":{},\"value\":{},\"tone\":{}}}",
        quote(label),
        quote(value),
        quote(tone)
    )
}

fn section(title: &str, rows: &[String]) -> String {
    format!(
        "{{\"title\":{},\"rows\":[{}]}}",
        quote(title),
        rows.join(",")
    )
}

fn render_layout(input: &str) -> String {
    let json = Json(input);
    let state = json.field("state").text();
    let tone = if state == "conserving" {
        "warning"
    } else {
        "accent"
    };
    let network = section(
        "LINK / HTTP",
        &[row(
            &json.field("listener_state").text(),
            &json.field("endpoint").text(),
            tone,
        )],
    );
    let queued: Vec<_> = json
        .field("jobs")
        .items()
        .filter(|job| job.field("state").text() == "queued")
        .take(2)
        .map(|job| {
            job.field("job_id")
                .text()
                .chars()
                .take(8)
                .collect::<String>()
        })
        .collect();
    let fifo = if queued.is_empty() {
        json.field("queue_depth").text()
    } else {
        format!(
            "{} | {}",
            json.field("queue_depth").text(),
            queued.join(" > ")
        )
    };
    let active = json.field("active_job");
    let active_text = if active.0.is_empty() || active.0 == "null" {
        String::from("none")
    } else {
        format!(
            "{} / {}",
            active.field("job_id").text(),
            active.field("state").text()
        )
    };
    let worker = section(
        "WORKER / FIFO",
        &[
            row("WAITING", &fifo, tone),
            row("ACTIVE", &active_text, "normal"),
        ],
    );
    let estimate =
        if json.field("estimated_ms").0.is_empty() || json.field("estimated_ms").0 == "null" {
            String::from("-- / no samples")
        } else {
            format!(
                "{} ms / {}",
                json.field("estimated_ms").number(1),
                json.field("confidence").text()
            )
        };
    let system_title = match json.field("sleep_mode").0 {
        "true" => "SYSTEM / SLEEP",
        "false" => "SYSTEM / AWAKE",
        _ => "SYSTEM / LIVE", // Older hosts did not publish sleep_mode.
    };
    let system = section(
        system_title,
        &[
            row(
                "MEM / THERM",
                &format!(
                    "{} MiB / {}",
                    json.field("available_memory_mb").number(0),
                    json.field("thermal_state").text()
                ),
                "normal",
            ),
            row(
                "OK / FAIL",
                &format!(
                    "{} / {}",
                    json.field("completed_jobs").text(),
                    json.field("failed_jobs").text()
                ),
                "muted",
            ),
            row("EMA", &estimate, "normal"),
        ],
    );
    // Host supplies up to eight accesses, oldest first; show the two newest, newest first.
    let accesses: Vec<_> = json.field("recent_accesses").items().take(8).collect();
    let mut audit_rows = Vec::new();
    for access in accesses.iter().rev().take(2) {
        let modules: Vec<_> = access
            .field("wasm_modules")
            .items()
            .map(Json::text)
            .collect();
        let modules = if modules.is_empty() {
            String::from("none")
        } else {
            modules.join("+")
        };
        let dimensions = match (access.field("width").text(), access.field("height").text()) {
            (w, h) if w != "--" && h != "--" => format!("{w}x{h}"),
            _ => String::from("--x--"),
        };
        let result = access.field("result").text();
        let failed = access.field("state").text() == "failed";
        let label: String = access.field("job_id").text().chars().take(8).collect();
        audit_rows.push(row(
            &label,
            &format!(
                "{} B {dimensions} / {result} / {modules}",
                access.field("input_bytes").text()
            ),
            if failed { "warning" } else { "muted" },
        ));
    }
    if audit_rows.is_empty() {
        audit_rows.push(row("ACCESS", "no requests yet", "muted"));
    }
    let audit = section(
        &format!(
            "ACCESS / LAST {} OF {}",
            accesses.len().min(2),
            accesses.len()
        ),
        &audit_rows,
    );
    format!("{{\"title\":\"VISION / WASM HUD\",\"subtitle\":{},\"show_cancel_button\":true,\"sections\":[{network},{worker},{system},{audit}]}}", quote(&state))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sleep_status_is_optional_and_does_not_add_rows() {
        for (input, title) in [
            (r#"{"sleep_mode":true}"#, "SYSTEM / SLEEP"),
            (r#"{"sleep_mode":false}"#, "SYSTEM / AWAKE"),
            ("{}", "SYSTEM / LIVE"),
        ] {
            let output = render_layout(input);
            assert!(output.contains(title));
            assert_eq!(output.matches("\"label\"").count(), 7);
        }
    }

    #[test]
    fn nested_keys_and_escaped_strings_do_not_shadow_root_fields() {
        let json = Json(
            r#"{"active_job":{"state":"running"},"note":"escaped \"state\":busy","state":"idle"}"#,
        );
        assert_eq!(json.field("state").text(), "idle");
        assert_eq!(json.field("active_job").field("state").text(), "running");
        assert_eq!(json.field("note").text(), "escaped \"state\":busy");
        assert_eq!(Json(r#""\u0041\uD83D\uDE80""#).text(), "A🚀");
    }

    #[test]
    fn missing_values_remain_unknown_and_text_is_bounded_and_escaped() {
        let output = render_layout("{}");
        assert!(output.contains("no samples"));
        assert!(output.contains("-- MiB / --"));
        assert!(output.contains("no requests yet"));
        assert_eq!(quote("a\"b\\c\nd"), "\"a\\\"b\\\\c d\"");
        assert_eq!(quote(&"á".repeat(81)).chars().count(), 82); // quotes + 80 chars
        assert!(quote(&"á".repeat(81)).ends_with("…\""));
    }

    #[test]
    fn live_worker_and_recent_audit_are_rendered_in_host_order() {
        let output = render_layout(
            r#"{
          "state":"busy","endpoint":"192.168.18.137:8085","listener_state":"ready",
          "available_memory_mb":3365.34,"thermal_state":"nominal","queue_depth":2,
          "active_job":{"job_id":"ABCDEF12","state":"running"},
          "jobs":[{"job_id":"ABCDEF12","state":"running"},{"job_id":"12345678","state":"queued"},{"job_id":"87654321","state":"queued"}],
          "completed_jobs":4,"failed_jobs":1,"estimated_ms":0.8565,"confidence":"heuristic",
          "recent_accesses":[{"job_id":"old","input_bytes":23,"state":"failed","result":"failed","wasm_modules":[]},
            {"job_id":"middle","input_bytes":69,"width":1,"height":1,"state":"completed","result":"fallback","wasm_modules":["fallback"]},
            {"job_id":"newest","input_bytes":69,"width":1,"height":1,"state":"completed","result":"waited","wasm_modules":["wait.wasm"]}]
        }"#,
        );
        assert!(output.contains("ABCDEF12 / running"));
        assert!(output.contains("2 | 12345678 > 87654321"));
        assert!(output.contains("3365 MiB / nominal"));
        assert!(output.contains("0.9 ms / heuristic"));
        assert!(output.contains("69 B 1x1 / waited / wait.wasm"));
        assert!(output.find("newest").unwrap() < output.find("middle").unwrap());
        assert!(!output.contains("23 B"));
        assert_eq!(output.matches("\"label\"").count(), 8);
        assert_eq!(output.matches("\"rows\"").count(), 4);
    }
}
