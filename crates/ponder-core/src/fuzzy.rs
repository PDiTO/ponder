//! Conservative fuzzy matching of Vocabulary `words`.
//!
//! After the exact Vocabulary rules have run, a span of 1 to 3 adjacent words
//! that is a near miss of a Vocabulary word is replaced with that word, so
//! `Tailscale` also fixes "tail skale" and `Parakeet` fixes "parakete".
//!
//! A wrong rewrite silently changes what the user said, so every check below is
//! there to say no. A span is rewritten only when all of these hold:
//!
//! 1. Shape. Every word in the span is plain ASCII letters/digits, lowercase or
//!    Capitalised (no `ALLCAPS`, no `camelCase`, no `snake_case`, `dotted.names`,
//!    hyphens or apostrophes), words are separated by spaces only, and there is no
//!    punctuation inside the span. Odd casing or symbols mean the text was spelled
//!    on purpose (or by the exact rules).
//! 2. Not already Vocabulary. No word in the span, and not the joined span, is the
//!    normalised form of any Vocabulary word or alias output. This is how "exact
//!    rules win": anything they produced is a Vocabulary output and is skipped.
//! 3. Same sound. The joined span (lowercase, alphanumerics only) has the same
//!    Soundex code as the Vocabulary word. Soundex keeps the first letter and the
//!    next three consonant classes, so "wonder" (W536) never meets `Ponder` (P536).
//! 4. Small spelling distance. Optimal-string-alignment distance (Levenshtein plus
//!    adjacent swaps) of at most 1 when the longer string has 6 to 11 characters,
//!    at most 2 from 12 characters, and nothing shorter than 6 characters is ever
//!    fuzzy matched. That is a similarity floor of about 0.83, near openWispr's
//!    0.84, but stated as whole edits so short words get no slack at all.
//!    Digits must be identical: "t4 code" never becomes `T3 Code`.
//! 5. Not an inflection. A span that is the Vocabulary word plus an English suffix
//!    (-s, -es, -d, -ed, -ing, -er, -ers, -ly: "tailscales") is left alone, because rewriting it would drop the suffix.
//! 6. Not ordinary English. The joined span must not be a common word (see
//!    `common_words`), and a multi-word span needs at least one word that isn't
//!    common, so two real words ("post grass") are never merged into a term.
//! 7. Unambiguous. If two Vocabulary words are equally close to the same span, it
//!    is left alone.
//!
//! Overlapping hits are resolved by smallest distance, then fewest words, then
//! leftmost position. The replacement is the Vocabulary word with its own casing;
//! punctuation around the span and all other text are kept byte for byte.

use std::collections::HashSet;

use crate::common_words;

/// Longest span, in words, that may be joined into one Vocabulary word.
const MAX_SPAN_WORDS: usize = 3;
/// Shortest normalised length that may be fuzzy matched at all.
const MIN_FUZZY_LEN: usize = 6;
/// From this normalised length on, two edits are allowed instead of one.
const TWO_EDIT_LEN: usize = 12;
/// Suffixes that make a span an inflected form of the term rather than a misspelling.
const INFLECTIONS: &[&str] = &["s", "es", "d", "ed", "ing", "er", "ers", "ly"];

#[derive(Debug, Clone)]
struct Target {
    /// The Vocabulary word as the user wrote it.
    display: String,
    /// Lowercase ASCII letters and digits only.
    norm: String,
    digits: String,
}

#[derive(Debug, Clone, Default)]
pub(crate) struct FuzzyMatcher {
    /// Sorted by Soundex bucket, so each bucket is a contiguous range.
    targets: Vec<Target>,
    /// `targets[bucket_start[k]..bucket_start[k + 1]]` have Soundex key `k` (see
    /// `soundex_key`). A flat table instead of a hash map keeps the per-span cost to
    /// one array read, which matters because every 1-3 word span is looked up.
    bucket_start: Vec<u32>,
    /// Normalised forms of every Vocabulary word and alias output, and of each of their words.
    protected: HashSet<String>,
    max_norm_len: usize,
}

/// Lowercase ASCII letters and digits of `s`, everything else dropped.
pub(crate) fn normalize(s: &str) -> String {
    s.chars()
        .filter(char::is_ascii_alphanumeric)
        .map(|c| c.to_ascii_lowercase())
        .collect()
}

fn max_edits(len: usize) -> usize {
    if len < MIN_FUZZY_LEN {
        0
    } else if len < TWO_EDIT_LEN {
        1
    } else {
        2
    }
}

