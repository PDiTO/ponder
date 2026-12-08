//! Timing check for the whole post-processing step on typical dictations.
//!
//! Run in release mode, because debug builds are 10-50x slower:
//!
//! ```text
//! cargo test --release -p ponder-core --test post_processing_timing -- --ignored --nocapture
//! ```
//!
//! Other processes may share the CPU, so each input is timed many times and the
//! median is reported. The assertion uses a generous bound so a busy machine
//! doesn't fail it; the printed medians are the numbers to read.

use std::time::{Duration, Instant};

use ponder_core::{CleanupMode, VocabConfig, VocabNormalizer, apply_post_processing, cleanup_fast};

/// About 200 Vocabulary words of the kind a developer adds: product names, tools,
/// libraries, camelCase identifiers and a few dotted or hyphenated names.
const VOCAB_WORDS: &[&str] = &[
    "Tailscale", "ClickHouse", "Parakeet", "Ponder", "Handy", "AVAudioEngine", "CGEventTap",
    "SwiftUI", "WhisperFlow", "Fastmail", "Parakeet TDT", "faster-whisper", "whisper.cpp",
    "macOS", "Kubernetes", "Postgres", "PostgreSQL", "SQLite", "Redis", "Memcached", "Kafka",
    "RabbitMQ", "Elasticsearch", "OpenSearch", "Grafana", "Prometheus", "Loki", "Tempo",
    "Jaeger", "OpenTelemetry", "Datadog", "Sentry", "PagerDuty", "Opsgenie", "Terraform",
    "Pulumi", "Ansible", "Vagrant", "Packer", "Consul", "Nomad", "Vault", "Traefik", "Caddy",
    "nginx", "HAProxy", "Envoy", "Istio", "Linkerd", "Cilium", "Calico", "Flannel", "Helm",
    "Kustomize", "ArgoCD", "FluxCD", "Tekton", "Jenkins", "CircleCI", "Buildkite", "GitHub",
    "GitLab", "Bitbucket", "Gitea", "Forgejo", "Codeberg", "Vercel", "Netlify", "Cloudflare",
    "Fly.io", "Railway", "Render", "Heroku", "DigitalOcean", "Hetzner", "Linode", "Vultr",
    "Supabase", "Firebase", "Convex", "PlanetScale", "Neon", "CockroachDB", "TiDB", "DuckDB",
    "Snowflake", "BigQuery", "Redshift", "Databricks", "Airflow", "Dagster", "Prefect",
    "dbt", "Pandas", "Polars", "NumPy", "SciPy", "PyTorch", "TensorFlow", "JAX", "Keras",
    "Hugging Face", "Transformers", "llama.cpp", "Ollama", "vLLM", "TensorRT", "ONNX",
    "CoreML", "Metal", "CUDA", "cuDNN", "Triton", "Mojo", "Zig", "Rust", "Tokio", "Axum",
    "Actix", "Serde", "Clippy", "rustfmt", "Cargo", "Crates.io", "TypeScript", "JavaScript",
    "Node.js", "Deno", "Bun", "pnpm", "Yarn", "Vite", "Webpack", "esbuild", "Rollup",
    "Turbopack", "Next.js", "Nuxt", "SvelteKit", "Svelte", "React", "Preact", "SolidJS",
    "Vue", "Angular", "Tailwind", "shadcn", "Radix", "Zustand", "Redux", "TanStack",
    "tRPC", "GraphQL", "Apollo", "Prisma", "Drizzle", "Kysely", "Zod", "Vitest", "Jest",
    "Playwright", "Cypress", "Storybook", "Electron", "Tauri", "Xcode", "SwiftData",
    "Combine", "UIKit", "AppKit", "Kotlin", "Jetpack Compose", "Gradle", "Flutter", "Dart",
    "Expo", "React Native", "Anthropic", "OpenAI", "Claude Code", "Codex", "Cursor",
    "Windsurf", "Zed", "Neovim", "Obsidian", "Notion", "Linear", "Raycast", "Alfred",
    "Homebrew", "mise", "direnv", "tmux", "Ghostty", "WezTerm", "iTerm", "Warp", "Fish",
    "Starship", "ripgrep", "fzf", "jq", "yq", "T3 Code", "ponder-core", "ponder-server",
];

