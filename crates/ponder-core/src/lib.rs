use std::collections::{BTreeMap, HashSet};
use std::io::Cursor;
use std::path::Path;

use regex::Regex;
use serde::{Deserialize, Serialize};

mod cleanup;
mod common_words;
mod fuzzy;
mod segment;
pub use cleanup::{CleanupMode, cleanup_fast};

use fuzzy::FuzzyMatcher;
pub use segment::{PieceTranscript, split_at_pauses, transcribe_in_pieces};

pub const SERVICE_ID: &str = "ponder-asr";
pub const SAMPLE_RATE: u32 = 16_000;

#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
pub struct VocabConfig {
    #[serde(default)]
    pub words: Vec<String>,
    #[serde(default)]
    pub aliases: BTreeMap<String, String>,
}

impl VocabConfig {
    pub fn load(path: &Path) -> Self {
        std::fs::read_to_string(path)
            .ok()
            .and_then(|s| serde_json::from_str::<Self>(&s).ok())
            .unwrap_or_default()
    }

    pub fn save_atomic(&self, path: &Path) -> std::io::Result<()> {
        if let Some(parent) = path.parent() {
            std::fs::create_dir_all(parent)?;
        }
        let tmp = path.with_extension("json.tmp");
        let data = serde_json::to_string_pretty(self)
            .map_err(|e| std::io::Error::new(std::io::ErrorKind::InvalidData, e))?;
        std::fs::write(&tmp, data)?;
        std::fs::rename(&tmp, path)?;
        Ok(())
    }
}

#[derive(Debug, Clone)]
struct Rule {
    regex: Regex,
    replacement: String,
}

#[derive(Debug, Clone, Default)]
pub struct VocabNormalizer {
    rules: Vec<Rule>,
    fuzzy: FuzzyMatcher,
}

impl VocabNormalizer {
    pub fn from_config(cfg: &VocabConfig) -> Self {
        // Explicit aliases take precedence over auto-generated variants for the same key.
        let mut map: BTreeMap<String, String> = BTreeMap::new();

        for word in &cfg.words {
            let trimmed = word.trim();
            if trimmed.is_empty() {
                continue;
            }
            for variant in generate_spoken_variants(trimmed) {
                map.entry(variant).or_insert_with(|| trimmed.to_string());
            }
        }

        for (src, dst) in &cfg.aliases {
            let k = src.trim().to_lowercase();
            let v = dst.trim();
            if !k.is_empty() && !v.is_empty() {
                map.insert(k, v.to_string());
            }
        }

        // Longest pattern first so multi-word phrases win over single-word substrings.
        let mut pairs: Vec<(String, String)> = map.into_iter().collect();
        pairs.sort_by(|a, b| b.0.len().cmp(&a.0.len()).then_with(|| a.0.cmp(&b.0)));

        let rules = pairs
            .into_iter()
            .filter_map(|(src, dst)| {
                // Use word boundaries only when the edge is alphanumeric so terms like ".env" or "C++" still match.
                let prefix = if src.chars().next().is_some_and(|c| c.is_alphanumeric()) {
                    r"\b"
                } else {
                    ""
                };
                let suffix = if src.chars().last().is_some_and(|c| c.is_alphanumeric()) {
                    r"\b"
                } else {
                    ""
                };
                // Collapse internal whitespace in pattern to \s+ so double spaces/newlines still match.
                let escaped = src
                    .split_whitespace()
                    .map(regex::escape)
                    .collect::<Vec<_>>()
                    .join(r"\s+");
                let pattern = format!(r"(?i){prefix}{escaped}{suffix}");
                Regex::new(&pattern).ok().map(|regex| Rule {
                    regex,
                    replacement: dst,
                })
            })
            .collect();

        let fuzzy = FuzzyMatcher::new(
            cfg.words.iter().map(String::as_str),
            cfg.words
                .iter()
                .map(String::as_str)
                .chain(cfg.aliases.values().map(String::as_str)),
        );

        Self { rules, fuzzy }
    }

