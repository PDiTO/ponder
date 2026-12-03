use std::path::PathBuf;
use std::sync::{Arc, Mutex, RwLock};
use std::time::Instant;

use axum::body::Bytes;
use axum::extract::{DefaultBodyLimit, Multipart, Query, State};
use axum::http::{HeaderMap, StatusCode};
use axum::routing::{get, post};
use axum::{Json, Router};
use ponder_core::{
    CleanupMode, HealthResponse, SAMPLE_RATE, SERVICE_ID, TimingsMs, TranscribeResponse,
    VocabConfig, VocabNormalizer, apply_post_processing, decode_pcm16_le, decode_wav_f32,
    is_effectively_silent,
};
use scriptrs::{LongFormTranscriptionPipeline, ModelBundle, ParakeetDeployment};
use serde::Deserialize;

const MODEL_NAME: &str = "parakeet-tdt-0.6b-v3";

struct AppState {
    pipeline: Mutex<LongFormTranscriptionPipeline>,
    vocab_path: PathBuf,
    vocab: RwLock<(VocabConfig, VocabNormalizer)>,
    host: String,
    load_s: f64,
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
        load_s: state.load_s,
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

    let state_bg = state.clone();
    let raw_text = tokio::task::spawn_blocking(move || {
        let pipe = state_bg.pipeline.lock().unwrap();
        pipe.run(&samples).map(|r| r.text.trim().to_string())
    })
    .await
    .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
    .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    let t_infer = Instant::now();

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
    let bind_addr = std::env::var("PONDER_BIND").unwrap_or_else(|_| "0.0.0.0:8765".to_string());
    let vocab_path = default_vocab_path();

    let t0 = Instant::now();
    eprintln!("Loading scriptrs CUDA {MODEL_NAME}...");
    let bundle = ModelBundle::from_pretrained_native(ParakeetDeployment::v3())
        .expect("failed to resolve Parakeet v3 CUDA weights");
    let pipeline = LongFormTranscriptionPipeline::from_bundle(bundle)
        .expect("failed to initialize CUDA pipeline");

    // Warm up CUDA kernels with 0.5s of silence so the first real dictation is fast.
    let warmup = vec![0.0f32; (SAMPLE_RATE / 2) as usize];
    let _ = pipeline.run(&warmup);

    let load_s = (t0.elapsed().as_secs_f64() * 100.0).round() / 100.0;
    eprintln!("Ready in {load_s}s");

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
        pipeline: Mutex::new(pipeline),
        vocab_path,
        vocab: RwLock::new((cfg, norm)),
        host: hostname(),
        load_s,
    });

    let app = Router::new()
        .route("/health", get(health))
        .route("/v1/vocab", get(get_vocab).put(put_vocab))
        .route("/v1/transcribe", post(transcribe_binary))
        .route("/v1/audio/transcriptions", post(transcribe_multipart))
        .layer(DefaultBodyLimit::max(64 * 1024 * 1024))
        .with_state(state);

    let listener = tokio::net::TcpListener::bind(&bind_addr)
        .await
        .expect("failed to bind TCP listener");
    eprintln!("ponder-server listening on http://{bind_addr}");

    axum::serve(listener, app)
        .with_graceful_shutdown(async {
            let _ = tokio::signal::ctrl_c().await;
            eprintln!("Shutting down ponder-server...");
        })
        .await
        .expect("server error");
}
