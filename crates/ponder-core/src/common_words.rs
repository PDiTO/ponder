//! Membership test for ordinary English words, used by fuzzy Vocabulary matching
//! so it never rewrites a real word ("wonder" stays "wonder" next to `Ponder`).
//!
//! Sources, both embedded with `include_str!`:
//! - `data/english-words.txt`: SCOWL (Spell Checker Oriented Word Lists) 2020.12.07,
//!   English/American/British words, proper names and contractions up to size 60,
//!   5+ letters (102k words). SCOWL is the list behind most open-source spell
//!   checkers, its licence permits redistribution with its copyright notice
//!   (`data/SCOWL-LICENSE.txt`), and its size levels give "common" a documented
//!   meaning. Size 60 is the size SCOWL recommends for spell checkers. A bigger list
//!   blocks more near misses, which is the safe direction; size 50 still let real words
//!   like "combiner" through, and size 70 costs 45% more for words rarely spoken.
//!   The file is front-coded (see `data/build_english_words.py`): 460 KB instead of 950 KB.
//! - `data/software-words.txt`: our own list of software and chat words SCOWL lacks
//!   ("refactor", "localhost", "kubectl"), so a developer's prose is protected too.
//!
//! The list decodes once per process, on the first `VocabNormalizer::from_config`
//! that has fuzzy targets, into one string buffer plus word offsets, and lookups are
//! a binary search. Lookups only happen for spans that already passed the cheaper
//! phonetic and edit-distance checks, so they are rare.

use std::sync::OnceLock;

const ENGLISH: &str = include_str!("../data/english-words.txt");
const SOFTWARE: &str = include_str!("../data/software-words.txt");

/// Words shorter than this aren't in the list and always count as common.
pub(crate) const MIN_LISTED_LEN: usize = 5;

struct WordList {
    buf: String,
    /// `buf[ends[i - 1]..ends[i]]` is word `i` (with `ends[-1]` = 0), in sorted order.
    ends: Vec<u32>,
}

impl WordList {
    fn load() -> Self {
        let mut words: Vec<String> = Vec::with_capacity(103_000);
        let mut prev = String::new();
        for line in ENGLISH.lines() {
            if line.is_empty() || line.starts_with('#') {
                continue;
            }
            let shared = (line.as_bytes()[0] - b'0') as usize;
            let mut word = String::with_capacity(shared + line.len());
            word.push_str(&prev[..shared.min(prev.len())]);
            word.push_str(&line[1..]);
            prev.clone_from(&word);
            words.push(word);
        }
        for line in SOFTWARE.lines() {
            let w = line.trim();
            if !w.is_empty() && !w.starts_with('#') {
                words.push(w.to_ascii_lowercase());
            }
        }
        words.sort_unstable();
        words.dedup();

        let mut buf = String::with_capacity(words.iter().map(String::len).sum());
        let mut ends = Vec::with_capacity(words.len());
        for w in &words {
            buf.push_str(w);
            ends.push(buf.len() as u32);
        }
        Self { buf, ends }
    }

    fn word(&self, i: usize) -> &str {
        let start = if i == 0 { 0 } else { self.ends[i - 1] as usize };
        &self.buf[start..self.ends[i] as usize]
    }

    fn contains(&self, word: &str) -> bool {
        let (mut lo, mut hi) = (0, self.ends.len());
        while lo < hi {
            let mid = (lo + hi) / 2;
            match self.word(mid).cmp(word) {
                std::cmp::Ordering::Less => lo = mid + 1,
                std::cmp::Ordering::Greater => hi = mid,
                std::cmp::Ordering::Equal => return true,
            }
        }
        false
    }
}

static LIST: OnceLock<WordList> = OnceLock::new();

fn list() -> &'static WordList {
    LIST.get_or_init(WordList::load)
}

/// Decodes the list now so the first dictation doesn't pay for it.
pub(crate) fn preload() {
    list();
}

/// True if `lower` (lowercase ASCII letters and digits) is an ordinary word.
/// Anything shorter than [`MIN_LISTED_LEN`] counts as common.
pub(crate) fn is_common(lower: &str) -> bool {
    lower.len() < MIN_LISTED_LEN || list().contains(lower)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn decodes_and_finds_words() {
        let l = list();
        assert!(l.ends.len() > 100_000, "only {} words", l.ends.len());
        for w in [
            "wonder", "yonder", "candy", "parakeet", "ponder", "hello", "normalise",
            "normalize", "doesnt", "refactor", "localhost", "aachen", "zygote",
        ] {
            assert!(is_common(w), "{w} should be common");
        }
        for w in ["tailskale", "clickhouze", "parakete", "tailscale", "clickhouse"] {
            assert!(!is_common(w), "{w} should not be common");
        }
        assert!(is_common("hand"), "short words always count as common");
    }
}
