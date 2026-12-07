use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock, RwLock};
use std::time::{Duration, Instant};

use axum::body::Bytes;
use axum::extract::{DefaultBodyLimit, Multipart, Query, State};
use axum::http::{HeaderMap, StatusCode};
use axum::routing::{get, post};
use axum::{Json, Router};
use ponder_core::{
    CleanupMode, HealthResponse, PieceTranscript, SAMPLE_RATE, SERVICE_ID, TimingsMs,
    TranscribeResponse, VocabConfig, VocabNormalizer, apply_post_processing, decode_pcm16_le,
    decode_wav_f32, is_effectively_silent, transcribe_in_pieces,
};
use scriptrs::{LongFormTranscriptionPipeline, ModelBundle, ParakeetDeployment};
use serde::{Deserialize, Serialize};
use tokio::sync::OnceCell;

const MODEL_NAME: &str = "parakeet-tdt-0.6b-v3";
/// Idle timeout used when systemd starts the server and PONDER_IDLE_MINUTES is unset.
const DEFAULT_IDLE_MINUTES: u64 = 15;

struct AppState {
    /// Loaded on first use. Unloading happens by exiting the process, so it is never cleared.
    pipeline: OnceCell<Mutex<LongFormTranscriptionPipeline>>,
    load_s: OnceLock<f64>,
    vocab_path: PathBuf,
    vocab: RwLock<(VocabConfig, VocabNormalizer)>,
    host: String,
    idle: IdleTimer,
}

/// Tracks the last dictation activity so the server can exit after `minutes` without any.
struct IdleTimer {
    minutes: u64,
    // tokio's Instant is std's Instant at runtime, but follows the paused clock in tests.
    started: tokio::time::Instant,
    last_activity_ms: AtomicU64,
}

impl IdleTimer {
    fn new(minutes: u64) -> Self {
        Self {
            minutes,
            started: tokio::time::Instant::now(),
            last_activity_ms: AtomicU64::new(0),
        }
    }

    fn touch(&self) {
        let now = self.started.elapsed().as_millis() as u64;
        self.last_activity_ms.fetch_max(now, Ordering::Relaxed);
    }

    /// Time left before the server should exit, or None if idle exit is off.
    fn remaining(&self) -> Option<Duration> {
        if self.minutes == 0 {
            return None;
        }
        let limit = Duration::from_secs(self.minutes * 60);
        let last = Duration::from_millis(self.last_activity_ms.load(Ordering::Relaxed));
        let idle_for = self.started.elapsed().saturating_sub(last);
        Some(limit.saturating_sub(idle_for))
    }

    /// Resolves once nothing has touched the timer for `minutes`. Never resolves when off.
    async fn expired(&self) {
        loop {
            match self.remaining() {
                None => std::future::pending::<()>().await,
                Some(left) if left.is_zero() => return,
                Some(left) => tokio::time::sleep(left).await,
            }
        }
    }
}

/// Parses PONDER_IDLE_MINUTES. Idle exit needs systemd socket activation to bring the
/// server back, so without it the timeout is forced off and a warning is returned.
fn idle_minutes_setting(raw: Option<&str>, socket_activated: bool) -> (u64, Option<String>) {
    let requested = match raw.map(str::trim).filter(|v| !v.is_empty()) {
        None => {
            if socket_activated {
                DEFAULT_IDLE_MINUTES
            } else {
                0
            }
        }
        Some(v) => match v.parse::<u64>() {
            Ok(m) => m,
            Err(_) => {
                return (
                    0,
                    Some(format!(
                        "PONDER_IDLE_MINUTES='{v}' is not a whole number; keeping the model loaded"
                    )),
                );
            }
        },
    };
    if requested > 0 && !socket_activated {
        return (
            0,
            Some(format!(
                "PONDER_IDLE_MINUTES={requested} ignored: idle exit needs systemd socket activation \
                 (deploy/ponder-server.socket) to restart the server; keeping the model loaded"
            )),
        );
    }
    (requested, None)
}

/// Number of sockets systemd passed us, per the sd_listen_fds protocol.
fn systemd_fd_count(listen_pid: Option<&str>, listen_fds: Option<&str>, my_pid: u32) -> usize {
    let pid_matches = listen_pid
        .and_then(|p| p.trim().parse::<u32>().ok())
        .is_some_and(|p| p == my_pid);
    if !pid_matches {
        return 0;
    }
    listen_fds
        .and_then(|n| n.trim().parse::<usize>().ok())
        .unwrap_or(0)
}

