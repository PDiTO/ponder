#[cfg(not(target_os = "macos"))]
fn main() {
    eprintln!("ponder-local is macOS Core ML only.");
    std::process::exit(1);
}

#[cfg(target_os = "macos")]
fn main() {
    macos::run();
}

#[cfg(target_os = "macos")]
mod macos {
    use std::path::{Path, PathBuf};
    use std::sync::{Arc, Mutex, RwLock};
    use std::time::{Duration, Instant};

    use axum::body::Bytes;
    use axum::extract::{DefaultBodyLimit, Query, State};
    use axum::http::{HeaderMap, StatusCode};
    use axum::routing::{get, post};
    use axum::{Json, Router};
    use ponder_core::{
        CleanupMode, HealthResponse, PieceTranscript, SAMPLE_RATE, SERVICE_ID, TimingsMs,
        TranscribeResponse, VocabConfig, VocabNormalizer, apply_post_processing, decode_pcm16_le,
        decode_wav_f32, is_effectively_silent, transcribe_in_pieces,
    };
    use scriptrs::{LongFormTranscriptionPipeline, ModelBundle, ModelManager, ParakeetDeployment};
    use serde::{Deserialize, Serialize};

    const MODEL_NAME: &str = "parakeet-tdt-0.6b-v3-coreml";
    const SENTINEL_FILE: &str = ".installed_v3";

    #[derive(Serialize)]
    struct ModelStatus {
        installed: bool,
        model: String,
        size_bytes: u64,
        models_dir: String,
    }

    #[derive(Serialize)]
    struct RemoveResp {
        ok: bool,
        freed_bytes: u64,
    }

    #[derive(Deserialize, Default)]
    struct TranscribeQuery {
        #[serde(default)]
        raw: bool,
        #[serde(default)]
        cleanup: CleanupMode,
    }

    struct AppState {
        pipeline: Mutex<LongFormTranscriptionPipeline>,
        vocab_path: PathBuf,
        vocab: RwLock<(VocabConfig, VocabNormalizer)>,
        load_s: f64,
    }

    fn default_models_dir() -> PathBuf {
        let home = std::env::var("HOME").unwrap_or_else(|_| ".".to_string());
        PathBuf::from(home).join("Library/Application Support/Ponder/models")
    }

    fn default_vocab_path() -> PathBuf {
        let home = std::env::var("HOME").unwrap_or_else(|_| ".".to_string());
        PathBuf::from(home).join("Library/Application Support/Ponder/vocab.json")
    }

    fn dir_size(path: &Path) -> u64 {
        let Ok(entries) = std::fs::read_dir(path) else {
            return 0;
        };
        let mut total = 0u64;
        for entry in entries.flatten() {
            let p = entry.path();
            if let Ok(meta) = std::fs::symlink_metadata(&p) {
                if meta.is_dir() {
                    total += dir_size(&p);
                } else if meta.is_file() {
                    total += meta.len();
                }
            }
        }
        total
    }

    fn is_installed(models_dir: &Path) -> bool {
        models_dir.join(SENTINEL_FILE).exists()
    }

    fn resolve_cached_bundle(models_dir: &Path) -> Result<ModelBundle, String> {
        let sentinel = models_dir.join(SENTINEL_FILE);
        let root_str = std::fs::read_to_string(&sentinel)
            .map_err(|e| format!("Local model not installed ({e})"))?;
        let root = PathBuf::from(root_str.trim());
        if !root.exists() {
            return Err("Cached local model directory missing; please re-download.".to_string());
        }
        Ok(ModelBundle::from_dir_with_deployment(
            root,
            ParakeetDeployment::v3(),
        ))
    }

    fn parse_flag(args: &[String], flag: &str) -> Option<String> {
        args.windows(2)
            .find(|w| w[0] == flag)
            .map(|w| w[1].clone())
    }