    /// Applies the exact rules: each word's spoken variants and the explicit aliases.
    pub fn apply(&self, text: &str) -> String {
        let mut out = text.to_string();
        for rule in &self.rules {
            out = rule
                .regex
                .replace_all(&out, rule.replacement.as_str())
                .into_owned();
        }
        out
    }

    /// Snaps near misses of Vocabulary `words` (never aliases) to the word, e.g. `Tailscale`
    /// fixes "tail skale". Run it on the output of [`Self::apply`]; it never touches text
    /// the exact rules produced. See `fuzzy.rs` for the rules.
    pub fn apply_fuzzy(&self, text: &str) -> String {
        self.fuzzy.apply(text)
    }

    pub fn rule_count(&self) -> usize {
        self.rules.len()
    }

    /// Number of Vocabulary words that fuzzy matching can snap to.
    pub fn fuzzy_target_count(&self) -> usize {
        self.fuzzy.target_count()
    }
}

/// Automatically derives likely ASR spoken spellings from a single technical vocabulary word:
/// - exact lowercase form ("Tailscale" -> "tailscale")
/// - camelCase/PascalCase split ("AVAudioEngine" -> "av audio engine", "SwiftUI" -> "swift ui")
/// - acronym spaced letters ("AVAudioEngine" -> "a v audio engine", "SwiftUI" -> "swift u i")
/// - hyphen/underscore/dot spoken variants ("faster-whisper" -> "faster whisper", "whisper.cpp" -> "whisper dot cpp")
pub fn generate_spoken_variants(term: &str) -> Vec<String> {
    let mut seen: HashSet<String> = HashSet::new();
    let mut out = Vec::new();
    let mut push = |s: String| {
        let norm = s
            .split_whitespace()
            .collect::<Vec<_>>()
            .join(" ")
            .to_lowercase();
        if !norm.is_empty() && seen.insert(norm.clone()) {
            out.push(norm);
        }
    };

    push(term.to_string());

    // Split camelCase / PascalCase tokens (e.g. "AVAudioEngine" -> ["AV", "Audio", "Engine"]).
    let camel_parts = split_camel_case(term);
    if camel_parts.len() > 1 {
        push(camel_parts.join(" "));
        // Also join trailing pairs when ASR partially joins them ("av audioengine").
        if camel_parts.len() >= 3 {
            let first = &camel_parts[0];
            let rest = camel_parts[1..].join("");
            push(format!("{first} {rest}"));
        }
        // Spell out short all-caps acronyms inside camelCase ("AV" -> "a v", "UI" -> "u i").
        let expanded: Vec<String> = camel_parts
            .iter()
            .map(|p| {
                if p.len() >= 2 && p.len() <= 3 && p.chars().all(|c| c.is_ascii_uppercase()) {
                    p.chars()
                        .map(|c| c.to_string())
                        .collect::<Vec<_>>()
                        .join(" ")
                } else {
                    p.clone()
                }
            })
            .collect();
        push(expanded.join(" "));
    }

    // Handle hyphens, underscores, slashes, and dots.
    if term.contains('-') || term.contains('_') {
        push(term.replace(['-', '_'], " "));
    }
    if term.contains('.') {
        push(term.replace('.', " dot "));
        push(term.replace('.', " "));
    }

    // Handle multi-word terms containing short acronyms (e.g. "Parakeet TDT" -> "parakeet t d t").
    if term.contains(' ') {
        let words: Vec<String> = term
            .split_whitespace()
            .map(|w| {
                if w.len() >= 2 && w.len() <= 4 && w.chars().all(|c| c.is_ascii_uppercase()) {
                    w.chars()
                        .map(|c| c.to_string())
                        .collect::<Vec<_>>()
                        .join(" ")
                } else {
                    w.to_string()
                }
            })
            .collect();
        push(words.join(" "));
    }

    out
}

