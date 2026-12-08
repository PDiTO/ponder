//! Rule-based resolution of explicit spoken self-corrections, e.g.
//! "Send it Tuesday, no wait, Wednesday." -> "Send it Wednesday."
//!
//! A wrong edit silently changes what the user said, so nothing happens on a marker
//! alone: every marker word is also ordinary English ("no, I don't think so",
//! "actually, that works", "wait for the build"). An edit needs a marker *and* one of
//! these alignments, otherwise the text, marker included, is left exactly as it was.
//!
//! 1. Value swap: the words right before the marker and the words right after it are
//!    the same kind of value, and the old one is replaced:
//!    - number: spoken or written, decimals, versions ("v zero point two", "version
//!      two", "v0.2"), times ("3pm", "three thirty pm", "3:30"), optionally followed by
//!      a unit word. A unit on the new side only counts if it is a measurement unit
//!      or repeats the old one ("three options, no, four options"). If both sides
//!      have a unit they must match (singular or plural) or both be time units; if
//!      only the old side has one it must be a measurement unit, and it is kept
//!      ("thirty seconds, sorry, sixty" -> "sixty seconds"). A clock time is never
//!      replaced by a bare number ("three pm, no wait, four": did "pm" carry over?).
//!    - day: weekday, today, tomorrow, tonight, yesterday, optionally after
//!      next/this/last.
//!    - month: January to December ("May" and "March" only when capitalised).
//!    - name: one capitalised word that doesn't start a sentence and isn't an
//!      interjection ("Thanks"), or an identifier with inner capitals, digits, dots or
//!      underscores ("SQLite", "T3", "fooBar"). Only with markers that clearly mean
//!      "I meant" (see `names` below), and never when the name has a capitalised
//!      neighbour, which would make it part of a longer name ("Visual Studio").
//! 2. Repeated anchor: the first word after the marker is a preposition that also
//!    appears at most 3 words before the marker in the same clause ("on Tuesday, no,
//!    on Wednesday", "to Bob, no wait, to Alice"). Everything from that earlier
//!    preposition up to the marker is replaced. The words after both prepositions
//!    must be the same kind (determiner, name, number, date, or ordinary word); two
//!    ordinary words must line up word for word and the new one must close the
//!    clause ("in staging, no wait, in prod."); after "to" an ordinary word is taken
//!    as a verb and refused ("I want to go, no wait, to the store"); set phrases
//!    like "on second thought" or "for now" never count as the new side; and the new
//!    phrase must close its clause within one word of the old phrase's length.
//! 3. Restart: "scratch that", "scratch all that" and "strike that" drop the abandoned
//!    clause, see `try_restart` for the bounds.
//!
//! The new value must close its clause (punctuation or the end of the text right
//! after it, or after its unit). Otherwise the words after the marker are usually a
//! new clause, not a replacement: "Send it Tuesday, no wait, Wednesday is better",
//! "We need five, no wait, two of them are broken". Markers come in two strengths:
//! - Strong markers ("no wait", "or rather", "I meant") are corrections in practice,
//!   so they need no comma before them, and the new value may also run on into a
//!   preposition or time word ("Use Postgres, no wait, SQLite for the cache").
//! - Weak markers ("no", "sorry", "actually", "I mean") are much more often ordinary
//!   speech, so they need a comma before them and no run-on is allowed.
//! Marker words that also start ordinary phrases ("wait for", "sorry about", "no
//! more") must be followed by punctuation to count.
//!
//! The stage runs before filler stripping, so it skips hesitation fillers inside the
//! correction ("Tuesday, uh, no wait, Wednesday") and deletes them with the marker.
//! English only.

use super::{
    Token, capitalize_first_alpha, is_always_digit_unit, is_numeric_dotted_literal,
    is_safe_filler, parse_dotted_sequence, parse_integer, parse_v_prefix_stub,
};

pub(super) fn resolve_self_corrections(tokens: Vec<Token>) -> Vec<Token> {
    let tokens = resolve_restarts(tokens);
    resolve_swaps(tokens)
}

struct Marker {
    words: &'static [&'static str],
    /// No comma is needed before it, and the corrected value may run on into a
    /// preposition or time word.
    strong: bool,
    /// May correct a single name-like word.
    names: bool,
    /// May use the repeated-preposition alignment.
    anchors: bool,
}

const fn strong(words: &'static [&'static str]) -> Marker {
    Marker {
        words,
        strong: true,
        names: true,
        anchors: true,
    }
}

