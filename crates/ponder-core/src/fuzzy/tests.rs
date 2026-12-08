use crate::{CleanupMode, VocabConfig, VocabNormalizer, apply_post_processing};

/// A realistic developer Vocabulary: products, tools, libraries and identifiers.
/// Kept in sync by hand with `tests/post_processing_timing.rs`.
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

fn norm_with(words: &[&str]) -> VocabNormalizer {
    let mut cfg = VocabConfig::default();
    cfg.words = words.iter().map(|s| s.to_string()).collect();
    VocabNormalizer::from_config(&cfg)
}

fn realistic() -> VocabNormalizer {
    let mut cfg = VocabConfig::default();
    cfg.words = VOCAB_WORDS.iter().map(|s| s.to_string()).collect();
    cfg.aliases.insert("rtx 2080 t".into(), "RTX 2080 Ti".into());
    cfg.aliases.insert("p dito".into(), "PDiTO".into());
    cfg.aliases.insert("pondicor".into(), "ponder-core".into());
    VocabNormalizer::from_config(&cfg)
}

/// Exact rules, then fuzzy, as `Fast` mode runs them (without the cleanup stage).
fn both(norm: &VocabNormalizer, text: &str) -> String {
    norm.apply_fuzzy(&norm.apply(text))
}

#[test]
fn fixes_near_misses() {
    let norm = realistic();
    let cases = [
        ("Check the tail skale ACLs.", "Check the Tailscale ACLs."),
        ("Store events in clickhouze tonight.", "Store events in ClickHouse tonight."),
        ("The parakete model is loaded.", "The Parakeet model is loaded."),
        ("Clickhouze is fast.", "ClickHouse is fast."),
        ("Deploy it to kubernetties first.", "Deploy it to Kubernetes first."),
        ("Is the prometheous scrape working?", "Is the Prometheus scrape working?"),
        ("(tail skale), then retry", "(Tailscale), then retry"),
        ("we use tailskale and parakete", "we use Tailscale and Parakeet"),
        ("Open the terraformm plan.", "Open the Terraform plan."),
        ("Ship it on versel.", "Ship it on Vercel."),
        ("Use postgress here.", "Use postgress here."), // could be a plural, so no
        ("The elastic serch cluster is red.", "The Elasticsearch cluster is red."),
    ];
    for (input, expected) in cases {
        assert_eq!(both(&norm, input), expected, "input: {input}");
    }
}

#[test]
fn keeps_spacing_and_punctuation_around_a_fix() {
    let norm = norm_with(&["Tailscale"]);
    assert_eq!(norm.apply_fuzzy("a  tail skale,\nb"), "a  Tailscale,\nb");
    assert_eq!(norm.apply_fuzzy("\"tailskale\"!"), "\"Tailscale\"!");
    // A newline or punctuation between the words means they aren't one term.
    assert_eq!(norm.apply_fuzzy("tail\nskale"), "tail\nskale");
    assert_eq!(norm.apply_fuzzy("tail, skale"), "tail, skale");
}

#[test]
fn never_rewrites_ordinary_words() {
    let cases: &[(&[&str], &[&str])] = &[
        (&["Ponder"], &["wonder", "yonder", "ponders", "pondered", "fonder", "powder", "pander"]),
        (&["Handy"], &["hand", "candy", "handle", "handed", "hands", "handily", "dandy"]),
        (&["Tailscale"], &["tail scale", "tailscales", "detail scale", "tail scaled", "tall scale"]),
        (&["Parakeet"], &["parakeets", "parquet", "packet"]),
        (&["Prisma"], &["prism", "prisms", "prison"]),
        (&["Prefect"], &["perfect", "prefects", "prefer"]),
        (&["Consul"], &["console", "counsel", "consult", "consuls"]),
        (&["Packer"], &["packet", "packed", "pocket", "packers"]),
        (&["Sentry"], &["sentries", "century", "sentence"]),
        (&["Drizzle"], &["drizzled", "drizzly", "grizzle"]),
        (&["Tailwind"], &["tailwinds", "tail wind"]),
        (&["Supabase"], &["super base", "superbase", "database"]),
        (&["Grafana"], &["granola", "graphana is"]),
        (&["Ghostty"], &["ghostly", "ghosts"]),
        (&["Kotlin"], &["kitten", "cotton"]),
        (&["Codex"], &["codecs", "codes", "coded"]),
        (&["Anthropic"], &["anthropoid", "anthropology"]),
        (&["Flutter"], &["flatter", "flutters", "clutter"]),
        (&["Ollama"], &["llama", "o llama", "oh llama"]),
        (&["Vercel"], &["vessel", "versed"]),
        (&["Convex"], &["convey", "convoy", "convict"]),
        (&["Render"], &["renders", "reader", "rendered", "tender"]),
        (&["Electron"], &["electrons", "election"]),
    ];
    for (words, inputs) in cases {
        let norm = norm_with(words);
        for input in *inputs {
            let text = format!("I said {input} today.");
            assert_eq!(both(&norm, &text), norm.apply(&text), "vocab {words:?}, input {input:?}");
            assert_eq!(norm.apply_fuzzy(&text), text, "vocab {words:?}, input {input:?}");
        }
    }
}

