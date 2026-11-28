#![allow(dead_code)]
use alloc::{format, string::String};

#[cfg(target_arch = "wasm32")]
pub mod memory {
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
    pub fn invoke(
        input_ptr: i32,
        input_len: i32,
        render: fn(&str) -> alloc::string::String,
    ) -> i64 {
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
        let output = render(json);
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
pub struct Json<'a>(pub &'a str);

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
    pub fn field(self, name: &str) -> Self {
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

    pub fn items(self) -> impl Iterator<Item = Self> {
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

    pub fn text(self) -> String {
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

    pub fn number(self, decimals: usize) -> String {
        match self.0.trim().parse::<f64>() {
            Ok(n) if n.is_finite() && n >= 0.0 => format!("{n:.decimals$}"),
            _ => String::from("--"),
        }
    }
}

// Bound display text by Unicode scalars, then escape JSON (including control chars).
// A shortened value is visibly marked; unknown/null values never look like real zeros.
pub fn quote(text: &str) -> String {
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