const fn weak(words: &'static [&'static str], names: bool, anchors: bool) -> Marker {
    Marker {
        words,
        strong: false,
        names,
        anchors,
    }
}

/// Longest first, so "no wait" wins over "no".
const MARKERS: &[Marker] = &[
    strong(&["sorry", "i", "meant", "to", "say"]),
    strong(&["i", "meant", "to", "say"]),
    strong(&["i", "mean", "to", "say"]),
    strong(&["actually", "make", "that"]),
    strong(&["sorry", "make", "that"]),
    strong(&["no", "make", "that"]),
    strong(&["sorry", "i", "meant"]),
    strong(&["no", "i", "meant"]),
    strong(&["oops", "i", "meant"]),
    strong(&["sorry", "i", "mean"]),
    strong(&["no", "i", "mean"]),
    strong(&["no", "wait"]),
    strong(&["wait", "no"]),
    strong(&["no", "no"]),
    strong(&["no", "sorry"]),
    strong(&["sorry", "no"]),
    strong(&["or", "rather"]),
    strong(&["make", "that"]),
    strong(&["actually", "no"]),
    strong(&["no", "actually"]),
    strong(&["i", "meant"]),
    weak(&["i", "mean"], true, true),
    weak(&["correction"], true, true),
    weak(&["sorry"], false, true),
    weak(&["oops"], false, true),
    weak(&["no"], false, true),
    // "it works on mobile, actually on desktop too" adds rather than corrects.
    weak(&["actually"], false, false),
];

/// Last marker words that also start ordinary phrases ("wait for", "sorry about",
/// "no more"), so they must be followed by punctuation to count as a marker.
fn needs_punct_after(last_word: &str) -> bool {
    matches!(last_word, "wait" | "sorry" | "no" | "oops")
}

const ANCHORS: &[&str] = &[
    "on", "at", "in", "into", "onto", "to", "for", "from", "by", "with", "without", "before",
    "after", "until", "till", "under", "over", "via", "inside", "outside", "near", "behind",
];

const DETERMINERS: &[&str] = &[
    "the", "a", "an", "my", "our", "your", "his", "her", "their", "its", "this", "that", "these",
    "those", "every", "each",
];

/// Words that may follow a corrected value after a strong marker, because they
/// continue the old sentence: "SQLite for the cache", "4:15 tomorrow". "of" is left
/// out on purpose ("five, no wait, two of them are broken").
const CONTINUATIONS_AFTER_VALUE: &[&str] = &[
    "on", "at", "in", "into", "onto", "to", "for", "from", "by", "with", "without", "before",
    "after", "until", "till", "under", "over", "via", "inside", "outside", "near", "behind",
    "instead", "please", "today", "tomorrow", "tonight", "morning", "afternoon", "evening",
    "night",
];

const DAY_PARTS: &[&str] = &["morning", "afternoon", "evening", "night"];

const TIME_UNITS: &[&str] = &[
    "second", "seconds", "minute", "minutes", "hour", "hours", "day", "days", "week", "weeks",
    "month", "months", "year", "years", "ms", "millisecond", "milliseconds", "sec", "secs", "min",
    "mins",
];

/// Capitalised words that are not names even mid-sentence.
const INTERJECTIONS: &[&str] = &[
    "ok", "okay", "thanks", "thank", "sorry", "please", "yes", "yeah", "yep", "no", "nope",
    "hello", "hi", "hey", "cheers", "great", "perfect", "sure", "right", "well", "oh",
    "anyway", "whatever", "cool", "nice", "wait", "never", "fine", "good", "done",
];

/// Sentence-initial verbs that may precede a corrected name ("Use Postgres, no wait,
/// SQLite"). Any other capitalised word right before a name is taken as part of it.
const LEADING_VERBS: &[&str] = &[
    "use", "ask", "try", "tell", "call", "email", "ping", "message", "pick", "choose", "install",
    "run", "open", "switch", "move", "send", "add", "remove", "replace", "assign", "invite",
    "deploy", "ship", "take", "set", "rename", "import", "upgrade", "migrate", "check", "cc",
];

const RESTART_MARKERS: &[&[&str]] = &[&["scratch", "all", "that"], &["scratch", "that"], &["strike", "that"]];

/// Hesitations that may sit between the abandoned clause and "scratch that".
const RESTART_LEAD_INS: &[&str] = &["no", "oh", "okay", "ok", "wait", "sorry", "actually", "hmm", "well"];