#[test]
fn leaves_deliberate_spellings_alone() {
    let norm = norm_with(&["Tailscale", "Httpx", "Parakeet", "T3 Code", "CUDA", "Kubernetes"]);
    for text in [
        "TAILSKALE is shouting.",         // all caps
        "Call tailSkale() here.",         // camelCase
        "Set tail_skale = 1.",            // snake_case
        "Open tailskale.rs please.",      // file name
        "Run tail-skale now.",            // hyphenated
        "The tailskale's config.",        // apostrophe
        "Use HTTPX for requests.",        // acronym-looking
        "Try t4 code instead.",           // digits differ
        "Install cuba drivers.",          // acronym targets are exact-only
        "Kubernetes is already right.",   // exact form, nothing to do
    ] {
        assert_eq!(norm.apply_fuzzy(text), text, "input: {text}");
    }
}

#[test]
fn exact_rules_win_and_aliases_are_never_fuzzy() {
    let mut cfg = VocabConfig::default();
    cfg.words = vec!["ClickHouse".into(), "Parakeet TDT".into()];
    cfg.aliases.insert("pondicor".into(), "ponder-core".into());
    cfg.aliases.insert("sooper base".into(), "Supabase".into());
    let norm = VocabNormalizer::from_config(&cfg);

    // The exact variant wins; fuzzy sees "ClickHouse" and leaves it.
    assert_eq!(both(&norm, "Use click house."), "Use ClickHouse.");
    // Aliases only match exactly: near misses of the heard form or the output stay.
    assert_eq!(both(&norm, "Open pondikor."), "Open pondikor.");
    assert_eq!(both(&norm, "Try supabaze."), "Try supabaze.");
    // Output of an exact rule is protected from further fuzzy edits.
    assert_eq!(both(&norm, "pondicor clickhouze"), "ponder-core ClickHouse");
}

#[test]
fn ambiguous_near_misses_are_left_alone() {
    // "postgrez" is one edit from both words.
    let norm = norm_with(&["Postgres", "Postgrex"]);
    assert_eq!(norm.apply_fuzzy("Use postgrez here."), "Use postgrez here.");
    // The closer word wins when one is clearly closer.
    let norm = norm_with(&["Postgres", "PostgreSQL"]);
    assert_eq!(norm.apply_fuzzy("Use postgrez here."), "Use Postgres here.");
}

#[test]
fn off_mode_uses_exact_rules_only() {
    let norm = norm_with(&["Tailscale", "ClickHouse"]);
    let raw = "check tail scale and tail skale on click house";
    assert_eq!(
        apply_post_processing(raw, CleanupMode::Off, &norm),
        "check tail scale and tail skale on ClickHouse"
    );
    assert_eq!(
        apply_post_processing(raw, CleanupMode::Fast, &norm),
        "check tail scale and Tailscale on ClickHouse"
    );
    assert!(CleanupMode::Fast.fuzzy_vocabulary());
    assert!(!CleanupMode::Off.fuzzy_vocabulary());
}

#[test]
fn short_and_acronym_words_get_no_fuzzy_targets() {
    let norm = norm_with(&["Handy", "Zod", "CUDA", "ONNX", "Tailscale", "Parakeet TDT"]);
    // Only Tailscale and "Parakeet TDT" are long enough and not acronyms.
    assert_eq!(norm.fuzzy_target_count(), 2);
    assert_eq!(norm.apply_fuzzy("handi and zodd"), "handi and zodd");
}