/// American Soundex of the letters in `s` (digits ignored). `None` if `s` has no letters.
fn soundex(s: &str) -> Option<[u8; 4]> {
    fn code(c: u8) -> u8 {
        match c {
            b'b' | b'f' | b'p' | b'v' => b'1',
            b'c' | b'g' | b'j' | b'k' | b'q' | b's' | b'x' | b'z' => b'2',
            b'd' | b't' => b'3',
            b'l' => b'4',
            b'm' | b'n' => b'5',
            b'r' => b'6',
            _ => b'0',
        }
    }
    let mut letters = s
        .bytes()
        .filter(u8::is_ascii_alphabetic)
        .map(|b| b.to_ascii_lowercase());
    let first = letters.next()?;
    let mut out = [first.to_ascii_uppercase(), b'0', b'0', b'0'];
    let mut n = 1;
    let mut prev = code(first);
    for c in letters {
        let d = code(c);
        if d != b'0' && d != prev {
            out[n] = d;
            n += 1;
            if n == 4 {
                break;
            }
        }
        // 'h' and 'w' don't separate two consonants with the same code; vowels do.
        if c != b'h' && c != b'w' {
            prev = d;
        }
    }
    Some(out)
}

/// Soundex codes are a letter and three digits 0-6, so they index a table of 26 * 7^3.
const SOUNDEX_KEYS: usize = 26 * 7 * 7 * 7;

fn soundex_key(code: [u8; 4]) -> usize {
    (code[0] - b'A') as usize * 343
        + (code[1] - b'0') as usize * 49
        + (code[2] - b'0') as usize * 7
        + (code[3] - b'0') as usize
}

/// Optimal string alignment distance, or `None` once it must exceed `limit`.
fn osa_distance(a: &[u8], b: &[u8], limit: usize) -> Option<usize> {
    if a.len().abs_diff(b.len()) > limit {
        return None;
    }
    let w = b.len() + 1;
    let mut prev2 = vec![0usize; w];
    let mut prev: Vec<usize> = (0..w).collect();
    let mut cur = vec![0usize; w];
    for i in 1..=a.len() {
        cur[0] = i;
        let mut row_min = cur[0];
        for j in 1..=b.len() {
            let cost = usize::from(a[i - 1] != b[j - 1]);
            let mut v = (prev[j] + 1).min(cur[j - 1] + 1).min(prev[j - 1] + cost);
            if i > 1 && j > 1 && a[i - 1] == b[j - 2] && a[i - 2] == b[j - 1] {
                v = v.min(prev2[j - 2] + 1);
            }
            cur[j] = v;
            row_min = row_min.min(v);
        }
        if row_min > limit {
            return None;
        }
        std::mem::swap(&mut prev2, &mut prev);
        std::mem::swap(&mut prev, &mut cur);
    }
    let d = prev[b.len()];
    (d <= limit).then_some(d)
}

/// One whitespace-separated chunk of the text, split into outer punctuation and word.
struct Tok {
    /// Byte range of the word without leading/trailing punctuation.
    word_start: usize,
    word_end: usize,
    has_leading_punct: bool,
    has_trailing_punct: bool,
    /// Whitespace before this chunk contains a newline.
    newline_before: bool,
    /// Passes the shape rule.
    eligible: bool,
}

fn is_outer_punct(c: char) -> bool {
    !c.is_alphanumeric() && c != '_'
}

/// Lowercase or Capitalised ASCII letters/digits, at least one letter.
fn eligible_shape(word: &str) -> bool {
    let b = word.as_bytes();
    !b.is_empty()
        && b.iter().all(u8::is_ascii_alphanumeric)
        && b.iter().any(u8::is_ascii_alphabetic)
        && b[1..].iter().all(|c| !c.is_ascii_uppercase())
}