/// Words that continue the abandoned clause instead of starting a new one.
const CONTINUATIONS: &[&str] = &[
    "and", "but", "or", "nor", "so", "because", "which", "who", "whom", "whose", "too", "either",
    "though", "although", "then",
];

/// Most words a restart may delete. Parakeet sometimes misses sentence breaks; a
/// longer "sentence" is likely several, and the user may not mean all of them.
const MAX_RESTART_DELETE: usize = 30;

// ---------------------------------------------------------------------------
// Token helpers

fn is_word(t: &Token, w: &str) -> bool {
    t.leading_punct.is_empty() && t.word.eq_ignore_ascii_case(w)
}

fn lower(t: &Token) -> String {
    t.word.to_ascii_lowercase()
}

/// Punctuation that separates clauses inside a sentence: commas, dashes, ellipses.
fn is_comma_like(p: &str) -> bool {
    !p.is_empty()
        && (p.chars().all(|c| matches!(c, ',' | ';' | ':' | '-' | '–' | '—' | '…'))
            || p.chars().all(|c| c == '.') && p.len() >= 2)
}

fn ends_clause(t: &Token) -> bool {
    t.trailing_punct
        .chars()
        .any(|c| matches!(c, ',' | '.' | '!' | '?' | ';' | ':' | '—' | '–' | '…'))
}

fn is_filler(t: &Token) -> bool {
    is_safe_filler(t, false, false) && (t.trailing_punct.is_empty() || is_comma_like(&t.trailing_punct))
}

fn starts_sentence(t: &[Token], i: usize) -> bool {
    i == 0 || t[i - 1].ends_sentence() || t[i].leading_ws.contains('\n')
}

fn joins(t: &[Token], i: usize) -> bool {
    i + 1 < t.len() && t[i].can_join_next(&t[i + 1])
}

fn skip_fillers(t: &[Token], mut i: usize) -> usize {
    while i < t.len() && is_filler(&t[i]) {
        i += 1;
    }
    i
}

/// First token of the sentence containing `i`.
fn sentence_start(t: &[Token], mut i: usize) -> usize {
    while !starts_sentence(t, i) {
        i -= 1;
    }
    i
}

fn has_inner_upper(w: &str) -> bool {
    w.chars().skip(1).any(char::is_uppercase)
}

// ---------------------------------------------------------------------------
// Values

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Kind {
    Number,
    Day,
    Month,
    Name,
}

#[derive(Debug, Clone, Copy)]
struct Value {
    kind: Kind,
    /// Tokens of "v", "version", "next", "this" or "last" before the core.
    prefix: usize,
    core: usize,
}

impl Value {
    fn len(&self) -> usize {
        self.prefix + self.core
    }
}

/// A clock time: ends in am/pm/o'clock or is written like "3:30".
fn is_time(core: &[Token]) -> bool {
    core.last().is_some_and(|t| {
        let w = t.word.to_ascii_lowercase();
        is_time_suffix(&w) || w.contains(':') || (w.ends_with("am") || w.ends_with("pm")) && w.starts_with(|c: char| c.is_ascii_digit())
    })
}

fn is_time_suffix(w: &str) -> bool {
    matches!(
        w.to_ascii_lowercase().as_str(),
        "am" | "pm" | "a.m" | "p.m" | "o'clock" | "oclock"
    )
}

/// "30", "0.2", "v0.2", "3:30", "3pm", "10:15am".
fn is_number_literal(w: &str) -> bool {
    if w.is_empty() {
        return false;
    }
    if w.bytes().all(|b| b.is_ascii_digit()) || is_numeric_dotted_literal(w) {
        return true;
    }
    if parse_v_prefix_stub(w).is_some() {
        return true;
    }
    let lower = w.to_ascii_lowercase();
    let clock = lower
        .strip_suffix("am")
        .or_else(|| lower.strip_suffix("pm"))
        .unwrap_or(&lower);
    let mut parts = clock.split(':');
    let hours = parts.next().unwrap_or("");
    let minutes = parts.next();
    let digits = |s: &str| !s.is_empty() && s.len() <= 2 && s.bytes().all(|b| b.is_ascii_digit());
    parts.next().is_none()
        && digits(hours)
        && (clock.len() < lower.len() || minutes.is_some())
        && minutes.is_none_or(|m| m.len() == 2 && digits(m))
}