/// Several hundred words of ordinary prose, everyday and software engineering, that a
/// developer might dictate. None of it is a near miss of the Vocabulary above, so fuzzy
/// matching must not change a single character.
const PROSE: &str = "\
Good morning. I wonder whether we should postpone the release until Thursday, because the \
staging environment has been flaky since yesterday afternoon and I don't want to ship \
something we can't support. Over yonder, the design team is still debating the colour of \
the primary button, which honestly feels like a candy store argument, but I understand why \
they care. Could you handle the migration script while I review the pull request? \n\n\
The parser handles nested brackets now, but the tokenizer still trips over escaped quotes \
inside string literals. Please write a failing test first, then refactor the scanner so it \
keeps track of the current state explicitly instead of relying on a boolean flag. Keep the \
public interface the same, and make sure the error messages still include the line and \
column numbers. If the change grows beyond two hundred lines, split it into smaller commits \
so the reviewers can follow along. \n\n\
On the infrastructure side, the database connection pool runs out under load. I suspect the \
retry loop in the worker creates a new connection on every attempt instead of reusing the \
existing one. Add exponential backoff with jitter, cap the delay at five seconds, and log \
each retry together with the request identifier. The console output is too noisy right now, \
so lower the default log level and move the verbose messages behind a debug flag. We should \
also consult the security team before changing any firewall rules or certificates. \n\n\
For the frontend, the dropdown menu flickers when the window is resized, and the tooltip \
appears behind the modal dialog. I think the stacking context is wrong. The settings page \
should remember the selected tab, and the search field needs a debounce so we don't send a \
request on every keystroke. Accessibility matters here: every interactive element needs a \
label, focus states must be visible, and the contrast ratio should pass the guidelines. \n\n\
Regarding the data pipeline, the nightly export failed because a column was renamed without \
updating the schema. Let's add validation that compares the expected fields with the actual \
ones and fails loudly with a helpful message. The report should show totals per region, the \
percentage change from last month, and a short summary at the top. Perfect accuracy isn't \
required, but the numbers must be consistent between the dashboard and the spreadsheet. \n\n\
A few smaller things. The documentation still describes the old configuration format, the \
changelog is missing the last two entries, and the installer prints a warning about a \
deprecated option. The packet capture from the network team shows retransmissions, so maybe \
the timeout on the load balancer is too aggressive. My pocket notebook says we promised the \
customer an update by Friday, so please prioritise the crash on startup, then the memory \
leak, then everything else. \n\n\
Finally, a personal note: thanks for covering the incident review last week. The postmortem \
was clear, the timeline was accurate, and the action items were sensible. Take the afternoon \
off if you need it, and we'll pick this up again tomorrow morning with fresh eyes. Kitten \
photos in the team channel are still welcome, but please keep them out of the release thread. \
I prefer quiet threads with fewer emoji, and a short daily summary instead of constant pings.";

#[test]
fn ordinary_prose_has_zero_fuzzy_rewrites() {
    let norm = realistic();
    assert!(PROSE.split_whitespace().count() > 500);
    let exact = norm.apply(PROSE);
    let fuzzy = norm.apply_fuzzy(&exact);
    if fuzzy != exact {
        let a: Vec<&str> = exact.split_whitespace().collect();
        let b: Vec<&str> = fuzzy.split_whitespace().collect();
        let diffs: Vec<String> = a
            .iter()
            .zip(&b)
            .filter(|(x, y)| x != y)
            .map(|(x, y)| format!("{x} -> {y}"))
            .collect();
        panic!("fuzzy rewrote ordinary prose: {diffs:?}");
    }
    // Through the whole Fast pipeline too: cleanup, then exact rules, then fuzzy.
    let cleaned = crate::cleanup_fast(PROSE);
    assert_eq!(
        apply_post_processing(PROSE, CleanupMode::Fast, &norm),
        norm.apply(&cleaned)
    );
}

#[test]
fn rarer_real_words_are_not_rewritten() {
    // These are in SCOWL level 70 but not level 60, and each is one edit from a term.
    let mut cfg = VocabConfig::default();
    cfg.words = ["Ponder", "Flutter"].iter().map(|s| s.to_string()).collect();
    let norm = VocabNormalizer::from_config(&cfg);
    let text = "A quarter pounder and a flitter of wings.";
    assert_eq!(norm.apply_fuzzy(text), text);
}