fn tokenize(text: &str) -> Vec<Tok> {
    let mut toks = Vec::new();
    let mut newline_before = false;
    let mut chunk_start: Option<usize> = None;
    let push = |start: usize, end: usize, newline_before: bool, toks: &mut Vec<Tok>| {
        let chunk = &text[start..end];
        let lead = chunk
            .char_indices()
            .find(|&(_, c)| !is_outer_punct(c))
            .map_or(chunk.len(), |(i, _)| i);
        let trail = chunk[lead..]
            .char_indices()
            .rev()
            .find(|&(_, c)| !is_outer_punct(c))
            .map_or(lead, |(i, c)| lead + i + c.len_utf8());
        toks.push(Tok {
            word_start: start + lead,
            word_end: start + trail,
            has_leading_punct: lead > 0,
            has_trailing_punct: trail < chunk.len(),
            newline_before,
            eligible: eligible_shape(&chunk[lead..trail]),
        });
    };
    for (i, c) in text.char_indices() {
        if c.is_whitespace() {
            if let Some(s) = chunk_start.take() {
                push(s, i, newline_before, &mut toks);
                newline_before = false;
            }
            if c == '\n' || c == '\r' {
                newline_before = true;
            }
        } else if chunk_start.is_none() {
            chunk_start = Some(i);
        }
    }
    if let Some(s) = chunk_start {
        push(s, text.len(), newline_before, &mut toks);
    }
    toks
}

#[derive(Debug, Clone, Copy)]
struct Hit {
    first: usize,
    last: usize,
    target: usize,
    dist: usize,
}