/// Length of the number starting at `t[s]`, including an am/pm/o'clock suffix.
fn number_len(t: &[Token], s: usize) -> Option<usize> {
    let w = &t.get(s)?.word;
    let mut len = if is_number_literal(w) {
        1
    } else if let Some((_, n, _)) = parse_dotted_sequence(t, s, false) {
        n
    } else {
        parse_integer(t, s, false)?.1
    };
    let end = s + len - 1;
    if joins(t, end) && is_time_suffix(&t[end + 1].word) {
        len += 1;
    }
    Some(len)
}

fn day_or_month(t: &Token) -> Option<Kind> {
    match lower(t).as_str() {
        "monday" | "tuesday" | "wednesday" | "thursday" | "friday" | "saturday" | "sunday"
        | "today" | "tomorrow" | "tonight" | "yesterday" => Some(Kind::Day),
        "january" | "february" | "april" | "june" | "july" | "august" | "september"
        | "october" | "november" | "december" => Some(Kind::Month),
        "may" | "march" if t.word.starts_with(|c: char| c.is_uppercase()) => Some(Kind::Month),
        _ => None,
    }
}

/// Days that never follow "next", "this" or "last".
fn is_relative_day(t: &Token) -> bool {
    matches!(lower(t).as_str(), "today" | "tomorrow" | "tonight" | "yesterday")
}

fn is_name_like(t: &Token, at_sentence_start: bool) -> bool {
    let w = t.word.as_str();
    let b = w.as_bytes();
    if b.len() < 2
        || !b[0].is_ascii_alphanumeric()
        || !b[b.len() - 1].is_ascii_alphanumeric()
        || !b.iter().all(|c| c.is_ascii_alphanumeric() || matches!(c, b'.' | b'-' | b'_'))
        || day_or_month(t).is_some()
        || INTERJECTIONS.contains(&w.to_ascii_lowercase().as_str())
    {
        return false;
    }
    let has_digit = b.iter().any(u8::is_ascii_digit);
    let has_alpha = b.iter().any(u8::is_ascii_alphabetic);
    let identifier = has_inner_upper(w) || (has_digit && has_alpha) || w.contains(['.', '_']);
    let proper = b[0].is_ascii_uppercase() && !at_sentence_start;
    identifier || proper
}

fn parse_value(t: &[Token], s: usize) -> Option<Value> {
    let tok = t.get(s)?;
    // An opening bracket or quote may come before a value; nothing else may.
    if !tok.leading_punct.chars().all(|c| matches!(c, '(' | '[' | '"' | '\'' | '“' | '‘')) {
        return None;
    }
    let lw = lower(tok);
    if (tok.word == "v" || tok.word == "V" || lw == "version") && joins(t, s) {
        if let Some(core) = number_len(t, s + 1) {
            return Some(Value {
                kind: Kind::Number,
                prefix: 1,
                core,
            });
        }
    }
    if matches!(lw.as_str(), "next" | "this" | "last") && joins(t, s) {
        if let Some(kind) = day_or_month(&t[s + 1]) {
            return Some(Value { kind, prefix: 1, core: 1 });
        }
    }
    if let Some(core) = number_len(t, s) {
        return Some(Value {
            kind: Kind::Number,
            prefix: 0,
            core,
        });
    }
    if let Some(kind) = day_or_month(tok) {
        return Some(Value { kind, prefix: 0, core: 1 });
    }
    if is_name_like(tok, starts_sentence(t, s)) {
        return Some(Value {
            kind: Kind::Name,
            prefix: 0,
            core: 1,
        });
    }
    None
}

/// The word after `end` if it joins it and could be a unit ("seconds", "options").
fn unit_after(t: &[Token], end: usize) -> Option<usize> {
    let i = end + 1;
    (joins(t, end)
        && t[i].leading_punct.is_empty()
        && t[i].word.chars().all(|c| c.is_ascii_alphabetic()))
    .then_some(i)
}

fn same_unit(a: &Token, b: &Token) -> bool {
    let (a, b) = (lower(a), lower(b));
    a == b || a.strip_suffix('s') == Some(b.as_str()) || b.strip_suffix('s') == Some(a.as_str())
}

fn is_time_unit(t: &Token) -> bool {
    TIME_UNITS.contains(&lower(t).as_str())
}