/// Ordinary dictation of the kind that gets sent to a coding agent.
const SHORT: &str = "Okay, can you check why the build on GitHub is failing and fix the flaky test in the parser module?";

const MEDIUM: &str = "Um, so I want to refactor the vocabulary normalizer so that it precomputes everything in from config. \
Right now we compile a regex per variant, which is fine, but the fuzzy matcher should use a bucket index keyed by the phonetic code. \
Make sure the tests still pass on Linux and that the release build on the server takes less than thirty five milliseconds to start. \
Also add a note in the README about tail skale and click house, and keep the timeout at thirty seconds, sorry, sixty seconds.";

const LONG: &str = "Alright, here's the plan for today. First, we need to look at the deployment pipeline, because the staging environment has been \
failing intermittently since Tuesday, no wait, since Wednesday. The logs in grafana show that the postgres connection pool runs out \
of connections when more than two hundred requests arrive at once, and I think the retry logic in the worker makes it worse. \
Can you open the worker module, read through the retry loop, and propose a fix that uses exponential backoff with jitter? \
Keep the maximum delay at five seconds, and make sure we log every retry with the request ID so we can trace it later. \
After that, update the kubernetes manifests so the worker has a readiness probe, and bump the memory limit to five hundred twelve megabytes. \
Uh, one more thing: the parakete model on the server should stay loaded during business hours, so check the idle timeout setting. \
When you're done, write a short summary of what you changed and anything you weren't sure about, and don't push anything yet.";

fn vocab() -> VocabNormalizer {
    let mut cfg = VocabConfig::default();
    cfg.words = VOCAB_WORDS.iter().map(|s| s.to_string()).collect();
    cfg.aliases.insert("rtx 2080 t".into(), "RTX 2080 Ti".into());
    cfg.aliases.insert("p dito".into(), "PDiTO".into());
    VocabNormalizer::from_config(&cfg)
}

fn median(runs: usize, mut f: impl FnMut()) -> Duration {
    // Warm up caches and lazy statics.
    for _ in 0..50 {
        f();
    }
    let mut samples: Vec<Duration> = (0..runs)
        .map(|_| {
            let start = Instant::now();
            f();
            start.elapsed()
        })
        .collect();
    samples.sort();
    samples[samples.len() / 2]
}

fn us(d: Duration) -> f64 {
    d.as_secs_f64() * 1e6
}

#[test]
#[ignore = "timing; run with --release -- --ignored --nocapture"]
fn post_processing_median_timing() {
    let norm = vocab();
    eprintln!("vocabulary: {} words, {} rules", VOCAB_WORDS.len(), norm.rule_count());
    for (name, text) in [("short", SHORT), ("medium", MEDIUM), ("long", LONG)] {
        let words = text.split_whitespace().count();
        for mode in [CleanupMode::Off, CleanupMode::Fast] {
            let total = median(2_000, || {
                std::hint::black_box(apply_post_processing(std::hint::black_box(text), mode, &norm));
            });
            eprintln!("{name:>6} ({words:>3} words) {mode:?}: median {:.1} us", us(total));
            assert!(total < Duration::from_millis(5), "{name} {mode:?} took {total:?}");
        }
        // Where the Fast time goes.
        let cleaned = cleanup_fast(text);
        let exact = norm.apply(&cleaned);
        let cleanup = median(2_000, || {
            std::hint::black_box(cleanup_fast(std::hint::black_box(text)));
        });
        let exact_t = median(2_000, || {
            std::hint::black_box(norm.apply(std::hint::black_box(&cleaned)));
        });
        let fuzzy_t = median(2_000, || {
            std::hint::black_box(norm.apply_fuzzy(std::hint::black_box(&exact)));
        });
        eprintln!(
            "{:>20} cleanup {:.1} us, exact vocabulary {:.1} us, fuzzy vocabulary {:.1} us",
            "",
            us(cleanup),
            us(exact_t),
            us(fuzzy_t)
        );
    }
}