    pub fn run() {
        let args: Vec<String> = std::env::args().collect();
        let cmd = args.get(1).map(String::as_str).unwrap_or("status");
        let models_dir = parse_flag(&args, "--models-dir")
            .map(PathBuf::from)
            .unwrap_or_else(default_models_dir);

        match cmd {
            "status" => {
                let installed = is_installed(&models_dir);
                let size_bytes = if installed { dir_size(&models_dir) } else { 0 };
                let out = ModelStatus {
                    installed,
                    model: MODEL_NAME.to_string(),
                    size_bytes,
                    models_dir: models_dir.display().to_string(),
                };
                println!("{}", serde_json::to_string(&out).unwrap());
            }
            "download" => {
                if let Err(e) = std::fs::create_dir_all(&models_dir) {
                    eprintln!("Failed to create models dir: {e}");
                    std::process::exit(1);
                }
                println!(r#"{{"event":"starting","model":"{MODEL_NAME}"}}"#);
                let t0 = Instant::now();
                let mgr = match ModelManager::with_cache_dir(models_dir.clone()) {
                    Ok(m) => m,
                    Err(e) => {
                        eprintln!("Failed to init ModelManager: {e}");
                        std::process::exit(1);
                    }
                };
                let bundle = match mgr.ensure_with_deployment(ParakeetDeployment::v3(), false) {
                    Ok(b) => b,
                    Err(e) => {
                        eprintln!("Download failed: {e}");
                        std::process::exit(1);
                    }
                };
                println!(r#"{{"event":"verifying"}}"#);
                let root = bundle.root().to_path_buf();
                if let Err(e) = LongFormTranscriptionPipeline::from_bundle(bundle) {
                    eprintln!("Core ML verification failed: {e}");
                    std::process::exit(1);
                }
                if let Err(e) = std::fs::write(
                    models_dir.join(SENTINEL_FILE),
                    root.to_string_lossy().as_bytes(),
                ) {
                    eprintln!("Failed to write sentinel: {e}");
                    std::process::exit(1);
                }
                let size_bytes = dir_size(&models_dir);
                let elapsed_s = (t0.elapsed().as_secs_f64() * 10.0).round() / 10.0;
                println!(
                    "{}",
                    serde_json::json!({
                        "event": "done",
                        "installed": true,
                        "size_bytes": size_bytes,
                        "elapsed_s": elapsed_s
                    })
                );
            }
            "remove" => {
                let freed_bytes = dir_size(&models_dir);
                if models_dir.exists() {
                    if let Err(e) = std::fs::remove_dir_all(&models_dir) {
                        eprintln!("Failed to remove models dir: {e}");
                        std::process::exit(1);
                    }
                }
                let out = RemoveResp {
                    ok: true,
                    freed_bytes,
                };
                println!("{}", serde_json::to_string(&out).unwrap());
            }
            "serve" => {
                let port: u16 = parse_flag(&args, "--port")
                    .and_then(|p| p.parse().ok())
                    .unwrap_or(18765);
                let vocab_path = parse_flag(&args, "--vocab")
                    .map(PathBuf::from)
                    .unwrap_or_else(default_vocab_path);
                let parent_pid: Option<u32> = parse_flag(&args, "--parent-pid")
                    .and_then(|p| p.parse().ok());

                let rt = tokio::runtime::Runtime::new().expect("tokio runtime");
                rt.block_on(serve(models_dir, vocab_path, port, parent_pid));
            }
            other => {
                eprintln!("Unknown subcommand: {other}. Expected status|download|remove|serve.");
                std::process::exit(2);
            }
        }
    }

    async fn serve(models_dir: PathBuf, vocab_path: PathBuf, port: u16, parent_pid: Option<u32>) {
        if let Some(ppid) = parent_pid {
            tokio::spawn(async move {
                loop {
                    tokio::time::sleep(Duration::from_secs(2)).await;
                    // On macOS, kill -0 returns ESRCH once the parent GUI app exits.
                    let alive = unsafe { libc_kill(ppid as i32, 0) == 0 };
                    if !alive {
                        std::process::exit(0);
                    }
                }
            });
        }

        let t0 = Instant::now();
        let bundle = match resolve_cached_bundle(&models_dir) {
            Ok(b) => b,
            Err(e) => {
                eprintln!("{e}");
                std::process::exit(1);
            }
        };
        let pipeline = LongFormTranscriptionPipeline::from_bundle(bundle)
            .expect("failed to load Core ML pipeline");
        let warmup = vec![0.0f32; (SAMPLE_RATE / 4) as usize];
        let _ = pipeline.run(&warmup);
        let load_s = (t0.elapsed().as_secs_f64() * 100.0).round() / 100.0;

        let cfg = VocabConfig::load(&vocab_path);
        let norm = VocabNormalizer::from_config(&cfg);
        let state = Arc::new(AppState {
            pipeline: Mutex::new(pipeline),
            vocab_path,
            vocab: RwLock::new((cfg, norm)),
            load_s,
        });

        let app = Router::new()
            .route("/health", get(health))
            .route("/v1/vocab", get(get_vocab).put(put_vocab))
            .route("/v1/transcribe", post(transcribe_binary))
            .layer(DefaultBodyLimit::max(64 * 1024 * 1024))
            .with_state(state);

        let bind = format!("127.0.0.1:{port}");
        let listener = tokio::net::TcpListener::bind(&bind)
            .await
            .expect("bind 127.0.0.1");
        let actual_port = listener.local_addr().unwrap().port();
        println!(
            "{}",
            serde_json::json!({"event":"ready","port":actual_port,"load_s":load_s})
        );

        axum::serve(listener, app)
            .with_graceful_shutdown(async {
                let _ = tokio::signal::ctrl_c().await;
            })
            .await
            .expect("local server error");
    }

    unsafe extern "C" {
        #[link_name = "kill"]
        fn libc_kill(pid: i32, sig: i32) -> i32;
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
            host: "localhost".to_string(),
            engine: "scriptrs-coreml".to_string(),
            model: MODEL_NAME.to_string(),
            vocab_words: words,
            vocab_aliases: aliases,
            load_s: state.load_s,
            model_loaded: true,
            idle_minutes: 0,
        })
    }

    async fn get_vocab(State(state): State<Arc<AppState>>) -> Json<VocabConfig> {
        Json(state.vocab.read().unwrap().0.clone())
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

        let audio_duration_ms =
            ((samples.len() as f64 / SAMPLE_RATE as f64) * 1000.0).round() as u64;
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

        let text = if query.raw {
            raw_text.clone()
        } else {
            let guard = state.vocab.read().unwrap();
            apply_post_processing(&raw_text, query.cleanup, &guard.1)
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
}