/// A unit that can be carried over to a bare new number.
fn is_measure_unit(t: &Token) -> bool {
    let l = lower(t);
    is_time_unit(t) || is_always_digit_unit(&l) || matches!(l.as_str(), "percent" | "times")
}

// ---------------------------------------------------------------------------
// Swaps

struct Edit {
    /// Delete `del_start..new_start`; the corrected words start at `new_start`.
    del_start: usize,
    new_start: usize,
    /// Copy the unit token at `.0` to just after token `.1` (the bare new number).
    carry_unit: Option<(usize, usize)>,
}

/// Matches a marker starting at `m`, returning it and the index just past its last word.
fn match_marker(t: &[Token], m: usize) -> Option<(&'static Marker, usize)> {
    'markers: for marker in MARKERS {
        let mut i = m;
        for (k, w) in marker.words.iter().enumerate() {
            if k > 0 {
                i = skip_fillers(t, i);
            }
            let Some(tok) = t.get(i) else {
                continue 'markers;
            };
            if !is_word(tok, w) || (k > 0 && tok.leading_ws.contains('\n')) {
                continue 'markers;
            }
            let last = k + 1 == marker.words.len();
            let p = tok.trailing_punct.as_str();
            let ok = if last {
                if needs_punct_after(w) {
                    is_comma_like(p) || (marker.strong && p == ".")
                } else {
                    p.is_empty() || is_comma_like(p) || (marker.strong && p == ".")
                }
            } else {
                p.is_empty() || p == ","
            };
            if !ok {
                continue 'markers;
            }
            i += 1;
        }
        return Some((marker, i));
    }
    None
}

/// Cheap pre-check so most words skip the marker table.
fn could_start_marker(w: &str) -> bool {
    w.len() <= 10
        && ["sorry", "i", "actually", "no", "oops", "wait", "or", "make", "correction"]
            .iter()
            .any(|m| w.eq_ignore_ascii_case(m))
}

fn resolve_swaps(mut t: Vec<Token>) -> Vec<Token> {
    let mut i = 1;
    while i < t.len() {
        if !could_start_marker(&t[i].word) {
            i += 1;
            continue;
        }
        if let Some(edit) = try_swap(&t, i) {
            i = apply_edit(&mut t, edit);
        }
        i += 1;
    }
    t
}

fn try_swap(t: &[Token], m: usize) -> Option<Edit> {
    let (marker, after) = match_marker(t, m)?;
    let ns = skip_fillers(t, after);
    if ns >= t.len() || t[after..=ns].iter().any(|x| x.leading_ws.contains('\n')) {
        return None;
    }

    // Last word of the old clause, skipping fillers before the marker.
    let mut oe = m - 1;
    while is_filler(&t[oe]) {
        oe = oe.checked_sub(1)?;
    }
    if t[oe + 1..=m].iter().any(|x| x.leading_ws.contains('\n')) {
        return None;
    }
    let gap = t[oe].trailing_punct.as_str();
    let gap_ok = if marker.strong {
        gap.is_empty() || is_comma_like(gap) || gap == "."
    } else {
        is_comma_like(gap)
    };
    if !gap_ok {
        return None;
    }

    // The old value lies within its clause: no punctuation between its words.
    let mut clause_start = oe;
    while clause_start > 0
        && t[clause_start - 1].trailing_punct.is_empty()
        && !t[clause_start].leading_ws.contains('\n')
    {
        clause_start -= 1;
    }

    typed_swap(t, marker, clause_start, oe, ns)
        .or_else(|| marker.anchors.then(|| anchor_swap(t, marker, clause_start, oe, ns)).flatten())
}

/// The old value ending at `oe` (or at `oe - 1` with a unit at `oe`): (start, value, unit).
fn find_old(t: &[Token], clause_start: usize, oe: usize) -> Option<(usize, Value, Option<usize>)> {
    for (end, unit) in [(oe, None), (oe.wrapping_sub(1), Some(oe))] {
        if end == usize::MAX || end < clause_start {
            continue;
        }
        if let Some(u) = unit {
            if unit_after(t, end) != Some(u) {
                continue;
            }
        }
        let bounded = &t[..=end];
        for s in clause_start.max(end.saturating_sub(7))..=end {
            if let Some(v) = parse_value(bounded, s) {
                if s + v.len() - 1 == end {
                    return Some((s, v, unit));
                }
            }
        }
    }
    None
}

