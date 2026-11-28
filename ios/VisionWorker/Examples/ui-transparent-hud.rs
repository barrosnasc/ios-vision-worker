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

#[path = "json-support.rs"]
mod support;
use support::{quote, Json};

#[cfg(target_arch = "wasm32")]
#[no_mangle]
pub extern "C" fn render_ui(input_ptr: i32, input_len: i32) -> i64 {
    support::memory::invoke(input_ptr, input_len, render_layout)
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

fn sparkline(series: Json<'_>, field: &str, ceiling: Option<f64>) -> String {
    let values: Vec<_> = series
        .items()
        .take(30)
        .map(|point| {
            point
                .field(field)
                .0
                .parse::<f64>()
                .ok()
                .filter(|n| n.is_finite() && *n >= 0.0)
        })
        .collect();
    let scale = ceiling
        .unwrap_or_else(|| values.iter().flatten().copied().fold(0.0, f64::max))
        .max(0.001);
    let levels: Vec<_> = "▁▂▃▄▅▆▇█".chars().collect();
    if values.is_empty() {
        return String::from("·");
    }
    values
        .iter()
        .map(|value| {
            value
                .map(|n| levels[((n / scale).min(1.0) * 7.0) as usize])
                .unwrap_or('·')
        })
        .collect()
}

fn flags_text(flags: Json<'_>) -> String {
    if flags.0.is_empty() || flags.0 == "null" {
        return String::from("--");
    }
    let flags: Vec<_> = flags
        .items()
        .map(|flag| match flag.text().as_str() {
            "small_resolution" => String::from("small"),
            "large_resolution" => String::from("large"),
            "multi_frame" => String::from("multi-frame"),
            "extreme_aspect" => String::from("extreme"),
            value => String::from(value),
        })
        .collect();
    if flags.is_empty() {
        String::from("none")
    } else {
        flags.join("+")
    }
}

fn selection_text(request: Json<'_>) -> String {
    let models = request.field("models").items().map(Json::text).collect::<Vec<_>>().join("+");
    let steps = request.field("steps").items().map(Json::text).collect::<Vec<_>>().join("+");
    if steps.is_empty() {
        format!("{} / {}", request.field("mode").text(), request.field("analysis_module").text())
    } else { format!("M {models} / S {steps}") }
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
            for job in json.field("jobs").items().take(3) {
                let request = job.field("request");
                if !request.0.is_empty() && request.0 != "null" {
                    rows.push(row(
                        &format!("REQ #{} {}", job.field("queue_order").text(), selection_text(request)),
                        &format!(
                            "{} / {} B / wait {} ms",
                            request.field("content_type").text(),
                            request.field("input_bytes").text(),
                            request.field("wait_ms").text()
                        ),
                        "muted",
                    ));
                }
            }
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
                            row("ACTIVE / MODEL", &format!("{} / {}", active_text(json), json.field("active_model").text()), "normal"),
                        ],
                    ),
                    section("ORDER / ID | STATE / WAIT", &rows),
                ],
            )
        }
        "metadata" => {
            let accesses: Vec<_> = json.field("recent_accesses").items().take(8).collect();
            let page = json
                .field("access_page")
                .0
                .parse::<usize>()
                .unwrap_or(0)
                .min(accesses.len().saturating_sub(1));
            if let Some(access) = accesses.iter().rev().nth(page) {
                let request = access.field("request");
                let image = access.field("image");
                let analysis = access.field("analysis");
                let modules: Vec<_> = access
                    .field("wasm_modules")
                    .items()
                    .map(Json::text)
                    .collect();
                let job_id = access.field("job_id").text();
                let short_id: String = job_id.chars().take(8).collect();
                layout(
                    "VISION / DATA",
                    &short_id,
                    &[
                        section(
                            &format!("REQUEST / {job_id}"),
                            &[
                                row(
                                    "TYPE / BYTES",
                                    &format!(
                                        "{} / {} B",
                                        request.field("content_type").text(),
                                        access.field("input_bytes").text()
                                    ),
                                    "normal",
                                ),
                                row(
                                    &selection_text(request),
                                    &format!(
                                        "wait {} / budget {} ms",
                                        request.field("wait_ms").text(),
                                        request.field("max_budget_ms").number(1)
                                    ),
                                    "muted",
                                ),
                            ],
                        ),
                        section(
                            "IMAGE / METADATA",
                            &[
                                row(
                                    "FORMAT / FRAMES",
                                    &format!(
                                        "{} / {}",
                                        image.field("format").text(),
                                        image.field("frame_count").text()
                                    ),
                                    "normal",
                                ),
                                row(
                                    &format!(
                                        "{}x{} / O{}",
                                        access.field("width").text(),
                                        access.field("height").text(),
                                        image.field("orientation").text()
                                    ),
                                    &format!(
                                        "depth {} / alpha {}",
                                        image.field("bit_depth").text(),
                                        image.field("has_alpha").text()
                                    ),
                                    "normal",
                                ),
                            ],
                        ),
                        section(
                            "WASM / METADATA ONLY",
                            &[
                                row(
                                    "DISPLAY / RATIO",
                                    &format!(
                                        "{}x{} / {}",
                                        analysis.field("display_width").text(),
                                        analysis.field("display_height").text(),
                                        analysis.field("aspect_ratio").text()
                                    ),
                                    "normal",
                                ),
                                row(
                                    "AREA",
                                    &format!(
                                        "{} MP / {} px",
                                        analysis.field("megapixels").number(3),
                                        analysis.field("pixel_count").text()
                                    ),
                                    "normal",
                                ),
                                row("FLAGS / CORE ML", &format!("{} / {}", flags_text(analysis.field("flags")), access.field("executed_models").items().map(Json::text).collect::<Vec<_>>().join("+")), "muted"),
                            ],
                        ),
                        section(
                            "EXECUTED",
                            &[row(
                                &format!(
                                    "{} / {} ms",
                                    access.field("state").text(),
                                    access.field("duration_ms").number(1)
                                ),
                                &format!(
                                    "{} / {}",
                                    modules.join("+"),
                                    access.field("result").text()
                                ),
                                "normal",
                            )],
                        ),
                    ],
                )
            } else {
                layout(
                    "VISION / DATA",
                    "NO ACCESSES",
                    &[section(
                        "HISTORY",
                        &[row("DATA", "no requests yet", "muted")],
                    )],
                )
            }
        }
        "usage" => {
            let series = json.field("usage_series");
            let points: Vec<_> = series.items().take(30).collect();
            let peak = points
                .iter()
                .filter_map(|p| p.field("latency_ms").0.parse::<f64>().ok())
                .filter(|n| n.is_finite())
                .fold(None, |peak: Option<f64>, n| Some(peak.unwrap_or(n).max(n)));
            layout(
                "VISION / USAGE",
                "FIFO / LATENCY",
                &[
                    section(
                        "SUCCESS / NO TEST WAIT",
                        &[
                            row(
                                "AVG",
                                &format!("{} ms", json.field("avg_ms").number(1)),
                                "normal",
                            ),
                            row(
                                "SAMPLES / LAST 64",
                                &json.field("latency_samples").text(),
                                "muted",
                            ),
                            row(
                                "EMA",
                                &format!("{} ms", json.field("estimated_ms").number(1)),
                                "normal",
                            ),
                        ],
                    ),
                    section(
                        "FIFO OCCUPANCY / 0-100%",
                        &[
                            row(
                                "USE",
                                &sparkline(series, "usage_percent", Some(100.0)),
                                "accent",
                            ),
                            row(
                                "LATEST",
                                &format!(
                                    "{}%",
                                    points
                                        .last()
                                        .map(|p| p.field("usage_percent").number(1))
                                        .unwrap_or(String::from("--"))
                                ),
                                "muted",
                            ),
                        ],
                    ),
                    section(
                        "LATENCY / RELATIVE SCALE",
                        &[
                            row("MS", &sparkline(series, "latency_ms", None), "accent"),
                            row(
                                "PEAK",
                                &peak
                                    .map(|n| format!("{n:.1} ms"))
                                    .unwrap_or(String::from("--")),
                                "normal",
                            ),
                        ],
                    ),
                    section(
                        "WINDOW / NEWEST AT RIGHT",
                        &[row(
                            "30 POINTS / >=2s",
                            "· = no sample; usage includes test waits",
                            "muted",
                        )],
                    ),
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
                            row("ACTIVE / MODEL", &format!("{} / {}", active_text(json), json.field("active_model").text()), "normal"),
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
    fn graphs_keep_gaps_and_use_fixed_occupancy_scale() {
        let series = Json(
            r#"[{"usage_percent":0,"latency_ms":null},{"usage_percent":50,"latency_ms":5},{"usage_percent":100,"latency_ms":10}]"#,
        );
        assert_eq!(sparkline(series, "usage_percent", Some(100.0)), "▁▄█");
        assert_eq!(sparkline(Json("[]"), "latency_ms", None), "·");
        assert_eq!(flags_text(Json("")), "--");
        assert_eq!(sparkline(series, "latency_ms", None), "·▄█");
        let output = render_layout(r#"{"ui_page":"usage","avg_ms":12.5,"latency_samples":3}"#);
        assert!(output.contains("12.5 ms"));
        assert_eq!(output.matches("\"label\"").count(), 8);
    }

    #[test]
    fn metadata_panel_preserves_request_and_computed_data() {
        let output = render_layout(
            r#"{"ui_page":"metadata","recent_accesses":[{"job_id":"DATA0001","input_bytes":69,"width":640,"height":480,"image":{"format":"public.png","frame_count":2,"orientation":6,"has_alpha":true,"bit_depth":8},"request":{"content_type":"image/png","mode":"metadata","analysis_module":"analyze.wasm","wait_ms":5},"analysis":{"display_width":480,"display_height":640,"aspect_ratio":"3:4","pixel_count":307200,"megapixels":0.3072,"flags":["multi_frame","oriented"]},"state":"completed","result":"analyzed","duration_ms":12.3,"wasm_modules":["analyze.wasm"]}]}"#,
        );
        for value in [
            "image/png",
            "public.png",
            "3:4",
            "multi-frame+oriented",
            "analyze.wasm",
            "wait 5",
            "307200 px",
        ] {
            assert!(output.contains(value));
        }
        assert_eq!(output.matches("\"label\"").count(), 8);
        assert_eq!(output.matches("\"rows\"").count(), 4);
    }

    #[test]
    fn coreml_request_execution_and_active_slot_are_visible() {
        let output = render_layout(r#"{"ui_page":"metadata","recent_accesses":[{"job_id":"real","request":{"models":["siglip","danbooru"],"steps":["siglip","rating"]},"executed_models":["siglip","danbooru"]}]}"#);
        assert!(output.contains("M siglip+danbooru / S siglip+rating"));
        assert!(output.contains("siglip+danbooru"));
        assert_eq!(output.matches("\"label\"").count(), 8);
        let overview = render_layout(r#"{"active_model":"dino","state":"busy"}"#);
        assert!(overview.contains("dino"));
    }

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
