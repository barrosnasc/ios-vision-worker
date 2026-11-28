#![no_std]

extern crate alloc;

use alloc::format;
use core::{alloc::{GlobalAlloc, Layout}, ptr, slice, sync::atomic::{AtomicUsize, Ordering}};

struct Bump;
static NEXT: AtomicUsize = AtomicUsize::new(0);

unsafe impl GlobalAlloc for Bump {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        let base = ptr::addr_of!(__heap_base) as usize;
        let align = layout.align();
        let mut current = NEXT.load(Ordering::Relaxed);
        loop {
            let address = (base + current + align - 1) & !(align - 1);
            let next = address.saturating_add(layout.size()).saturating_sub(base);
            match NEXT.compare_exchange_weak(current, next, Ordering::SeqCst, Ordering::Relaxed) {
                Ok(_) => return address as *mut u8,
                Err(observed) => current = observed,
            }
        }
    }

    unsafe fn dealloc(&self, _pointer: *mut u8, _layout: Layout) {}
}

#[global_allocator]
static ALLOCATOR: Bump = Bump;

extern "C" {
    static __heap_base: u8;
}

#[panic_handler]
fn panic(_info: &core::panic::PanicInfo) -> ! { loop {} }

fn field<'a>(json: &'a str, name: &str) -> &'a str {
    let key = format!("\"{name}\"");
    let Some(start) = json.find(&key).map(|index| index + key.len()) else { return "—" };
    let Some(value_start) = json[start..].find(':').map(|index| start + index + 1) else { return "—" };
    let tail = json[value_start..].trim_start();
    if let Some(quoted) = tail.strip_prefix('"') {
        quoted.split('"').next().unwrap_or("—")
    } else {
        tail.split([',', '}']).next().unwrap_or("—").trim()
    }
}

/// Host ABI: alloc(size) -> pointer; render_ui(input_ptr, input_len) ->
/// (output_ptr << 32) | output_len. Both buffers contain UTF-8 JSON.
#[no_mangle]
pub extern "C" fn alloc(size: i32) -> i32 {
    if size <= 0 { return 0; }
    let layout = Layout::from_size_align(size as usize, 8).unwrap();
    unsafe { ALLOCATOR.alloc(layout) as i32 }
}

#[no_mangle]
pub extern "C" fn render_ui(input_ptr: i32, input_len: i32) -> i64 {
    if input_ptr < 0 || input_len < 0 { return 0; }
    let bytes = unsafe { slice::from_raw_parts(input_ptr as *const u8, input_len as usize) };
    let json = core::str::from_utf8(bytes).unwrap_or("{}");
    let state = field(json, "state");
    let endpoint = field(json, "endpoint");
    let queue = field(json, "queue_depth");
    let memory = field(json, "available_memory_mb");
    let completed = field(json, "completed_jobs");
    let failed = field(json, "failed_jobs");
    let output = format!(
        "{{\"title\":\"VISION / TELEMETRY\",\"subtitle\":\"{state}\",\
         \"show_cancel_button\":true,\"sections\":[\
         {{\"title\":\"STATUS\",\"rows\":[\
         {{\"label\":\"QUEUE\",\"value\":\"{queue}\",\"tone\":\"accent\"}},\
         {{\"label\":\"MEMORY MiB\",\"value\":\"{memory}\",\"tone\":\"normal\"}}]}},\
         {{\"title\":\"NETWORK\",\"rows\":[\
         {{\"label\":\"IP / PORT\",\"value\":\"{endpoint}\",\"tone\":\"accent\"}}]}},\
         {{\"title\":\"ACCESS / WASM\",\"rows\":[\
         {{\"label\":\"OK / FAIL\",\"value\":\"{completed} / {failed}\",\"tone\":\"muted\"}}]}}]}}"
    );
    let pointer = output.as_ptr() as u32 as u64;
    let length = output.len() as u32 as u64;
    core::mem::forget(output);
    ((pointer << 32) | length) as i64
}