fn split_camel_case(s: &str) -> Vec<String> {
    let chars: Vec<char> = s.chars().collect();
    if chars.is_empty() {
        return Vec::new();
    }
    let mut parts = Vec::new();
    let mut cur = String::new();

    for i in 0..chars.len() {
        let c = chars[i];
        if i > 0 && c.is_ascii_uppercase() {
            let prev = chars[i - 1];
            let next_is_lower = chars
                .get(i + 1)
                .is_some_and(|n| n.is_ascii_lowercase());
            if prev.is_ascii_lowercase()
                || prev.is_ascii_digit()
                || (prev.is_ascii_uppercase() && next_is_lower)
            {
                if !cur.is_empty() {
                    parts.push(std::mem::take(&mut cur));
                }
            }
        }
        cur.push(c);
    }
    if !cur.is_empty() {
        parts.push(cur);
    }
    parts
}

/// Fast zero-copy-style conversion of raw little-endian 16-bit mono PCM bytes to [-1.0, 1.0] f32.
pub fn decode_pcm16_le(bytes: &[u8]) -> Vec<f32> {
    let mut out = Vec::with_capacity(bytes.len() / 2);
    for chunk in bytes.chunks_exact(2) {
        let sample = i16::from_le_bytes([chunk[0], chunk[1]]);
        out.push(sample as f32 / 32768.0);
    }
    out
}

/// Decodes a WAV buffer (16-bit int or 32-bit float) to mono f32 samples and returns (samples, sample_rate).
pub fn decode_wav_f32(bytes: &[u8]) -> Result<(Vec<f32>, u32), String> {
    let mut reader = hound::WavReader::new(Cursor::new(bytes)).map_err(|e| e.to_string())?;
    let spec = reader.spec();
    let channels = spec.channels.max(1) as usize;
    let samples: Vec<f32> = match (spec.sample_format, spec.bits_per_sample) {
        (hound::SampleFormat::Int, 16) => reader
            .samples::<i16>()
            .map(|s| s.map(|v| v as f32 / 32768.0))
            .collect::<Result<Vec<_>, _>>()
            .map_err(|e| e.to_string())?,
        (hound::SampleFormat::Float, 32) => reader
            .samples::<f32>()
            .collect::<Result<Vec<_>, _>>()
            .map_err(|e| e.to_string())?,
        _ => return Err(format!("Unsupported WAV format: {spec:?}")),
    };

    let mono = if channels == 1 {
        samples
    } else {
        samples
            .chunks_exact(channels)
            .map(|c| c.iter().sum::<f32>() / channels as f32)
            .collect()
    };

    Ok((mono, spec.sample_rate))
}

/// Returns true if audio is too short (< 180ms at 16kHz) or essentially silence.
pub fn is_effectively_silent(samples: &[f32]) -> bool {
    if samples.len() < (SAMPLE_RATE as usize * 180) / 1000 {
        return true;
    }
    is_quiet(samples)
}

/// Whether `samples` are below the level treated as silence, whatever their length.
pub(crate) fn is_quiet(samples: &[f32]) -> bool {
    if samples.is_empty() {
        return true;
    }
    let sum_sq: f64 = samples.iter().map(|&s| (s as f64) * (s as f64)).sum();
    let rms = (sum_sq / samples.len() as f64).sqrt();
    rms < 0.0015
}