/// Takes the listening socket systemd opened for us (fd 3), if any.
fn systemd_listener() -> Option<std::net::TcpListener> {
    use std::os::fd::FromRawFd;
    const SD_LISTEN_FDS_START: i32 = 3;
    let count = systemd_fd_count(
        std::env::var("LISTEN_PID").ok().as_deref(),
        std::env::var("LISTEN_FDS").ok().as_deref(),
        std::process::id(),
    );
    if count == 0 {
        return None;
    }
    // SAFETY: systemd guarantees fd 3 is an open listening socket owned by this process
    // when LISTEN_PID matches our pid and LISTEN_FDS >= 1. It was open before the process
    // started, so nothing else here can have been handed fd 3, and this is its only owner.
    let listener = unsafe { std::net::TcpListener::from_raw_fd(SD_LISTEN_FDS_START) };
    listener
        .set_nonblocking(true)
        .expect("failed to make systemd socket non-blocking");
    Some(listener)
}

fn load_pipeline() -> Result<LongFormTranscriptionPipeline, String> {
    let bundle = ModelBundle::from_pretrained_native(ParakeetDeployment::v3())
        .map_err(|e| format!("failed to resolve Parakeet v3 CUDA weights: {e}"))?;
    let pipeline = LongFormTranscriptionPipeline::from_bundle(bundle)
        .map_err(|e| format!("failed to initialize CUDA pipeline: {e}"))?;
    // Warm up CUDA kernels with 0.5s of silence so the first real dictation is fast.
    let warmup = vec![0.0f32; (SAMPLE_RATE / 2) as usize];
    let _ = pipeline.run(&warmup);
    Ok(pipeline)
}

/// Loads the model if needed and waits for it. The load runs in its own task, so a client
/// that disconnects mid-load can't cancel it and cause a second load.
async fn ensure_loaded(state: &Arc<AppState>) -> Result<(), String> {
    if state.pipeline.initialized() {
        return Ok(());
    }
    let st = state.clone();
    tokio::spawn(async move {
        st.pipeline
            .get_or_try_init(|| async {
                let t0 = Instant::now();
                eprintln!("Loading scriptrs CUDA {MODEL_NAME}...");
                let pipeline = tokio::task::spawn_blocking(load_pipeline)
                    .await
                    .map_err(|e| e.to_string())??;
                let load_s = (t0.elapsed().as_secs_f64() * 100.0).round() / 100.0;
                let _ = st.load_s.set(load_s);
                eprintln!("Ready in {load_s}s");
                Ok::<_, String>(Mutex::new(pipeline))
            })
            .await
            .map(|_| ())
    })
    .await
    .map_err(|e| e.to_string())?
    .inspect_err(|e| eprintln!("Model load failed: {e}"))
}

#[derive(Deserialize, Default)]
struct TranscribeQuery {
    #[serde(default)]
    raw: bool,
    #[serde(default)]
    cleanup: CleanupMode,
}

fn default_vocab_path() -> PathBuf {
    if let Ok(p) = std::env::var("PONDER_VOCAB_PATH") {
        return PathBuf::from(p);
    }
    let home = std::env::var("HOME").unwrap_or_else(|_| ".".to_string());
    PathBuf::from(home).join(".config/ponder/vocab.json")
}

fn hostname() -> String {
    std::fs::read_to_string("/etc/hostname")
        .map(|s| s.trim().to_string())
        .unwrap_or_else(|_| "unknown".to_string())
}

async fn health(State(state): State<Arc<AppState>>) -> Json<HealthResponse> {
    let (words, aliases) = {
        let guard = state.vocab.read().unwrap();
        (guard.0.words.len(), guard.0.aliases.len())
    };
    Json(HealthResponse {
        ok: true,
        service: SERVICE_ID.to_string(),
        version: env!("CARGO_PKG_VERSION").to_string(),
        host: state.host.clone(),
        engine: "scriptrs-cuda".to_string(),
        model: MODEL_NAME.to_string(),
        vocab_words: words,
        vocab_aliases: aliases,
        load_s: state.load_s.get().copied().unwrap_or(0.0),
        model_loaded: state.pipeline.initialized(),
        idle_minutes: state.idle.minutes,
    })
}

#[derive(Serialize)]
struct WarmResponse {
    ok: bool,
    model_loaded: bool,
}