fn typed_swap(t: &[Token], marker: &Marker, clause_start: usize, oe: usize, ns: usize) -> Option<Edit> {
    let new = parse_value(t, ns)?;
    let new_end = ns + new.len() - 1;
    let new_unit = unit_after(t, new_end);
    let (os, old, old_unit) = find_old(t, clause_start, oe)?;
    if old.kind != new.kind {
        return None;
    }

    // Nothing number-like may hang off either side ("two thirty, no wait, three").
    if os > 0 && t[os - 1].can_join_next(&t[os]) && number_len(&t[..os], os - 1).is_some() {
        return None;
    }

    // The same value on both sides is a repetition, not a correction.
    let old_core = &t[os + old.prefix..os + old.len()];
    let new_core = &t[ns + new.prefix..=new_end];
    let same_core = old_core.len() == new_core.len()
        && old_core.iter().zip(new_core).all(|(a, b)| a.word.eq_ignore_ascii_case(&b.word));
    // Unless only the qualifier changed: "next Monday, no wait, this Monday".
    let qualifier_changed = matches!(old.kind, Kind::Day | Kind::Month)
        && old.prefix > 0
        && new.prefix > 0
        && !t[os].word.eq_ignore_ascii_case(&t[ns].word);
    if same_core && !qualifier_changed {
        return None;
    }

    // A time can't be corrected to a bare number: "three pm, no wait, four" is unclear.
    if is_time(old_core) && !is_time(new_core) {
        return None;
    }

    // Only real units count as part of the new value: "sixty seconds", not "three is".
    let new_unit = new_unit.filter(|&nu| {
        let matches_old = old_unit.is_some_and(|ou| same_unit(&t[ou], &t[nu]));
        match new.kind {
            Kind::Number => matches_old || is_measure_unit(&t[nu]),
            Kind::Day => matches_old || DAY_PARTS.contains(&lower(&t[nu]).as_str()),
            Kind::Month => matches_old,
            Kind::Name => false,
        }
    });

    let end_ok = |i: usize| i + 1 == t.len() || ends_clause(&t[i]);
    let mut carry_unit = None;
    match old.kind {
        Kind::Name => {
            if !marker.names || old_unit.is_some() || starts_sentence(t, ns) {
                return None;
            }
            // A capitalised neighbour makes it part of a longer name ("Visual Studio").
            if os > 0 && t[os - 1].can_join_next(&t[os]) {
                let prev = &t[os - 1];
                let capitalised = prev.word.starts_with(|c: char| c.is_uppercase());
                let leading_verb = starts_sentence(t, os - 1) && LEADING_VERBS.contains(&lower(prev).as_str());
                if capitalised && !leading_verb {
                    return None;
                }
            }
        }
        Kind::Number => match (old_unit, new_unit) {
            (None, _) => {}
            (Some(ou), Some(nu)) => {
                if !(same_unit(&t[ou], &t[nu]) || (is_time_unit(&t[ou]) && is_time_unit(&t[nu]))) {
                    return None;
                }
            }
            (Some(ou), None) => {
                if !is_measure_unit(&t[ou]) || !end_ok(new_end) {
                    return None;
                }
                carry_unit = Some((ou, new_end));
            }
        },
        Kind::Day | Kind::Month => {
            if let Some(ou) = old_unit {
                if !new_unit.is_some_and(|nu| same_unit(&t[ou], &t[nu])) {
                    return None;
                }
            }
        }
    }

    // The new value must close its clause, or (strong markers only) run on into a
    // preposition or time word. Anything else, like "Wednesday is better" or "two of
    // them are broken", means the words after the marker aren't a replacement value.
    let new_last = new_unit.unwrap_or(new_end);
    let runs_on = marker.strong
        && joins(t, new_last)
        && CONTINUATIONS_AFTER_VALUE.contains(&lower(&t[new_last + 1]).as_str());
    if !end_ok(new_last) && !runs_on {
        return None;
    }

    // Keep the old "v"/"next" when the correction leaves it out ("v two, sorry, three"),
    // unless the new day cannot take it: "next Monday, no wait, today" is "today".
    let keeps_prefix = new.prefix == 0 && !is_relative_day(&t[ns]);
    let del_start = if keeps_prefix { os + old.prefix } else { os };
    Some(Edit {
        del_start,
        new_start: ns,
        carry_unit,
    })
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum AnchorObject {
    Determiner,
    Name,
    Number,
    Date,
    Other,
}

fn anchor_object(t: &[Token], i: usize) -> Option<AnchorObject> {
    let tok = t.get(i)?;
    if !tok.leading_punct.is_empty() {
        return None;
    }
    Some(if DETERMINERS.contains(&lower(tok).as_str()) {
        AnchorObject::Determiner
    } else if number_len(t, i).is_some() {
        AnchorObject::Number
    } else if day_or_month(tok).is_some() {
        AnchorObject::Date
    } else if is_name_like(tok, false) {
        AnchorObject::Name
    } else {
        AnchorObject::Other
    })
}

/// Set phrases that start with an anchor preposition but aren't a place, time or
/// target: "on the desk, no, on the other hand, it's fine" corrects nothing.
const ANCHOR_IDIOMS: &[&[&str]] = &[
    &["on", "second", "thought"], &["on", "the", "other", "hand"], &["on", "the", "contrary"],
    &["on", "top", "of"], &["on", "the", "whole"], &["at", "least"], &["at", "first"],
    &["at", "all"], &["at", "the", "same", "time"], &["at", "once"], &["at", "this", "point"],
    &["in", "fact"], &["in", "general"], &["in", "short"], &["in", "other", "words"],
    &["in", "any", "case"], &["in", "particular"], &["in", "my", "opinion"],
    &["in", "the", "meantime"], &["in", "the", "end"], &["in", "theory"], &["in", "practice"],
    &["in", "addition"], &["by", "the", "way"], &["by", "default"], &["by", "now"],
    &["for", "now"], &["for", "example"], &["for", "instance"], &["for", "sure"],
    &["for", "real"], &["for", "the", "record"], &["for", "what"], &["for", "one"],
    &["after", "all"], &["after", "that"], &["before", "that"], &["with", "that"],
    &["until", "then"], &["over", "time"], &["under", "the", "hood"], &["without", "a", "doubt"],
];

fn starts_idiom(t: &[Token], i: usize) -> bool {
    ANCHOR_IDIOMS.iter().any(|idiom| {
        idiom
            .iter()
            .enumerate()
            .all(|(k, w)| t.get(i + k).is_some_and(|tok| tok.word.eq_ignore_ascii_case(w)))
    })
}

fn anchor_swap(t: &[Token], marker: &Marker, clause_start: usize, oe: usize, ns: usize) -> Option<Edit> {
    let a = &t[ns];
    let al = lower(a);
    if !a.leading_punct.is_empty() || !ANCHORS.contains(&al.as_str()) || !joins(t, ns) || starts_idiom(t, ns) {
        return None;
    }
    // Weak markers need a comma after them too ("sorry for the noise" isn't a correction).
    if !marker.strong && !is_comma_like(&t[ns - 1].trailing_punct) {
        return None;
    }
    let lo = clause_start.max(oe.saturating_sub(3));
    let j = (lo..oe).rev().find(|&j| is_word(&t[j], &al))?;
    let old_len = oe - j + 1;
    if (0..old_len).all(|k| t.get(ns + k).is_some_and(|n| n.word.eq_ignore_ascii_case(&t[j + k].word))) {
        return None;
    }

    // The words after both prepositions must be the same kind of thing.
    let old_obj = anchor_object(&t[..=oe], j + 1)?;
    let new_obj = anchor_object(t, ns + 1)?;
    if old_obj != new_obj {
        return None;
    }
    let end_ok = |k: usize| k + 1 == t.len() || ends_clause(&t[k]);
    match old_obj {
        // "to go" vs "to the store": after "to", an ordinary word is likely a verb.
        AnchorObject::Other if al == "to" => return None,
        // Two ordinary phrases ("in staging" / "in prod") must line up word for word,
        // with the new one closing its clause where the old one did.
        AnchorObject::Other => {
            let new_last = ns + old_len - 1;
            if new_last >= t.len()
                || !end_ok(new_last)
                || (ns..new_last).any(|k| !t[k].trailing_punct.is_empty())
            {
                return None;
            }
        }
        _ => {}
    }
    // The new phrase must close its clause about where the old one did, so the rest of
    // the sentence isn't a new clause ("on Friday, no wait, on Monday we'll know").
    if !(ns..(ns + old_len + 1).min(t.len())).any(end_ok) {
        return None;
    }
    Some(Edit {
        del_start: j,
        new_start: ns,
        carry_unit: None,
    })
}

/// Applies an edit and returns the index of the first corrected token.
fn apply_edit(t: &mut Vec<Token>, edit: Edit) -> usize {
    if let Some((unit, after)) = edit.carry_unit {
        let mut u = t[unit].clone();
        u.leading_ws = " ".to_string();
        u.leading_punct.clear();
        u.trailing_punct = std::mem::take(&mut t[after].trailing_punct);
        t.insert(after + 1, u);
    }
    let at_start = starts_sentence(t, edit.del_start);
    let first = t[edit.del_start].clone();
    t.drain(edit.del_start..edit.new_start);
    let tok = &mut t[edit.del_start];
    tok.leading_ws = first.leading_ws;
    if tok.leading_punct.is_empty() {
        tok.leading_punct = first.leading_punct;
    }
    if at_start && first.word.starts_with(|c: char| c.is_uppercase()) && !has_inner_upper(&tok.word) {
        tok.word = capitalize_first_alpha(&tok.word);
    }
    edit.del_start
}

// ---------------------------------------------------------------------------
// Restarts

fn resolve_restarts(mut t: Vec<Token>) -> Vec<Token> {
    let mut i = 1;
    while i < t.len() {
        let w = &t[i].word;
        if !(w.eq_ignore_ascii_case("scratch") || w.eq_ignore_ascii_case("strike")) {
            i += 1;
            continue;
        }
        if let Some((del_start, new_start)) = try_restart(&t, i) {
            i = apply_edit(
                &mut t,
                Edit {
                    del_start,
                    new_start,
                    carry_unit: None,
                },
            );
        }
        i += 1;
    }
    t
}

/// "scratch that" at `i`. Returns the range to delete as (start, first kept token).
///
/// Bounds, chosen so a deletion never reaches further back than the user can mean:
/// - The marker must form its own clause: punctuation right before it (after optional
///   lead-ins like "no," or "oh,") and right after it. "Scratch that itch" and "then
///   scratch that, and move on" don't qualify.
/// - If the marker follows a comma inside a sentence, it deletes from the start of that
///   sentence, and only if the sentence has no other clause break before the marker.
///   "For the cache, use Redis, scratch that, ..." is ambiguous between dropping "use
///   Redis" and dropping everything, so it is left alone.
/// - If the marker starts a sentence, it deletes exactly the previous sentence.
/// - Never across a newline, and never more than `MAX_RESTART_DELETE` words.
/// - Something must follow that restarts: at least two words, not starting with a
///   continuation like "and" or "but". "Scratch that." at the very end, or at the very
///   start of a dictation (nothing to delete), is left alone.
fn try_restart(t: &[Token], i: usize) -> Option<(usize, usize)> {
    let words = RESTART_MARKERS.iter().find(|ws| {
        ws.iter().enumerate().all(|(k, w)| {
            t.get(i + k).is_some_and(|tok| {
                is_word(tok, w)
                    && (k + 1 == ws.len() || tok.trailing_punct.is_empty())
                    && (k == 0 || !tok.leading_ws.contains('\n'))
            })
        })
    })?;
    let last = i + words.len() - 1;
    let lp = t[last].trailing_punct.as_str();
    if !(is_comma_like(lp) || lp == "." || lp == "!") {
        return None;
    }

    let mut ls = i;
    while ls > 0
        && !t[ls].leading_ws.contains('\n')
        && (RESTART_LEAD_INS.contains(&lower(&t[ls - 1]).as_str()) || is_filler(&t[ls - 1]))
        && t[ls - 1].leading_punct.is_empty()
        && is_comma_like(&t[ls - 1].trailing_punct)
    {
        ls -= 1;
    }
    if ls == 0 || t[ls].leading_ws.contains('\n') {
        return None;
    }
    let b = ls - 1;
    let ss = sentence_start(t, b);
    if t[b].ends_sentence() {
        // The marker starts a sentence: the previous sentence is the abandoned one.
    } else if is_comma_like(&t[b].trailing_punct) {
        if (ss..b).any(|k| !t[k].trailing_punct.is_empty()) {
            return None;
        }
    } else {
        return None;
    }
    if b + 1 - ss > MAX_RESTART_DELETE {
        return None;
    }

    let f = skip_fillers(t, last + 1);
    if f + 1 >= t.len()
        || t[f].leading_ws.contains('\n')
        || !t[f].leading_punct.is_empty()
        || CONTINUATIONS.contains(&lower(&t[f]).as_str())
    {
        return None;
    }
    Some((ss, f))
}

#[cfg(test)]
mod tests;
