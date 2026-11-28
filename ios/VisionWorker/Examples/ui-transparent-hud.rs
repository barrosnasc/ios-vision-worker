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

fn layout(title: &str, subtitle: &str, sections: &[String]) -> String {
    format!(
        "{{\"title\":{},\"subtitle\":{},\"show_cancel_button\":true,\"sections\":[{}]}}",
        quote(title),
        quote(subtitle),
        sections.join(",")
    )
}

fn active_text(json: Json<'_>) -> String {
    let active = json.field("active_job");
    if active.0.is_empty() || active.0 == "null" {
        String::from("none")
    } else {
        format!(
            "{} / {}",
            active.field("job_id").text(),
            active.field("state").text()
        )
    }
}

fn render_layout(input: &str) -> String {
    let json = Json(input);
    let state = json.field("state").text();
    let tone = if state == "conserving" {
        "warning"
    } else {
        "accent"
    };
    match json.field("ui_page").text().as_str() {
        "queue" => {
            let mut rows: Vec<_> = json
                .field("jobs")
                .items()
                .take(3)
                .map(|job| {
                    row(
                        &format!(
                            "#{} {}",
                            job.field("queue_order").text(),
                            job.field("job_id").text()
                        ),
                        &format!(
                            "{} / {} ms",
                            job.field("state").text(),
                            job.field("queue_wait_ms").number(1)
                        ),
                        "normal",
                    )
                })
                .collect();
            if rows.is_empty() {
                rows.push(row("JOBS", "none", "muted"));
            }
            layout(
                "VISION / FIFO",
                &state,
                &[
                    section(
                        "WORKER",
                        &[
                            row("WAITING", &json.field("queue_depth").text(), tone),
                            row("ACTIVE", &active_text(json), "normal"),
                        ],
                    ),
                    section("ORDER / ID | STATE / WAIT", &rows),
                ],
            )
        }
        "network" => layout(
            "VISION / NETWORK",
            &state,
            &[
                section(
                    "LINK / HTTP",
                    &[
                        row("ENDPOINT", &json.field("endpoint").text(), tone),
                        row("IPv4", &json.field("ipv4").text(), "normal"),
                        row("PORT", &json.field("port").text(), "normal"),
                        row("LISTENER", &json.field("listener_state").text(), tone),
                        row("SERVER", &json.field("server_message").text(), "normal"),
                    ],
                ),
                section(
                    "CONFIGURATION",
                    &[
                        row("INTERFACE", &json.field("interface").text(), "muted"),
                        row("IP SOURCE", &json.field("ip_configuration").text(), "muted"),
                        row(
                            "PORT SOURCE",
                            &json.field("port_configuration").text(),
                            "muted",
                        ),
                    ],
                ),
            ],
        ),
        "accesses" => {
            // Host sends the last eight accesses, oldest first. Four entries per page,
            // two rows per entry: every access field fits within 8 rows / 4 sections.
            let accesses: Vec<_> = json.field("recent_accesses").items().take(8).collect();
            let page = json
                .field("access_page")
                .0
                .parse::<usize>()
                .unwrap_or(0)
                .min(accesses.len().saturating_sub(1) / 4);
            let mut sections = Vec::new();
            for access in accesses.iter().rev().skip(page * 4).take(4) {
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
                let failed = access.field("state").text() == "failed";
                let tone = if failed { "warning" } else { "normal" };
                sections.push(section(
                    &access.field("job_id").text(),
                    &[
                        row(
                            &format!(
                                "{} B {}x{}",
                                access.field("input_bytes").text(),
                                access.field("width").text(),
                                access.field("height").text()
                            ),
                            &format!(
                                "{} / {} ms",
                                access.field("state").text(),
                                access.field("duration_ms").number(1)
                            ),
                            tone,
                        ),
                        row(
                            &access.field("result").text(),
                            &format!("{} / {}", modules, access.field("wasm_status").text()),
                            tone,
                        ),
                    ],
                ));
            }
            if sections.is_empty() {
                sections.push(section(
                    "ACCESS",
                    &[row("HISTORY", "no requests yet", "muted")],
                ));
            }
            layout(
                "VISION / ACCESSES",
                &format!(
                    "{} / {}",
                    page + 1,
                    (accesses.len().saturating_sub(1) / 4) + 1
                ),
                &sections,
            )
        }
        _ => {
            let system_title = match json.field("sleep_mode").0 {
                "true" => "SYSTEM / SLEEP",
                "false" => "SYSTEM / AWAKE",
                _ => "SYSTEM / LIVE",
            };
            let estimate = if json.field("estimated_ms").0.is_empty()
                || json.field("estimated_ms").0 == "null"
            {
                String::from("-- / no samples")
            } else {
                format!(
                    "{} ms / {}",
                    json.field("estimated_ms").number(1),
                    json.field("confidence").text()
                )
            };
            layout(
                "VISION / WASM HUD",
                &state,
                &[
                    section(
                        "APP / LINK",
                        &[
                            row("VERSION", &json.field("app_version").text(), "normal"),
                            row("ENDPOINT", &json.field("endpoint").text(), tone),
                        ],
                    ),
                    section(
                        "WORKER / FIFO",
                        &[
                            row("HTTP", &json.field("listener_state").text(), tone),
                            row("WAITING", &json.field("queue_depth").text(), tone),
                            row("ACTIVE", &active_text(json), "normal"),
                        ],
                    ),
                    section(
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
                    ),
                ],
            )
        }
    }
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
            assert_eq!(output.matches("\"label\"").count(), 8);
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
        assert!(render_layout(r#"{"ui_page":"accesses"}"#).contains("no requests yet"));
        assert_eq!(quote("a\"b\\c\nd"), "\"a\\\"b\\\\c d\"");
        assert_eq!(quote(&"á".repeat(81)).chars().count(), 82);
        assert!(quote(&"á".repeat(81)).ends_with("…\""));
    }

    #[test]
    fn queue_contains_order_state_and_wait_for_every_active_or_pending_job() {
        let output = render_layout(
            r#"{"ui_page":"queue","state":"busy","queue_depth":2,
            "active_job":{"job_id":"ABCDEF12","state":"running"},"jobs":[
            {"job_id":"ABCDEF12","state":"running","queue_order":0,"queue_wait_ms":1.5},
            {"job_id":"12345678","state":"queued","queue_order":1,"queue_wait_ms":23.4},
            {"job_id":"87654321","state":"queued","queue_order":2,"queue_wait_ms":10}] }"#,
        );
        assert!(output.contains("#0 ABCDEF12"));
        assert!(output.contains("running / 1.5 ms"));
        assert!(output.contains("#1 12345678"));
        assert!(output.contains("queued / 23.4 ms"));
        assert!(output.contains("#2 87654321"));
    }

    #[test]
    fn all_eight_accesses_are_reachable_without_duplicates_and_with_all_fields() {
        let accesses: Vec<_> = (0..8).map(|i| format!(r#"{{"job_id":"JOB{i}","input_bytes":69,"width":640,"height":480,"state":"completed","result":"waited","duration_ms":18.2,"wasm_modules":["wait.wasm"],"wasm_status":"waited"}}"#)).collect();
        for page in 0..2 {
            let output = render_layout(&format!(
                r#"{{"ui_page":"accesses","access_page":{page},"recent_accesses":[{}]}}"#,
                accesses.join(",")
            ));
            assert_eq!(output.matches("\"label\"").count(), 8);
            assert_eq!(output.matches("\"rows\"").count(), 4);
            assert!(output.contains("69 B 640x480"));
            assert!(output.contains("completed / 18.2 ms"));
            assert!(output.contains("wait.wasm / waited"));
            for i in 0..8 {
                assert_eq!(
                    output.contains(&format!("JOB{i}")),
                    if page == 0 { i >= 4 } else { i < 4 }
                );
            }
        }
    }

    #[test]
    fn network_shows_configuration_and_summary_shows_version() {
        let output = render_layout(
            r#"{"ui_page":"network","ipv4":"192.0.2.10","port":8085,"endpoint":"192.0.2.10:8085","listener_state":"ready","server_message":"HTTP active","interface":"Wi-Fi/Ethernet","ip_configuration":"automatic","port_configuration":"Info.plist"}"#,
        );
        for value in [
            "192.0.2.10:8085",
            "IPv4",
            "PORT",
            "ready",
            "HTTP active",
            "Wi-Fi/Ethernet",
            "automatic",
            "Info.plist",
        ] {
            assert!(output.contains(value));
        }
        assert_eq!(output.matches("\"label\"").count(), 8);
        assert!(render_layout(r#"{"app_version":"0.1.1 (7)"}"#).contains("0.1.1 (7)"));
    }
}