/// Sent by the Mac when the hotkey goes down. Resets the idle timer and starts loading the
/// model in the background if it isn't loaded, so it is ready by the time the user stops talking.
async fn warm(State(state): State<Arc<AppState>>) -> Json<WarmResponse> {
    state.idle.touch();
    let model_loaded = state.pipeline.initialized();
    if !model_loaded {
        let st = state.clone();
        tokio::spawn(async move {
            let _ = ensure_loaded(&st).await;
        });
    }
    Json(WarmResponse {
        ok: true,
        model_loaded,
    })
}

async fn get_vocab(State(state): State<Arc<AppState>>) -> Json<VocabConfig> {
    let cfg = state.vocab.read().unwrap().0.clone();
    Json(cfg)
}

async fn put_vocab(
    State(state): State<Arc<AppState>>,
    Json(cfg): Json<VocabConfig>,
) -> Result<Json<VocabConfig>, (StatusCode, String)> {
    cfg.save_atomic(&state.vocab_path)
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    let norm = VocabNormalizer::from_config(&cfg);
    {
        let mut guard = state.vocab.write().unwrap();
        *guard = (cfg.clone(), norm);
    }
    Ok(Json(cfg))
}

async fn run_inference(
    state: Arc<AppState>,
    samples: Vec<f32>,
    t_start: Instant,
    t_decode: Instant,
    raw_only: bool,
    cleanup: CleanupMode,
) -> Result<Json<TranscribeResponse>, (StatusCode, String)> {
    let audio_duration_ms = ((samples.len() as f64 / SAMPLE_RATE as f64) * 1000.0).round() as u64;
    let ms = |a: Instant, b: Instant| ((b - a).as_secs_f64() * 100_000.0).round() / 100.0;

    if is_effectively_silent(&samples) {
        let now = Instant::now();
        return Ok(Json(TranscribeResponse {
            text: String::new(),
            raw_text: String::new(),
            model: MODEL_NAME.to_string(),
            audio_duration_ms,
            skipped_silence: true,
            timings_ms: TimingsMs {
                decode_ms: ms(t_start, t_decode),
                infer_ms: 0.0,
                post_ms: 0.0,
                server_total_ms: ms(t_start, now),
            },
        }));
    }

    ensure_loaded(&state)
        .await
        .map_err(|e| (StatusCode::SERVICE_UNAVAILABLE, e))?;
    let state_bg = state.clone();
    let raw_text = tokio::task::spawn_blocking(move || {
        let pipe = state_bg
            .pipeline
            .get()
            .expect("pipeline loaded by ensure_loaded")
            .lock()
            .unwrap();
        // Each piece runs as one model window; see ponder_core::split_at_pauses.
        let max_piece = pipe.config().single_window_samples();
        transcribe_in_pieces(&samples, max_piece, |piece| {
            pipe.run(piece).map(|r| PieceTranscript {
                last_word_end_s: r.tokens.last().map(|t| t.end),
                text: r.text,
            })
        })
    })
    .await
    .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
    .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    let t_infer = Instant::now();
    state.idle.touch();

    let text = if raw_only {
        raw_text.clone()
    } else {
        let guard = state.vocab.read().unwrap();
        apply_post_processing(&raw_text, cleanup, &guard.1)
    };
    let t_post = Instant::now();

    Ok(Json(TranscribeResponse {
        text,
        raw_text,
        model: MODEL_NAME.to_string(),
        audio_duration_ms,
        skipped_silence: false,
        timings_ms: TimingsMs {
            decode_ms: ms(t_start, t_decode),
            infer_ms: ms(t_decode, t_infer),
            post_ms: ms(t_infer, t_post),
            server_total_ms: ms(t_start, t_post),
        },
    }))
}

/// Fast binary endpoint: accepts raw 16kHz mono PCM16 (application/octet-stream)
/// or WAV (audio/wav / RIFF header).
async fn transcribe_binary(
    State(state): State<Arc<AppState>>,
    Query(query): Query<TranscribeQuery>,
    headers: HeaderMap,
    body: Bytes,
) -> Result<Json<TranscribeResponse>, (StatusCode, String)> {
    let t_start = Instant::now();
    state.idle.touch();
    let ct = headers
        .get(axum::http::header::CONTENT_TYPE)
        .and_then(|v| v.to_str().ok())
        .unwrap_or("")
        .to_ascii_lowercase();

    let is_wav = ct.contains("wav") || body.starts_with(b"RIFF");
    let samples = if is_wav {
        let (s, sr) = decode_wav_f32(&body).map_err(|e| (StatusCode::BAD_REQUEST, e))?;
        if sr != SAMPLE_RATE {
            return Err((
                StatusCode::BAD_REQUEST,
                format!("Expected {SAMPLE_RATE} Hz WAV, got {sr} Hz"),
            ));
        }
        s
    } else {
        decode_pcm16_le(&body)
    };
    let t_decode = Instant::now();

    run_inference(state, samples, t_start, t_decode, query.raw, query.cleanup).await
}