impl FuzzyMatcher {
    /// `words` are the Vocabulary words; `outputs` is every replacement the exact rules
    /// can produce (words and alias values), used to protect their output.
    pub(crate) fn new<'a>(
        words: impl IntoIterator<Item = &'a str>,
        outputs: impl IntoIterator<Item = &'a str>,
    ) -> Self {
        let mut protected = HashSet::new();
        for out in outputs {
            let joined = normalize(out);
            if !joined.is_empty() {
                protected.insert(joined);
            }
            for part in out.split(|c: char| !c.is_ascii_alphanumeric()) {
                let n = normalize(part);
                if !n.is_empty() {
                    protected.insert(n);
                }
            }
        }

        let mut targets: Vec<Target> = Vec::new();
        let mut seen = HashSet::new();
        for word in words {
            let display = word.trim();
            let norm = normalize(display);
            // Acronyms ("CUDA", "ONNX") are distinct from their near misses, so match them exactly only.
            let letters: Vec<char> = display.chars().filter(|c| c.is_alphabetic()).collect();
            let is_acronym = letters.len() >= 2 && letters.iter().all(|c| c.is_uppercase());
            if norm.len() < MIN_FUZZY_LEN || is_acronym || !seen.insert(norm.clone()) {
                continue;
            }
            let digits = norm.chars().filter(char::is_ascii_digit).collect();
            targets.push(Target {
                display: display.to_string(),
                norm,
                digits,
            });
        }

        // Every target has letters (it isn't an acronym and is 6+ alphanumerics, and
        // all-digit words have no Soundex code), so drop the rest and sort by bucket.
        let mut keyed: Vec<(usize, Target)> = targets
            .into_iter()
            .filter_map(|t| Some((soundex_key(soundex(&t.norm)?), t)))
            .collect();
        keyed.sort_by_key(|(k, _)| *k);
        let max_norm_len = keyed.iter().map(|(_, t)| t.norm.len()).max().unwrap_or(0);
        let mut bucket_start = Vec::new();
        if !keyed.is_empty() {
            bucket_start = vec![0u32; SOUNDEX_KEYS + 1];
            for (k, _) in &keyed {
                bucket_start[k + 1] += 1;
            }
            for k in 0..SOUNDEX_KEYS {
                bucket_start[k + 1] += bucket_start[k];
            }
            common_words::preload();
        }

        Self {
            targets: keyed.into_iter().map(|(_, t)| t).collect(),
            bucket_start,
            protected,
            max_norm_len,
        }
    }

    pub(crate) fn target_count(&self) -> usize {
        self.targets.len()
    }

    pub(crate) fn apply(&self, text: &str) -> String {
        if self.targets.is_empty() {
            return text.to_string();
        }
        let toks = tokenize(text);
        let mut hits: Vec<Hit> = Vec::new();
        let mut joined = String::new();

        for first in 0..toks.len() {
            if !toks[first].eligible {
                continue;
            }
            joined.clear();
            for last in first..(first + MAX_SPAN_WORDS).min(toks.len()) {
                let t = &toks[last];
                if !t.eligible {
                    break;
                }
                if last > first {
                    let p = &toks[last - 1];
                    if p.has_trailing_punct || t.has_leading_punct || t.newline_before {
                        break;
                    }
                }
                joined.extend(text[t.word_start..t.word_end].chars().map(|c| c.to_ascii_lowercase()));
                if joined.len() > self.max_norm_len + 2 {
                    break;
                }
                if joined.len() < MIN_FUZZY_LEN {
                    continue;
                }
                let Some(code) = soundex(&joined) else {
                    continue;
                };
                let key = soundex_key(code);
                let bucket = self.bucket_start[key] as usize..self.bucket_start[key + 1] as usize;
                if bucket.is_empty() {
                    continue;
                }
                // Rare from here on: the span sounds like a Vocabulary word.
                let words: Vec<String> = toks[first..=last]
                    .iter()
                    .map(|t| text[t.word_start..t.word_end].to_ascii_lowercase())
                    .collect();
                if self.protected.contains(&joined) || words.iter().any(|w| self.protected.contains(w)) {
                    continue;
                }
                for target in bucket {
                    if let Some(dist) = Self::score(&joined, &self.targets[target]) {
                        if Self::passes_word_checks(&words, &joined) {
                            hits.push(Hit {
                                first,
                                last,
                                target,
                                dist,
                            });
                        }
                    }
                }
            }
        }
        if hits.is_empty() {
            return text.to_string();
        }

        // Drop spans that two different Vocabulary words match equally well.
        let mut ambiguous: HashSet<(usize, usize)> = HashSet::new();
        for a in &hits {
            for b in &hits {
                if a.first == b.first && a.last == b.last && a.target != b.target && a.dist == b.dist {
                    ambiguous.insert((a.first, a.last));
                }
            }
        }
        hits.retain(|h| !ambiguous.contains(&(h.first, h.last)));
        hits.sort_by_key(|h| (h.dist, h.last - h.first, h.first));

        let mut chosen: Vec<Hit> = Vec::new();
        for h in hits {
            if chosen.iter().all(|c| h.last < c.first || h.first > c.last) {
                chosen.push(h);
            }
        }
        chosen.sort_by_key(|h| h.first);

        let mut out = String::with_capacity(text.len() + 16);
        let mut pos = 0;
        for h in chosen {
            let start = toks[h.first].word_start;
            out.push_str(&text[pos..start]);
            out.push_str(&self.targets[h.target].display);
            pos = toks[h.last].word_end;
        }
        out.push_str(&text[pos..]);
        out
    }

    /// Edit distance of `joined` to `target` if it is close enough to count, else `None`.
    fn score(joined: &str, target: &Target) -> Option<usize> {
        let longest = joined.len().max(target.norm.len());
        let limit = max_edits(longest);
        if limit == 0 {
            return None;
        }
        // Inflections of the term itself ("tailscales") would lose their suffix.
        if let Some(suffix) = joined.strip_prefix(target.norm.as_str()) {
            if INFLECTIONS.contains(&suffix) {
                return None;
            }
        }
        if !joined.bytes().filter(u8::is_ascii_digit).eq(target.digits.bytes()) {
            return None;
        }
        // Distance 0 can't happen here: a span equal to a term's normalised form is protected.
        osa_distance(joined.as_bytes(), target.norm.as_bytes(), limit)
    }

    /// The ordinary-English checks, run last because they are the most expensive.
    fn passes_word_checks(words: &[String], joined: &str) -> bool {
        if common_words::is_common(joined) {
            return false;
        }
        words.len() == 1 || words.iter().any(|w| !common_words::is_common(w))
    }
}

#[cfg(test)]
mod unit_tests {
    use super::*;

    #[test]
    fn soundex_codes() {
        assert_eq!(soundex("robert"), Some(*b"R163"));
        assert_eq!(soundex("rupert"), Some(*b"R163"));
        assert_eq!(soundex("ashcraft"), Some(*b"A261"));
        assert_eq!(soundex("tymczak"), Some(*b"T522"));
        assert_eq!(soundex("pfister"), Some(*b"P236"));
        assert_eq!(soundex("tailskale"), soundex("tailscale"));
        assert_ne!(soundex("wonder"), soundex("ponder"));
        assert_eq!(soundex("123"), None);
    }

    #[test]
    fn osa_counts_swaps_as_one_edit() {
        assert_eq!(osa_distance(b"parakete", b"parakeet", 2), Some(1));
        assert_eq!(osa_distance(b"kitten", b"sitting", 3), Some(3));
        assert_eq!(osa_distance(b"kitten", b"sitting", 2), None);
        assert_eq!(osa_distance(b"same", b"same", 0), Some(0));
    }
}

#[cfg(test)]
mod tests;