/// Apply optional deterministic text cleanup followed by the user's vocabulary rules.
/// Running cleanup first lets custom vocabulary words and aliases have final say.
/// Exact Vocabulary rules always run; fuzzy matching runs on top of them in every
/// mode except `Off`, which stays the escape hatch with exact Vocabulary only.
pub fn apply_post_processing(raw: &str, mode: CleanupMode, vocab: &VocabNormalizer) -> String {
    let exact = match mode {
        CleanupMode::Off => vocab.apply(raw),
        CleanupMode::Fast => vocab.apply(&cleanup_fast(raw)),
    };
    if mode.fuzzy_vocabulary() {
        vocab.apply_fuzzy(&exact)
    } else {
        exact
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HealthResponse {
    pub ok: bool,
    pub service: String,
    pub version: String,
    pub host: String,
    pub engine: String,
    pub model: String,
    pub vocab_words: usize,
    pub vocab_aliases: usize,
    /// Seconds the last model load took; 0 until the model has loaded.
    pub load_s: f64,
    /// Whether the model is in memory right now.
    #[serde(default = "default_true")]
    pub model_loaded: bool,
    /// Minutes without dictation before the server exits to free GPU memory; 0 = never.
    #[serde(default)]
    pub idle_minutes: u64,
}

fn default_true() -> bool {
    true
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TimingsMs {
    pub decode_ms: f64,
    pub infer_ms: f64,
    pub post_ms: f64,
    pub server_total_ms: f64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TranscribeResponse {
    pub text: String,
    pub raw_text: String,
    pub model: String,
    pub audio_duration_ms: u64,
    pub skipped_silence: bool,
    pub timings_ms: TimingsMs,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn camel_case_and_compound_variants() {
        let mut cfg = VocabConfig::default();
        cfg.words = vec![
            "AVAudioEngine".into(),
            "CGEventTap".into(),
            "SwiftUI".into(),
            "WhisperFlow".into(),
            "ClickHouse".into(),
            "Tailscale".into(),
            "Fastmail".into(),
            "Ponder".into(),
            "Parakeet TDT".into(),
            "faster-whisper".into(),
            "whisper.cpp".into(),
            "macOS".into(),
        ];
        cfg.aliases.insert("rtx 2080 t".into(), "RTX 2080 Ti".into());

        let norm = VocabNormalizer::from_config(&cfg);
        let raw = "We should wire up AV audio engine with CG Event Tap in Swift UI, push to ponder, and compare parakeet t d t against whisper flow over tailscale using click house and fastmail on mac os with faster whisper and whisper dot cpp on the RTX 2080 T.";
        let fixed = norm.apply(raw);
        assert_eq!(
            fixed,
            "We should wire up AVAudioEngine with CGEventTap in SwiftUI, push to Ponder, and compare Parakeet TDT against WhisperFlow over Tailscale using ClickHouse and Fastmail on macOS with faster-whisper and whisper.cpp on the RTX 2080 Ti."
        );
    }

    #[test]
    fn silence_detection() {
        let short = vec![0.1f32; 1000];
        assert!(is_effectively_silent(&short));

        let quiet = vec![0.0001f32; 16_000];
        assert!(is_effectively_silent(&quiet));

        let speech = vec![0.05f32; 16_000];
        assert!(!is_effectively_silent(&speech));
    }

    #[test]
    fn pcm16_roundtrip() {
        let raw = [0x00u8, 0x40, 0x00, 0xC0]; // +16384, -16384
        let out = decode_pcm16_le(&raw);
        assert_eq!(out.len(), 2);
        assert!((out[0] - 0.5).abs() < 1e-4);
        assert!((out[1] + 0.5).abs() < 1e-4);
    }

    #[test]
    fn post_processing_runs_cleanup_before_vocab() {
        let mut cfg = VocabConfig::default();
        cfg.words = vec!["T3 Code".into(), "ClickHouse".into()];
        cfg.aliases.insert("pondicor".into(), "ponder-core".into());
        let norm = VocabNormalizer::from_config(&cfg);

        let raw = "Um, let's test T three code with pondicor v zero point two on click house.";
        assert_eq!(
            apply_post_processing(raw, CleanupMode::Off, &norm),
            "Um, let's test T three code with ponder-core v zero point two on ClickHouse."
        );
        assert_eq!(
            apply_post_processing(raw, CleanupMode::Fast, &norm),
            "Let's test T3 Code with ponder-core v0.2 on ClickHouse."
        );
    }
}