/// OpenAI-style multipart endpoint for curl / tooling compatibility.
async fn transcribe_multipart(
    State(state): State<Arc<AppState>>,
    Query(query): Query<TranscribeQuery>,
    mut multipart: Multipart,
) -> Result<Json<TranscribeResponse>, (StatusCode, String)> {
    let t_start = Instant::now();
    state.idle.touch();
    let mut file_bytes: Option<Vec<u8>> = None;
    let mut cleanup = query.cleanup;

    while let Some(field) = multipart
        .next_field()
        .await
        .map_err(|e| (StatusCode::BAD_REQUEST, e.to_string()))?
    {
        match field.name() {
            Some("file") => {
                let data = field
                    .bytes()
                    .await
                    .map_err(|e| (StatusCode::BAD_REQUEST, e.to_string()))?;
                file_bytes = Some(data.to_vec());
            }
            Some("cleanup") => {
                let val = field
                    .text()
                    .await
                    .map_err(|e| (StatusCode::BAD_REQUEST, e.to_string()))?;
                cleanup = match val.trim().to_ascii_lowercase().as_str() {
                    "off" => CleanupMode::Off,
                    "fast" => CleanupMode::Fast,
                    other => {
                        return Err((
                            StatusCode::BAD_REQUEST,
                            format!("Unknown cleanup mode '{other}' (expected off or fast)"),
                        ));
                    }
                };
            }
            _ => {}
        }
    }

    let bytes = file_bytes.ok_or((StatusCode::BAD_REQUEST, "missing file field".to_string()))?;
    let samples = if bytes.starts_with(b"RIFF") {
        let (s, sr) = decode_wav_f32(&bytes).map_err(|e| (StatusCode::BAD_REQUEST, e))?;
        if sr != SAMPLE_RATE {
            return Err((
                StatusCode::BAD_REQUEST,
                format!("Expected {SAMPLE_RATE} Hz WAV, got {sr} Hz"),
            ));
        }
        s
    } else {
        decode_pcm16_le(&bytes)
    };
    let t_decode = Instant::now();

    run_inference(state, samples, t_start, t_decode, query.raw, cleanup).await
}

