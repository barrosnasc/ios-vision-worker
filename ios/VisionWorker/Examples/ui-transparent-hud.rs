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
        "{{\"hud_version\":2,\"typography\":{{\"title\":{{\"text_style\":\"large_title\",\"design\":\"monospaced\",\"weight\":\"light\",\"tracking\":0}},\"page_title\":{{\"text_style\":\"caption\",\"design\":\"default\",\"weight\":\"regular\",\"tracking\":3}}}},\"title\":{},\"subtitle\":{},\"show_cancel_button\":true,\"sections\":[{}]}}",
        quote(title),
        quote(subtitle),
        sections.join(",")
    )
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
                .map(|n| levels[if n == 0.0 { 0 } else { (((n / scale).min(1.0) * 7.0) as usize).max(1) }])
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

fn compact_time(value: Json<'_>) -> String {
    match value.0.parse::<f64>() {
        Ok(n) if n.is_finite() && n >= 1000.0 => format!("{:.2} s", n / 1000.0),
        Ok(n) if n.is_finite() && n >= 0.0 => format!("{n:.1} ms"),
        _ => String::from("--"),
    }
}
fn compact_bytes(value: Json<'_>) -> String {
    match value.0.parse::<f64>() {
        Ok(n) if n >= 1048576.0 => format!("{:.1} MiB", n / 1048576.0),
        Ok(n) if n >= 0.0 => format!("{:.0} KiB", n / 1024.0),
        _ => String::from("--"),
    }
}
fn joined(value: Json<'_>) -> String {
    let values: Vec<_> = value.items().map(Json::text).collect();
    if values.is_empty() { String::from("--") } else { values.join("+") }
}
fn profile(access: Json<'_>) -> String {
    let explicit = access.field("profile").text();
    if explicit != "--" && !explicit.is_empty() { return explicit; }
    let steps = joined(access.field("request").field("steps"));
    if steps == "--" { String::from("metadata") } else { steps }
}
fn state_text(value: Json<'_>) -> String {
    String::from(match value.text().as_str() {
        "completed" => "concluído", "failed" => "falhou", "cancelled" => "cancelado",
        "cancelling" => "cancelando", "queued" => "aguardando", "running" => "executando",
        _ => "--",
    })
}
fn cache_text(access: Json<'_>) -> String {
    let values: Vec<_> = access.field("cache_events").items().map(|event| {
        let disposition = match event.field("disposition").text().as_str() {
            "reused" => "reutilizado", "switched" => "trocado", "loaded" => "carregado", _ => "--"
        };
        format!("{}: {disposition}", event.field("model").text())
    }).collect();
    if values.is_empty() { String::from("--") } else { values.join(" · ") }
}
fn render_layout(input: &str) -> String {
    let json = Json(input);
    let latest = json.field("latest_access");
    let accesses: Vec<_> = json.field("recent_accesses").items().take(8).collect();
    let latest = if latest.0.is_empty() || latest.0 == "null" { accesses.last().copied().unwrap_or(Json("")) } else { latest };
    let page = json.field("access_page").0.parse::<usize>().unwrap_or(0);
    let tone = if latest.field("state").text() == "failed" { "warning" } else { "accent" };
    match json.field("ui_page").text().as_str() {
        "queue" => {
            let mut groups = Vec::new();
            for job in json.field("jobs").items().take(3) {
                groups.push(section(&format!("#{} · {}", job.field("queue_order").text(), job.field("job_id").text()), &[
                    row(&profile(job), &state_text(job.field("state")), "normal"),
                    row("Espera na fila", &compact_time(job.field("queue_wait_ms")), "muted"),
                ]));
            }
            if groups.is_empty() { groups.push(section("Fila", &[row("Jobs", "nenhum aguardando", "muted")])); }
            layout("Fila", "", &groups)
        }
        "accesses" => {
            let page = page.min(accesses.len().saturating_sub(1) / 4);
            let mut groups = Vec::new();
            for access in accesses.iter().rev().skip(page * 4).take(4) {
                let failed = access.field("state").text() == "failed";
                let id: String = access.field("job_id").text().chars().take(8).collect();
                groups.push(section(&profile(*access), &[
                    row(&state_text(access.field("state")), &compact_time(access.field("duration_ms")), if failed { "warning" } else { "accent" }),
                    row(&format!("{} × {} · {}", access.field("width").text(), access.field("height").text(), compact_bytes(access.field("input_bytes"))),
                        &if failed { access.field("result").text() } else { id }, "muted"),
                ]));
            }
            if groups.is_empty() { groups.push(section("Histórico", &[row("Acessos", "nenhuma requisição", "muted")])); }
            layout("Acessos", "", &groups)
        }
        "metadata" => {
            let page = page.min(accesses.len().saturating_sub(1));
            if let Some(access) = accesses.iter().rev().nth(page) {
                let request = access.field("request");
                layout("Dados", "", &[
                    section(&format!("Pedido / {}", profile(*access)), &[
                        row("Job", &access.field("job_id").text(), "muted"),
                        row("Resultado", &format!("{} · {}", state_text(access.field("state")), access.field("result").text()), if access.field("state").text() == "failed" { "warning" } else { "normal" }),
                    ]),
                    section("Execução", &[
                        row("Tentados", &joined(access.field("executed_models")), "normal"),
                        row("Cache", &cache_text(*access), "normal"),
                    ]),
                    section("Tempos medidos", &[
                        row("Total / fila", &format!("{} / {}", compact_time(access.field("duration_ms")), compact_time(access.field("queue_wait_ms"))), "accent"),
                        row("Preparo / carga / infer.", &format!("{} / {} / {}", compact_time(access.field("decode_ms")), compact_time(access.field("load_ms")), compact_time(access.field("infer_ms"))), "normal"),
                    ]),
                    section("Imagem / análise", &[
                        row(&format!("{} · {}", access.field("image").field("format").text(), compact_bytes(access.field("input_bytes"))),
                            &format!("{} × {}", access.field("width").text(), access.field("height").text()), "normal"),
                        if access.field("thumbnail_bytes").0.parse::<u64>().is_ok() {
                            row("Thumbnail JXL", &format!("{} · {}", compact_bytes(access.field("thumbnail_bytes")), compact_time(access.field("thumbnail_ms"))), "muted")
                        } else {
                            row(&flags_text(access.field("analysis").field("flags")),
                                &format!("{} · {}", joined(access.field("wasm_modules")), request.field("content_type").text()), "muted")
                        },
                    ]),
                ])
            } else { layout("Dados", "", &[section("Histórico", &[row("Acessos", "nenhuma requisição", "muted")])]) }
        }
        "usage" => {
            let series = json.field("usage_series");
            let points: Vec<_> = series.items().take(30).collect();
            let values: Vec<_> = points.iter().filter_map(|p| p.field("latency_ms").0.parse::<f64>().ok()).filter(|n| n.is_finite() && *n >= 0.0).collect();
            let range = if values.is_empty() { String::from("sem conclusões") } else {
                format!("{} – {}", compact_time(Json(&format!("{}", values.iter().copied().fold(f64::INFINITY, f64::min)))), compact_time(Json(&format!("{}", values.iter().copied().fold(0.0, f64::max)))))
            };
            let window = match (points.first(), points.last()) {
                (Some(first), Some(last)) => {
                    let start = first.field("interval_start_s").0.parse::<f64>().ok().or_else(|| first.field("elapsed_s").0.parse::<f64>().ok());
                    let end = last.field("elapsed_s").0.parse::<f64>().ok();
                    match (start, end) { (Some(start), Some(end)) => format!("{:.0} s · {} intervalos", (end-start).max(0.0), points.len()), _ => String::from("--") }
                }, _ => String::from("sem amostras"),
            };
            layout("Uso", "", &[
                section("Latência total / inclui fila", &[
                    row(&format!("Último · {} · {}", profile(latest), state_text(latest.field("state"))), &compact_time(latest.field("duration_ms")), "normal"),
                    row(&format!("Média geral · {} amostras", json.field("latency_samples").text()), &compact_time(json.field("avg_ms")), "normal"),
                ]),
                section(&format!("Estimativa / {}", json.field("estimate_profile").text()), &[row(&format!("EMA · {}", json.field("confidence").text()), &compact_time(json.field("estimated_ms")), "normal")]),
                section("Tempo ocupado / 0–100%", &[
                    row("Ocupação", &sparkline(series, "usage_percent", Some(100.0)), "accent"),
                    row("Último intervalo", &format!("{}%", points.last().map(|p| p.field("usage_percent").number(1)).unwrap_or(String::from("--"))), "muted"),
                ]),
                section("Latência / escala automática", &[
                    row("Latência", &sparkline(series, "latency_ms", None), "accent"),
                    row("Mín / máx", &range, "normal"),
                    row(&format!("Janela · {window}"), "· sem conclusão; teste ocupa FIFO", "muted"),
                ]),
            ])
        }
        "network" => layout("Rede", "", &[
            section("Conexão", &[row("Endpoint", &json.field("endpoint").text(), "accent"), row("Servidor", &json.field("server_message").text(), "normal")]),
            section("Apresentação", &[
                row("App", &json.field("app_version").text(), "normal"),
                row("HUD / origem", &json.field("hud_source").text(), "normal"),
                row("SHA-256", &json.field("hud_hash").text().chars().take(16).collect::<String>(), "muted"),
                row("Estado HUD", "Wasm HUD 2 / ativo", "normal"),
            ]),
            section("Configuração", &[row("IP / porta", "automático / Info.plist", "muted"), row("Interface", &json.field("interface").text(), "muted")]),
        ]),
        _ => {
            let ok = json.field("completed_jobs").0.parse::<u64>().unwrap_or(0);
            let fail = json.field("failed_jobs").0.parse::<u64>().unwrap_or(0);
            let total = ok.saturating_add(fail);
            let success = if total == 0 { String::from("-- / 0 finalizados") } else { format!("{:.0}% · {ok}/{total} finalizados", ok as f64 / total as f64 * 100.0) };
            layout("Resumo", "", &[
                section("Último resultado", &[
                    row(&profile(latest), &format!("{} · {}", state_text(latest.field("state")), compact_time(latest.field("duration_ms"))), tone),
                    row("Cache", &cache_text(latest), "muted"),
                ]),
                section("Recursos", &[
                    row("Térmico", &json.field("thermal_state").text(), if json.field("thermal_state").text() == "nominal" { "normal" } else { "warning" }),
                    row("Disponível ao processo", &format!("{} MiB", json.field("available_memory_mb").number(0)), "normal"),
                ]),
                section("Sessão / admitidos", &[
                    row("Sucesso", &success, "normal"),
                    row("Falhas / cancelados", &format!("{} / {}", json.field("failed_jobs").text(), json.field("cancelled_jobs").text()), "normal"),
                    row("Recusas / JXL gerados", &format!("{} / {}", json.field("rejected_jobs").text(), json.field("thumbnails_generated").0.parse::<u64>().unwrap_or(0)), "muted"),
                ]),
                section(&format!("Estimativa / {}", json.field("estimate_profile").text()), &[row(&json.field("confidence").text(), &compact_time(json.field("estimated_ms")), "normal")]),
            ])
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn occupancy_distinguishes_idle_low_activity_and_missing() {
        let series = Json(r#"[{"usage_percent":0},{"usage_percent":0.1},{"usage_percent":50},{"usage_percent":100},{}]"#);
        assert_eq!(sparkline(series, "usage_percent", Some(100.0)), "▁▂▄█·");
        assert_eq!(sparkline(Json("[]"), "latency_ms", None), "·");
    }
    #[test]
    fn metrics_keep_unknown_distinct_from_zero_and_use_units() {
        assert_eq!(compact_time(Json("null")), "--");
        assert_eq!(compact_time(Json("0")), "0.0 ms");
        assert_eq!(compact_time(Json("1500")), "1.50 s");
        assert_eq!(compact_bytes(Json("4194304")), "4.0 MiB");
    }
    #[test]
    fn all_panels_are_versioned_and_bounded_with_empty_and_dense_inputs() {
        let access = r#"{"job_id":"01234567-89AB-CDEF-0123-456789ABCDEF","profile":"siglip+dino+ccip+rating+tags","state":"failed","result":"model_missing","width":4000,"height":3000,"input_bytes":4194304,"duration_ms":1234,"cache_events":[{"model":"ccip","disposition":"reused"}]}"#;
        let history = alloc::vec![access;8].join(",");
        for page in ["overview","queue","accesses","metadata","usage","network"] {
            for input in [format!(r#"{{"ui_page":"{page}"}}"#), format!(r#"{{"ui_page":"{page}","access_page":99,"recent_accesses":[{history}]}}"#)] {
                let result=render_layout(&input);
                assert!(result.contains("\"hud_version\":2"));
                assert!(result.matches("\"label\"").count()<=8);
                assert!(result.matches("\"rows\"").count()<=4);
            }
        }
    }
    #[test]
    fn access_history_uses_profile_short_id_status_and_compact_size() {
        let item=r#"{"job_id":"01234567-89AB-CDEF-0123-456789ABCDEF","profile":"ccip","state":"completed","input_bytes":4194304,"width":4000,"height":3000,"duration_ms":1250}"#;
        let output=render_layout(&format!(r#"{{"ui_page":"accesses","recent_accesses":[{item}]}}"#));
        for text in ["ccip","01234567","concluído","4.0 MiB","1.25 s"] { assert!(output.contains(text)); }
        assert!(!output.contains("89AB-CDEF"));
    }
    #[test]
    fn details_retain_full_id_actual_models_cache_and_stage_times() {
        let out=render_layout(r#"{"ui_page":"metadata","recent_accesses":[{"job_id":"01234567-89AB-CDEF-0123-456789ABCDEF","profile":"ccip","executed_models":["ccip"],"cache_events":[{"model":"ccip","disposition":"reused"}],"queue_wait_ms":5,"load_ms":1,"infer_ms":22,"decode_ms":4,"duration_ms":32,"state":"completed"}]}"#);
        for text in ["01234567-89AB-CDEF-0123-456789ABCDEF","ccip: reutilizado","5.0 ms","22.0 ms","4.0 ms"] { assert!(out.contains(text)); }
        assert_eq!(out.matches("\"label\"").count(),8);
    }
    #[test]
    fn success_denominator_excludes_cancelled_and_rejected() {
        let out=render_layout(r#"{"completed_jobs":3,"failed_jobs":1,"cancelled_jobs":20,"rejected_jobs":40,"latest_access":{"profile":"ccip","state":"failed","result":"model_missing","duration_ms":5}}"#);
        assert!(out.contains("75% · 3/4 finalizados"));
        assert!(out.contains("1 / 20"));assert!(out.contains("40"));
    }
    #[test]
    fn thumbnails_have_separate_counts_and_times_without_slot_events() {
        let overview = render_layout(r#"{"thumbnails_generated":7,"rejected_jobs":2,"latest_access":{"profile":"thumbnail","cache_events":[]}}"#);
        assert!(overview.contains("Recusas / JXL gerados"));
        assert!(overview.contains("2 / 7"));
        assert!(overview.contains("Cache"));
        let details = render_layout(r#"{"ui_page":"metadata","recent_accesses":[{"profile":"dino+thumbnail","executed_models":["dino"],"cache_events":[{"model":"dino","disposition":"reused"}],"thumbnail_ms":9,"thumbnail_bytes":18420}]}"#);
        assert!(details.contains("Thumbnail JXL"));
        assert!(details.contains("9.0 ms"));
        assert!(details.contains("dino: reutilizado"));
        assert_eq!(details.matches("\"label\"").count(), 8);
    }
    #[test]
    fn graph_labels_have_real_window_profile_range_and_gaps() {
        let out=render_layout(r#"{"ui_page":"usage","estimate_profile":"ccip / faixa 2","usage_series":[{"interval_start_s":0,"elapsed_s":2,"usage_percent":0,"latency_ms":null},{"interval_start_s":2,"elapsed_s":12,"usage_percent":1,"latency_ms":120}]}"#);
        for text in ["ccip / faixa 2","12 s · 2 intervalos","120.0 ms – 120.0 ms","·█","▁▂","Tempo ocupado"] { assert!(out.contains(text),"{text}"); }
    }
    #[test]
    fn network_identifies_app_source_and_hash() {
        let out=render_layout(r#"{"ui_page":"network","app_version":"0.3.0 (10)","hud_source":"Documents/ui.wasm","hud_hash":"0123456789abcdef9999"}"#);
        for text in ["0.3.0 (10)","Documents/ui.wasm","0123456789abcdef","Wasm HUD 2"] { assert!(out.contains(text)); }
    }
    #[test]
    fn wasm_declares_classic_title_typography_on_all_pages() {
        for page in ["overview", "queue", "accesses", "metadata", "usage", "network"] {
            let out = render_layout(&format!(r#"{{"ui_page":"{page}"}}"#));
            let typography = Json(&out).field("typography");
            assert_eq!(typography.field("title").field("text_style").text(), "large_title");
            assert_eq!(typography.field("title").field("design").text(), "monospaced");
            assert_eq!(typography.field("title").field("weight").text(), "light");
            assert_eq!(typography.field("page_title").field("tracking").text(), "3");
        }
    }
    #[test]
    fn text_is_bounded_escaped_and_unicode_safe() {
        assert_eq!(quote("a\"b\\c\nd"), "\"a\\\"b\\\\c d\"");
        assert_eq!(quote(&"á".repeat(81)).chars().count(),82);
        assert!(quote(&"á".repeat(81)).ends_with("…\""));
    }
}