#[tokio::main]
async fn main() {
    let systemd = systemd_listener();
    let socket_activated = systemd.is_some();
    let (idle_minutes, idle_warning) = idle_minutes_setting(
        std::env::var("PONDER_IDLE_MINUTES").ok().as_deref(),
        socket_activated,
    );
    if let Some(w) = idle_warning {
        eprintln!("Warning: {w}");
    }
    let vocab_path = default_vocab_path();

    let cfg = VocabConfig::load(&vocab_path);
    let norm = VocabNormalizer::from_config(&cfg);
    eprintln!(
        "Loaded vocab from {} ({} words, {} aliases, {} rules)",
        vocab_path.display(),
        cfg.words.len(),
        cfg.aliases.len(),
        norm.rule_count()
    );

    let state = Arc::new(AppState {
        pipeline: OnceCell::new(),
        load_s: OnceLock::new(),
        vocab_path,
        vocab: RwLock::new((cfg, norm)),
        host: hostname(),
        idle: IdleTimer::new(idle_minutes),
    });

    if idle_minutes == 0 {
        // Keep-loaded mode: load straight away, as before idle exit existed.
        eprintln!("Idle exit off; keeping the model loaded");
        ensure_loaded(&state)
            .await
            .expect("failed to load the transcription model");
    } else {
        eprintln!(
            "Idle exit after {idle_minutes} min; the model loads on the first warm-up or dictation"
        );
    }

    let app = Router::new()
        .route("/health", get(health))
        .route("/v1/warm", post(warm))
        .route("/v1/vocab", get(get_vocab).put(put_vocab))
        .route("/v1/transcribe", post(transcribe_binary))
        .route("/v1/audio/transcriptions", post(transcribe_multipart))
        .layer(DefaultBodyLimit::max(64 * 1024 * 1024))
        .with_state(state.clone());

    let listener = match systemd {
        Some(std_listener) => {
            tokio::net::TcpListener::from_std(std_listener).expect("failed to use systemd socket")
        }
        None => {
            let bind_addr =
                std::env::var("PONDER_BIND").unwrap_or_else(|_| "0.0.0.0:8765".to_string());
            tokio::net::TcpListener::bind(&bind_addr)
                .await
                .expect("failed to bind TCP listener")
        }
    };
    let local_addr = listener
        .local_addr()
        .map(|a| a.to_string())
        .unwrap_or_else(|_| "?".to_string());
    let how = if socket_activated {
        " (socket from systemd)"
    } else {
        ""
    };
    eprintln!("ponder-server listening on http://{local_addr}{how}");

    axum::serve(listener, app)
        .with_graceful_shutdown(async move {
            let mut sigterm =
                tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())
                    .expect("failed to listen for SIGTERM");
            tokio::select! {
                _ = tokio::signal::ctrl_c() => eprintln!("Shutting down ponder-server..."),
                _ = sigterm.recv() => eprintln!("Shutting down ponder-server..."),
                _ = state.idle.expired() => eprintln!(
                    "No dictation for {} min; exiting to free GPU memory",
                    state.idle.minutes
                ),
            }
        })
        .await
        .expect("server error");
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn idle_defaults_to_15_minutes_under_systemd() {
        assert_eq!(idle_minutes_setting(None, true), (15, None));
        assert_eq!(idle_minutes_setting(Some(""), true), (15, None));
    }

    #[test]
    fn idle_defaults_to_off_without_systemd() {
        assert_eq!(idle_minutes_setting(None, false), (0, None));
    }

    #[test]
    fn idle_zero_keeps_model_loaded() {
        assert_eq!(idle_minutes_setting(Some("0"), true), (0, None));
        assert_eq!(idle_minutes_setting(Some("0"), false), (0, None));
    }

    #[test]
    fn idle_explicit_value_is_used_under_systemd() {
        assert_eq!(idle_minutes_setting(Some(" 1 "), true), (1, None));
        assert_eq!(idle_minutes_setting(Some("60"), true), (60, None));
    }

    #[test]
    fn idle_is_forced_off_without_systemd() {
        let (minutes, warning) = idle_minutes_setting(Some("10"), false);
        assert_eq!(minutes, 0);
        assert!(warning.unwrap().contains("socket activation"));
    }

    #[test]
    fn idle_rejects_garbage() {
        let (minutes, warning) = idle_minutes_setting(Some("ten"), true);
        assert_eq!(minutes, 0);
        assert!(warning.is_some());
    }

    #[test]
    fn systemd_fds_require_matching_pid() {
        assert_eq!(systemd_fd_count(Some("42"), Some("1"), 42), 1);
        assert_eq!(systemd_fd_count(Some("41"), Some("1"), 42), 0);
        assert_eq!(systemd_fd_count(None, Some("1"), 42), 0);
        assert_eq!(systemd_fd_count(Some("42"), None, 42), 0);
        assert_eq!(systemd_fd_count(Some("42"), Some("x"), 42), 0);
    }

    #[test]
    fn idle_timer_off_never_expires() {
        assert_eq!(IdleTimer::new(0).remaining(), None);
    }

    #[tokio::test(start_paused = true)]
    async fn idle_timer_counts_from_last_touch() {
        let timer = IdleTimer::new(1);
        assert_eq!(timer.remaining(), Some(Duration::from_secs(60)));
        tokio::time::advance(Duration::from_secs(40)).await;
        assert_eq!(timer.remaining(), Some(Duration::from_secs(20)));
        timer.touch();
        assert_eq!(timer.remaining(), Some(Duration::from_secs(60)));
        tokio::time::advance(Duration::from_secs(90)).await;
        assert_eq!(timer.remaining(), Some(Duration::ZERO));
    }

    #[tokio::test(start_paused = true)]
    async fn idle_timer_expires_after_quiet_period_and_touch_extends_it() {
        let timer = Arc::new(IdleTimer::new(1));
        let t = timer.clone();
        let waiter = tokio::spawn(async move { t.expired().await });

        tokio::time::sleep(Duration::from_secs(30)).await;
        timer.touch(); // activity at t=30s pushes expiry to t=90s
        tokio::time::sleep(Duration::from_secs(45)).await; // t=75s
        tokio::task::yield_now().await;
        assert!(!waiter.is_finished(), "expired before 60s of quiet");

        tokio::time::sleep(Duration::from_secs(16)).await; // t=91s
        tokio::task::yield_now().await;
        assert!(waiter.is_finished(), "did not expire after 60s of quiet");
    }
}
