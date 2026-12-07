use serde::{Deserialize, Serialize};

mod self_correction;

/// Text post-processing mode applied after ASR and before custom vocabulary rules.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum CleanupMode {
    #[default]
    Off,
    Fast,
}

impl CleanupMode {
    /// Whether near misses of Vocabulary words are fixed too. Off only applies the exact rules.
    pub fn fuzzy_vocabulary(self) -> bool {
        !matches!(self, CleanupMode::Off)
    }
}

#[derive(Debug, Clone)]
struct Token {
    leading_ws: String,
    leading_punct: String,
    word: String,
    trailing_punct: String,
}

impl Token {
    fn can_join_next(&self, next: &Token) -> bool {
        self.trailing_punct.is_empty()
            && next.leading_punct.is_empty()
            && !next.leading_ws.contains('\n')
    }

    fn ends_sentence(&self) -> bool {
        self.trailing_punct
            .chars()
            .any(|c| matches!(c, '.' | '!' | '?'))
    }

    fn ends_with_comma(&self) -> bool {
        self.trailing_punct.ends_with(',')
    }

    fn render(&self, out: &mut String) {
        out.push_str(&self.leading_ws);
        out.push_str(&self.leading_punct);
        out.push_str(&self.word);
        out.push_str(&self.trailing_punct);
    }
}

fn is_outer_punct(c: char) -> bool {
    !c.is_alphanumeric() && c != '_'
}

fn tokenize(input: &str) -> (Vec<Token>, String) {
    let mut tokens = Vec::new();
    let bytes = input.as_bytes();
    let mut i = 0;

    while i < bytes.len() {
        let ws_start = i;
        while i < bytes.len() {
            let ch = input[i..].chars().next().unwrap();
            if ch.is_whitespace() {
                i += ch.len_utf8();
            } else {
                break;
            }
        }
        let leading_ws = input[ws_start..i].to_string();
        if i >= bytes.len() {
            return (tokens, leading_ws);
        }

        let tok_start = i;
        while i < bytes.len() {
            let ch = input[i..].chars().next().unwrap();
            if ch.is_whitespace() {
                break;
            }
            i += ch.len_utf8();
        }
        let raw = &input[tok_start..i];

        // Split leading outer punctuation.
        let mut lead_end = 0;
        for (idx, ch) in raw.char_indices() {
            if is_outer_punct(ch) {
                lead_end = idx + ch.len_utf8();
            } else {
                break;
            }
        }

        // Split trailing outer punctuation.
        let rest = &raw[lead_end..];
        let mut trail_start = rest.len();
        for (idx, ch) in rest.char_indices().rev() {
            if is_outer_punct(ch) {
                trail_start = idx;
            } else {
                break;
            }
        }

        let leading_punct = raw[..lead_end].to_string();
        let word = rest[..trail_start].to_string();
        let trailing_punct = rest[trail_start..].to_string();

        tokens.push(Token {
            leading_ws,
            leading_punct,
            word,
            trailing_punct,
        });
    }

    (tokens, String::new())
}

fn render_tokens(tokens: &[Token], trailing_ws: &str) -> String {
    let mut out = String::new();
    for tok in tokens {
        tok.render(&mut out);
    }
    out.push_str(trailing_ws);
    out.trim().to_string()
}

fn capitalize_first_alpha(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    let mut done = false;
    for ch in s.chars() {
        if !done && ch.is_alphabetic() {
            for up in ch.to_uppercase() {
                out.push(up);
            }
            done = true;
        } else {
            out.push(ch);
        }
    }
    out
}

fn is_all_caps(s: &str) -> bool {
    let mut has_alpha = false;
    for ch in s.chars() {
        if ch.is_alphabetic() {
            has_alpha = true;
            if !ch.is_uppercase() {
                return false;
            }
        }
    }
    has_alpha
}

fn is_safe_filler(tok: &Token, at_sentence_start: bool, prev_ended_with_comma: bool) -> bool {
    if !tok.leading_punct.is_empty() || tok.word.is_empty() {
        return false;
    }
    let w = tok.word.as_str();
    let lower = w.to_ascii_lowercase();

    // Never touch all-caps 2-letter abbreviations like "UM", "HM", "ER".
    if w.len() == 2 && is_all_caps(w) {
        return false;
    }

    match lower.as_str() {
        "um" | "umm" | "ummm" | "uh" | "uhh" | "uhhh" | "uhm" | "erm" | "errm" | "hmm" | "hm" => {
            true
        }
        // Only treat "er" as a filler when clearly set off as a hesitation pause.
        "er" => {
            (at_sentence_start && tok.ends_with_comma())
                || (prev_ended_with_comma && tok.ends_with_comma())
        }
        _ => false,
    }
}

fn keeps_comma_before(next_word_lower: &str) -> bool {
    matches!(
        next_word_lower,
        "and"
            | "but"
            | "so"
            | "or"
            | "yet"
            | "because"
            | "which"
            | "though"
            | "although"
            | "however"
            | "then"
            | "while"
            | "where"
            | "when"
            | "if"
            | "since"
    )
}

fn keeps_comma_after(prev_word_lower: &str) -> bool {
    matches!(
        prev_word_lower,
        "yeah"
            | "yes"
            | "no"
            | "okay"
            | "ok"
            | "well"
            | "right"
            | "sure"
            | "actually"
            | "honestly"
            | "basically"
            | "first"
            | "second"
            | "third"
            | "also"
            | "meanwhile"
            | "otherwise"
            | "anyway"
    )
}

fn strip_fillers(tokens: Vec<Token>) -> Vec<Token> {
    let mut out: Vec<Token> = Vec::with_capacity(tokens.len());
    let mut need_cap = false;
    let mut pending_ws: Option<String> = None;

    let mut i = 0;
    while i < tokens.len() {
        let at_sentence_start = out.is_empty() || out.last().is_some_and(Token::ends_sentence);
        let prev_comma = out.last().is_some_and(Token::ends_with_comma);

        if is_safe_filler(&tokens[i], at_sentence_start, prev_comma) {
            let filler = &tokens[i];
            let has_next = i + 1 < tokens.len();

            if at_sentence_start {
                if pending_ws.is_none() && !out.is_empty() {
                    pending_ws = Some(filler.leading_ws.clone());
                }
                need_cap = true;
            } else if !has_next {
                // Filler at the very end of the transcript: preserve terminal punctuation on previous token.
                if let Some(prev) = out.last_mut() {
                    if filler.ends_sentence() {
                        if prev.ends_with_comma() {
                            prev.trailing_punct.pop();
                        }
                        prev.trailing_punct.push_str(&filler.trailing_punct);
                    } else if prev.ends_with_comma() {
                        prev.trailing_punct.pop();
                    }
                }
            } else {
                // Mid-sentence filler.
                let next_lower = tokens[i + 1].word.to_ascii_lowercase();
                if filler.ends_sentence() {
                    if let Some(prev) = out.last_mut() {
                        if prev.ends_with_comma() {
                            prev.trailing_punct.pop();
                        }
                        prev.trailing_punct.push_str(&filler.trailing_punct);
                    }
                    need_cap = true;
                } else if prev_comma && filler.ends_with_comma() {
                    if let Some(prev) = out.last_mut() {
                        let prev_lower = prev.word.to_ascii_lowercase();
                        if !keeps_comma_before(&next_lower) && !keeps_comma_after(&prev_lower) {
                            prev.trailing_punct.pop();
                        }
                    }
                }
            }

            i += 1;
            continue;
        }

        let mut tok = tokens[i].clone();
        if let Some(ws) = pending_ws.take() {
            tok.leading_ws = ws;
        } else if out.is_empty() {
            tok.leading_ws.clear();
        }
        if need_cap && !tok.word.is_empty() {
            tok.word = capitalize_first_alpha(&tok.word);
            need_cap = false;
        }
        out.push(tok);
        i += 1;
    }

    out
}

fn single_digit_value(word: &str, allow_oh: bool) -> Option<u64> {
    if word.len() == 1 {
        let b = word.as_bytes()[0];
        if b.is_ascii_digit() {
            return Some((b - b'0') as u64);
        }
    }
    match word.to_ascii_lowercase().as_str() {
        "zero" => Some(0),
        "oh" if allow_oh => Some(0),
        "one" => Some(1),
        "two" => Some(2),
        "three" => Some(3),
        "four" => Some(4),
        "five" => Some(5),
        "six" => Some(6),
        "seven" => Some(7),
        "eight" => Some(8),
        "nine" => Some(9),
        _ => None,
    }
}

fn small_word_value(lower: &str, allow_oh: bool) -> Option<u64> {
    match lower {
        "zero" => Some(0),
        "oh" if allow_oh => Some(0),
        "one" => Some(1),
        "two" => Some(2),
        "three" => Some(3),
        "four" => Some(4),
        "five" => Some(5),
        "six" => Some(6),
        "seven" => Some(7),
        "eight" => Some(8),
        "nine" => Some(9),
        "ten" => Some(10),
        "eleven" => Some(11),
        "twelve" => Some(12),
        "thirteen" => Some(13),
        "fourteen" => Some(14),
        "fifteen" => Some(15),
        "sixteen" => Some(16),
        "seventeen" => Some(17),
        "eighteen" => Some(18),
        "nineteen" => Some(19),
        _ => None,
    }
}

fn tens_word_value(lower: &str) -> Option<u64> {
    match lower {
        "twenty" => Some(20),
        "thirty" => Some(30),
        "forty" => Some(40),
        "fifty" => Some(50),
        "sixty" => Some(60),
        "seventy" => Some(70),
        "eighty" => Some(80),
        "ninety" => Some(90),
        _ => None,
    }
}

/// Parse a single token as a 0..99 integer (including hyphenated like "twenty-five" or ASCII digits).
fn parse_single_token_u64(word: &str, allow_oh: bool) -> Option<u64> {
    if !word.is_empty() && word.bytes().all(|b| b.is_ascii_digit()) {
        return word.parse::<u64>().ok();
    }
    let lower = word.to_ascii_lowercase();
    if let Some(v) = small_word_value(&lower, allow_oh) {
        return Some(v);
    }
    if let Some(v) = tens_word_value(&lower) {
        return Some(v);
    }
    if let Some((a, b)) = lower.split_once('-') {
        if let (Some(t), Some(u)) = (tens_word_value(a), small_word_value(b, false)) {
            if (1..=9).contains(&u) {
                return Some(t + u);
            }
        }
    }
    None
}

fn scale_word_value(lower: &str) -> Option<u64> {
    match lower {
        "thousand" => Some(1_000),
        "million" => Some(1_000_000),
        "billion" => Some(1_000_000_000),
        _ => None,
    }
}

/// Parse a spoken/numeric integer starting at `tokens[start]`, returning `(value, tokens_consumed)`.
/// Supports up to billions including `"twenty five"`, `"one hundred and twenty"`,
/// `"six hundred"`, `"one thousand"`, `"two million five hundred thousand"`, `"one million"`.
fn parse_integer(tokens: &[Token], start: usize, allow_oh: bool) -> Option<(u64, usize)> {
    if start >= tokens.len() {
        return None;
    }

    let (mut pending_chunk, mut consumed) = parse_under_1000(tokens, start, allow_oh)?;
    let mut total: u64 = 0;
    let mut last_scale: u64 = u64::MAX;

    loop {
        if !(1..=999).contains(&pending_chunk) {
            break;
        }
        let scale_idx = start + consumed;
        if scale_idx >= tokens.len()
            || !tokens[scale_idx - 1].can_join_next(&tokens[scale_idx])
        {
            break;
        }
        let scale_lower = tokens[scale_idx].word.to_ascii_lowercase();
        let Some(scale) = scale_word_value(&scale_lower) else {
            break;
        };
        if scale >= last_scale {
            break;
        }

        total = total.checked_add(pending_chunk.checked_mul(scale)?)?;
        consumed += 1;
        last_scale = scale;
        pending_chunk = 0;

        // Optional "[and] <under_1000>" after the scale word.
        let mut rem_idx = start + consumed;
        if rem_idx < tokens.len()
            && tokens[rem_idx - 1].can_join_next(&tokens[rem_idx])
            && tokens[rem_idx].word.eq_ignore_ascii_case("and")
        {
            rem_idx += 1;
        }
        if rem_idx < tokens.len() && tokens[rem_idx - 1].can_join_next(&tokens[rem_idx]) {
            if let Some((rem, rem_len)) = parse_under_1000(tokens, rem_idx, false) {
                if rem < 1000 {
                    pending_chunk = rem;
                    consumed = (rem_idx - start) + rem_len;
                    continue;
                }
            }
        }
        break;
    }

    total = total.checked_add(pending_chunk)?;
    Some((total, consumed))
}

fn parse_under_1000(tokens: &[Token], start: usize, allow_oh: bool) -> Option<(u64, usize)> {
    let (mut val, mut consumed) = parse_under_100(tokens, start, allow_oh)?;

    // Check for "<1..9> hundred [and] [<1..99>]".
    if (1..=9).contains(&val) {
        let h_idx = start + consumed;
        if h_idx < tokens.len()
            && tokens[h_idx - 1].can_join_next(&tokens[h_idx])
            && tokens[h_idx].word.eq_ignore_ascii_case("hundred")
        {
            val *= 100;
            consumed += 1;

            let mut rem_idx = start + consumed;
            if rem_idx < tokens.len()
                && tokens[rem_idx - 1].can_join_next(&tokens[rem_idx])
                && tokens[rem_idx].word.eq_ignore_ascii_case("and")
            {
                rem_idx += 1;
            }
            if rem_idx < tokens.len() && tokens[rem_idx - 1].can_join_next(&tokens[rem_idx]) {
                if let Some((rem, rem_len)) = parse_under_100(tokens, rem_idx, false) {
                    if rem < 100 {
                        val += rem;
                        consumed = (rem_idx - start) + rem_len;
                    }
                }
            }
        }
    }

    Some((val, consumed))
}

fn parse_under_100(tokens: &[Token], start: usize, allow_oh: bool) -> Option<(u64, usize)> {
    let w = tokens[start].word.as_str();
    let lower = w.to_ascii_lowercase();

    // Check two-token "<tens> <1..9>".
    if let Some(tens) = tens_word_value(&lower) {
        if start + 1 < tokens.len() && tokens[start].can_join_next(&tokens[start + 1]) {
            let next_lower = tokens[start + 1].word.to_ascii_lowercase();
            if let Some(u) = small_word_value(&next_lower, false) {
                if (1..=9).contains(&u) {
                    return Some((tens + u, 2));
                }
            }
        }
        return Some((tens, 1));
    }

    let v = parse_single_token_u64(w, allow_oh)?;
    Some((v, 1))
}

/// Parse spoken hardware/status/model numbers like:
/// - "twenty eighty" -> 2080, "forty ninety" -> 4090, "ten eighty" -> 1080
/// - "four oh four" -> 404, "five oh two" -> 502
/// - "two fifty six" -> 256, "five twelve" -> 512, "one twenty eight" -> 128
/// Falls back to `parse_integer`.
fn parse_code_number(tokens: &[Token], start: usize) -> Option<(String, usize)> {
    if start >= tokens.len() {
        return None;
    }

    // 1. "<1..9> oh <0..9>" -> "404", "502"
    if start + 2 < tokens.len()
        && tokens[start].can_join_next(&tokens[start + 1])
        && tokens[start + 1].can_join_next(&tokens[start + 2])
    {
        if let Some(d1) = single_digit_value(&tokens[start].word, false) {
            if d1 >= 1 && tokens[start + 1].word.eq_ignore_ascii_case("oh") {
                if let Some(d3) = single_digit_value(&tokens[start + 2].word, true) {
                    return Some((format!("{d1}0{d3}"), 3));
                }
            }
        }
    }

    // 2. "<10..99> <10..99>" -> "2080", "4090", "1080" (spoken pairs like "twenty eighty")
    if let Some((a, a_len)) = parse_under_100(tokens, start, false) {
        if (10..=99).contains(&a) {
            let b_idx = start + a_len;
            if b_idx < tokens.len() && tokens[b_idx - 1].can_join_next(&tokens[b_idx]) {
                if let Some((b, b_len)) = parse_under_100(tokens, b_idx, false) {
                    if (10..=99).contains(&b) {
                        return Some((format!("{a}{b:02}"), a_len + b_len));
                    }
                }
            }
        }
    }

    // 3. "<1..9> <10..99>" -> "256" ("two fifty six"), "512" ("five twelve"), "128" ("one twenty eight")
    if let Some(d1) = single_digit_value(&tokens[start].word, false) {
        if d1 >= 1 && start + 1 < tokens.len() && tokens[start].can_join_next(&tokens[start + 1]) {
            if let Some((b, b_len)) = parse_under_100(tokens, start + 1, false) {
                if (10..=99).contains(&b) {
                    return Some((format!("{d1}{b:02}"), 1 + b_len));
                }
            }
        }
    }

    // 4. General integer (including "two hundred" -> "200", "four" -> "4", "4090" -> "4090").
    let (v, len) = parse_integer(tokens, start, false)?;
    Some((v.to_string(), len))
}

/// Parse digits following a single code letter (e.g. "T three four five six" -> "3456",
/// "P zero one" -> "01", "T three" -> "3", "T twenty eighty" -> "2080").
fn parse_letter_code_digits(tokens: &[Token], start: usize) -> Option<(String, usize)> {
    if start >= tokens.len() {
        return None;
    }

    // 1. Consecutive single-digit words/numerals (2..=8 digits): "three four five six" -> "3456".
    if let Some(d0) = single_digit_value(&tokens[start].word, false) {
        let mut s = d0.to_string();
        let mut len = 1;
        while len < 8 {
            let idx = start + len;
            if idx >= tokens.len() || !tokens[idx - 1].can_join_next(&tokens[idx]) {
                break;
            }
            let w = tokens[idx].word.as_str();
            if w.eq_ignore_ascii_case("one") {
                if let Some(after) = tokens.get(idx + 1) {
                    let after_l = after.word.to_ascii_lowercase();
                    if matches!(
                        after_l.as_str(),
                        "of" | "more" | "other" | "thing" | "time" | "day" | "way"
                    ) {
                        break;
                    }
                }
            }
            if let Some(d) = single_digit_value(w, true) {
                s.push_str(&d.to_string());
                len += 1;
            } else {
                break;
            }
        }
        if len >= 2 {
            return Some((s, len));
        }
    }

    // 2. Pair/hundreds/general code number ("three" -> "3", "twelve" -> "12", "twenty eighty" -> "2080").
    let (code, len) = parse_code_number(tokens, start)?;
    if code.len() <= 6 {
        Some((code, len))
    } else {
        None
    }
}

fn format_prose_number(val: u64) -> String {
    // Keep 2001..=2099 unformatted since spoken "two thousand twenty six" is almost always a year.
    if (2001..=2099).contains(&val) || val < 1_000 {
        return val.to_string();
    }
    let digits = val.to_string();
    let mut out = String::with_capacity(digits.len() + digits.len() / 3);
    for (idx, ch) in digits.chars().enumerate() {
        if idx > 0 && (digits.len() - idx) % 3 == 0 {
            out.push(',');
        }
        out.push(ch);
    }
    out
}

fn span_has_spoken_word(tokens: &[Token], start: usize, end_inclusive: usize) -> bool {
    tokens[start..=end_inclusive]
        .iter()
        .any(|t| !t.word.bytes().all(|b| b.is_ascii_digit()))
}

fn is_numeric_dotted_literal(word: &str) -> bool {
    let mut parts = word.split('.');
    let Some(first) = parts.next() else {
        return false;
    };
    if first.is_empty() || !first.bytes().all(|b| b.is_ascii_digit()) {
        return false;
    }
    let mut count = 1;
    for p in parts {
        if p.is_empty() || !p.bytes().all(|b| b.is_ascii_digit()) {
            return false;
        }
        count += 1;
    }
    count >= 2
}

/// Parse one segment after "point" / "dot".
/// Supports:
/// - consecutive single digits ("one four" -> "14", "zero five" -> "05", "oh five" -> "05")
/// - compound numbers ("twenty five" -> "25", "fourteen" -> "14")
/// - literal digits ("02" -> "02", "2" -> "2")
fn parse_fractional_segment(tokens: &[Token], start: usize) -> Option<(String, usize)> {
    if start >= tokens.len() {
        return None;
    }
    let first_word = tokens[start].word.as_str();

    // Preserve exact digit string if already written as digits (e.g. "05", "20").
    if !first_word.is_empty() && first_word.bytes().all(|b| b.is_ascii_digit()) {
        return Some((first_word.to_string(), 1));
    }

    // If it starts with a single-digit word (zero/oh/one..nine), check if consecutive single-digit
    // words follow (e.g. "three point one four" -> "3.14", "zero point oh five" -> "0.05").
    if let Some(d0) = single_digit_value(first_word, true) {
        let mut s = d0.to_string();
        let mut len = 1;
        while len < 4 {
            let idx = start + len;
            if idx >= tokens.len() || !tokens[idx - 1].can_join_next(&tokens[idx]) {
                break;
            }
            let w = tokens[idx].word.as_str();
            // Avoid consuming "one" when it clearly starts a new noun phrase like "one of", "one more", "one other".
            if w.eq_ignore_ascii_case("one") {
                if let Some(after) = tokens.get(idx + 1) {
                    let after_l = after.word.to_ascii_lowercase();
                    if matches!(
                        after_l.as_str(),
                        "of" | "more" | "other" | "thing" | "time" | "day" | "way"
                    ) {
                        break;
                    }
                }
            }
            if let Some(d) = single_digit_value(w, true) {
                // Only chain another single-digit word if it's a spoken word (or 1-digit numeral).
                s.push_str(&d.to_string());
                len += 1;
            } else {
                break;
            }
        }
        return Some((s, len));
    }

    // Otherwise parse a compound number under 100 (e.g. "twenty five" -> "25", "fourteen" -> "14").
    let (v, len) = parse_under_100(tokens, start, true)?;
    Some((v.to_string(), len))
}

/// Parse a dotted number sequence starting at `tokens[start]`, e.g.:
/// - "zero point two" -> ("0.2", 3, 1 dot)
/// - "zero point two point zero" -> ("0.2.0", 5, 2 dots)
/// - "1.2 point 3" -> ("1.2.3", 3, 2 dots)
/// Returns `(formatted, tokens_consumed, dot_count)` only when at least one `point`/`dot` separator is matched.
fn parse_dotted_sequence(
    tokens: &[Token],
    start: usize,
    allow_dot_word: bool,
) -> Option<(String, usize, usize)> {
    if start >= tokens.len() {
        return None;
    }

    // First segment can be a dotted literal ("0.2") or an integer ("zero", "25", "1").
    let (mut result, mut consumed, mut dots) = if is_numeric_dotted_literal(&tokens[start].word) {
        let d = tokens[start].word.matches('.').count();
        (tokens[start].word.clone(), 1, d)
    } else {
        let (v, len) = parse_integer(tokens, start, false)?;
        (v.to_string(), len, 0)
    };

    let mut matched_separator = false;
    let mut sep_count = 0;

    loop {
        let sep_idx = start + consumed;
        if sep_idx + 1 >= tokens.len() {
            break;
        }
        if !tokens[sep_idx - 1].can_join_next(&tokens[sep_idx]) {
            break;
        }
        let sep_word = tokens[sep_idx].word.to_ascii_lowercase();
        let is_sep = sep_word == "point" || (allow_dot_word && sep_word == "dot");
        if !is_sep {
            break;
        }
        if !tokens[sep_idx].can_join_next(&tokens[sep_idx + 1]) {
            break;
        }

        let Some((seg, seg_len)) = parse_fractional_segment(tokens, sep_idx + 1) else {
            break;
        };

        result.push('.');
        result.push_str(&seg);
        consumed = (sep_idx + 1 - start) + seg_len;
        dots += 1;
        sep_count += 1;
        matched_separator = true;
    }

    if !matched_separator {
        return None;
    }

    // If only "dot" was used (no "point") and we're not in version context, require >= 2 dots
    // (like "0.2.0" or "127.0.0.1").
    let _ = sep_count;
    Some((result, consumed, dots))
}

fn is_single_code_letter(word: &str) -> Option<char> {
    if word.len() != 1 {
        return None;
    }
    let ch = word.chars().next()?;
    if !ch.is_ascii_alphabetic() {
        return None;
    }
    // Exclude valid single-letter English words ("a", "A", "I", "i", "o", "O").
    if matches!(ch, 'a' | 'A' | 'i' | 'I' | 'o' | 'O') {
        return None;
    }
    Some(ch)
}

fn is_spaced_tech_prefix(word: &str) -> bool {
    matches!(
        word,
        "RTX"
            | "GTX"
            | "DDR"
            | "USB"
            | "PCIe"
            | "PCIE"
            | "CUDA"
            | "ARM"
            | "AMD"
            | "CPU"
            | "GPU"
            | "NPU"
            | "TPU"
            | "SSD"
            | "NVMe"
            | "HTTP"
            | "HTTPS"
            | "TLS"
            | "SSL"
            | "SSH"
            | "TCP"
            | "UDP"
            | "IP"
            | "UTF"
            | "SHA"
            | "AES"
            | "HTML"
            | "CSS"
            | "SQL"
            | "API"
            | "SDK"
            | "OS"
            | "macOS"
            | "iOS"
            | "GPT"
            | "Claude"
            | "Opus"
            | "Sonnet"
            | "Haiku"
            | "Gemini"
            | "Qwen"
            | "Llama"
            | "Mistral"
            | "Whisper"
            | "Parakeet"
            | "DeepSeek"
            | "Gemma"
            | "Phi"
            | "PR"
            | "RFC"
            | "PEP"
            | "CVE"
            | "ISO"
            | "IEEE"
            | "Xcode"
            | "Swift"
            | "Rust"
            | "Python"
            | "Node"
            | "Postgres"
            | "Ubuntu"
            | "Debian"
    )
}

fn is_always_digit_unit(lower: &str) -> bool {
    matches!(
        lower,
        "ms" | "millisecond"
            | "milliseconds"
            | "us"
            | "microsecond"
            | "microseconds"
            | "ns"
            | "nanosecond"
            | "nanoseconds"
            | "px"
            | "pt"
            | "pts"
            | "pixel"
            | "pixels"
            | "kb"
            | "mb"
            | "gb"
            | "tb"
            | "pb"
            | "kib"
            | "mib"
            | "gib"
            | "tib"
            | "byte"
            | "bytes"
            | "kilobyte"
            | "kilobytes"
            | "megabyte"
            | "megabytes"
            | "gigabyte"
            | "gigabytes"
            | "terabyte"
            | "terabytes"
            | "hz"
            | "khz"
            | "mhz"
            | "ghz"
            | "hertz"
            | "kilohertz"
            | "megahertz"
            | "gigahertz"
            | "fps"
            | "bps"
            | "kbps"
            | "mbps"
            | "gbps"
            | "dpi"
            | "ppi"
            | "mm"
            | "cm"
            | "km"
            | "kg"
            | "mg"
            | "ml"
            | "watt"
            | "watts"
            | "volt"
            | "volts"
            | "db"
            | "tokens"
    )
}

fn is_number_like_token(tok: &Token) -> bool {
    if tok.word.is_empty() {
        return false;
    }
    if tok.word.bytes().all(|b| b.is_ascii_digit() || b == b'.')
        && tok.word.bytes().any(|b| b.is_ascii_digit())
    {
        return true;
    }
    parse_single_token_u64(&tok.word, false).is_some()
}

/// Check if a token is a prefixed version stub like "v0", "V1", "v0.2".
fn parse_v_prefix_stub(word: &str) -> Option<&str> {
    let rest = word.strip_prefix('v').or_else(|| word.strip_prefix('V'))?;
    if rest.is_empty() {
        return None;
    }
    if rest.bytes().all(|b| b.is_ascii_digit()) || is_numeric_dotted_literal(rest) {
        Some(rest)
    } else {
        None
    }
}

fn merge_range(tokens: &[Token], start: usize, end_inclusive: usize, new_word: String) -> Token {
    Token {
        leading_ws: tokens[start].leading_ws.clone(),
        leading_punct: tokens[start].leading_punct.clone(),
        word: new_word,
        trailing_punct: tokens[end_inclusive].trailing_punct.clone(),
    }
}

fn normalize_structured_tokens(tokens: Vec<Token>) -> Vec<Token> {
    let mut out: Vec<Token> = Vec::with_capacity(tokens.len());
    let mut i = 0;

    while i < tokens.len() {
        // 1a. Prefixed version stub + "point"/"dot" + number: "v0 point 2" -> "v0.2", "V1 point one" -> "v1.1"
        if let Some(num_part) = parse_v_prefix_stub(&tokens[i].word) {
            if i + 2 < tokens.len()
                && tokens[i].can_join_next(&tokens[i + 1])
                && tokens[i + 1].can_join_next(&tokens[i + 2])
                && (tokens[i + 1].word.eq_ignore_ascii_case("point")
                    || tokens[i + 1].word.eq_ignore_ascii_case("dot"))
            {
                // Build a synthetic sequence by parsing remaining segments after num_part.
                let mut version = format!("v{num_part}");
                let mut cur = i + 1;
                let mut matched = false;
                while cur + 1 < tokens.len()
                    && tokens[cur - 1].can_join_next(&tokens[cur])
                    && tokens[cur].can_join_next(&tokens[cur + 1])
                    && (tokens[cur].word.eq_ignore_ascii_case("point")
                        || tokens[cur].word.eq_ignore_ascii_case("dot"))
                {
                    if let Some((seg, seg_len)) = parse_fractional_segment(&tokens, cur + 1) {
                        version.push('.');
                        version.push_str(&seg);
                        cur = cur + 1 + seg_len;
                        matched = true;
                    } else {
                        break;
                    }
                }
                if matched {
                    out.push(merge_range(&tokens, i, cur - 1, version));
                    i = cur;
                    continue;
                }
            }
        }

        // 1b. Standalone "v" / "V" + version number:
        // "v zero point two point zero" -> "v0.2.0"
        // "V one point one" -> "v1.1"
        // "v 0.2.0" -> "v0.2.0"
        // "v two" -> "v2"
        // "V eight" -> "V8"
        if (tokens[i].word == "v" || tokens[i].word == "V")
            && i + 1 < tokens.len()
            && tokens[i].can_join_next(&tokens[i + 1])
        {
            if let Some((dotted, len, _dots)) = parse_dotted_sequence(&tokens, i + 1, true) {
                let end = i + len;
                out.push(merge_range(&tokens, i, end, format!("v{dotted}")));
                i = end + 1;
                continue;
            }
            if is_numeric_dotted_literal(&tokens[i + 1].word) {
                out.push(merge_range(
                    &tokens,
                    i,
                    i + 1,
                    format!("v{}", tokens[i + 1].word),
                ));
                i += 2;
                continue;
            }
            if let Some((n, len)) = parse_under_100(&tokens, i + 1, false) {
                let prefix = if tokens[i].word == "v" { 'v' } else { 'V' };
                let end = i + len;
                out.push(merge_range(&tokens, i, end, format!("{prefix}{n}")));
                i = end + 1;
                continue;
            }
        }

        // 1c. "version" / "Version" + number/dotted version:
        // "version two point one" -> "version 2.1"
        // "Version zero point two point zero" -> "Version 0.2.0"
        // "version two" -> "version 2"
        if tokens[i].word.eq_ignore_ascii_case("version")
            && i + 1 < tokens.len()
            && tokens[i].can_join_next(&tokens[i + 1])
        {
            if let Some((dotted, len, _)) = parse_dotted_sequence(&tokens, i + 1, true) {
                out.push(tokens[i].clone());
                let end = i + len;
                out.push(merge_range(&tokens, i + 1, end, dotted));
                i = end + 1;
                continue;
            }
            if let Some((n, len)) = parse_under_100(&tokens, i + 1, false) {
                out.push(tokens[i].clone());
                let end = i + len;
                out.push(merge_range(&tokens, i + 1, end, n.to_string()));
                i = end + 1;
                continue;
            }
        }

        // 2. Known tech prefixes + number/decimal:
        // "EC two" -> "EC2"
        // "RTX twenty eighty" -> "RTX 2080", "GPT four" -> "GPT 4", "Opus five point five" -> "Opus 5.5"
        if tokens[i].word == "EC"
            && i + 1 < tokens.len()
            && tokens[i].can_join_next(&tokens[i + 1])
        {
            if let Some((n, len)) = parse_under_100(&tokens, i + 1, false) {
                let end = i + len;
                out.push(merge_range(&tokens, i, end, format!("EC{n}")));
                i = end + 1;
                continue;
            }
        }

        if is_spaced_tech_prefix(&tokens[i].word)
            && i + 1 < tokens.len()
            && tokens[i].can_join_next(&tokens[i + 1])
        {
            if let Some((dotted, len, _)) = parse_dotted_sequence(&tokens, i + 1, false) {
                out.push(tokens[i].clone());
                let end = i + len;
                out.push(merge_range(&tokens, i + 1, end, dotted));
                i = end + 1;
                continue;
            }
            if let Some((code_num, len)) = parse_code_number(&tokens, i + 1) {
                out.push(tokens[i].clone());
                let end = i + len;
                out.push(merge_range(&tokens, i + 1, end, code_num));
                i = end + 1;
                continue;
            }
        }

        // 3. Single letter + number -> joined alphanumeric code:
        // "T three" -> "T3", "T three four five six" -> "T3456", "M five Max" -> "M5 Max",
        // "P zero" -> "P0", "S three" -> "S3", "F twelve" -> "F12"
        if let Some(letter) = is_single_code_letter(&tokens[i].word) {
            let is_mul_x = matches!(letter, 'x' | 'X')
                && out.last().is_some_and(is_number_like_token);
            if !is_mul_x
                && i + 1 < tokens.len()
                && tokens[i].can_join_next(&tokens[i + 1])
            {
                let upper = letter.to_ascii_uppercase();
                if let Some((dotted, len, _)) = parse_dotted_sequence(&tokens, i + 1, false) {
                    let end = i + len;
                    out.push(merge_range(&tokens, i, end, format!("{upper}{dotted}")));
                    i = end + 1;
                    continue;
                }
                if let Some((digits, len)) = parse_letter_code_digits(&tokens, i + 1) {
                    let end = i + len;
                    out.push(merge_range(&tokens, i, end, format!("{upper}{digits}")));
                    i = end + 1;
                    continue;
                }
            }
        }

        // 4. Standalone spoken decimals & multi-dot numbers:
        // "zero point two" -> "0.2", "one point five" -> "1.5", "three point one four" -> "3.14",
        // "zero point two point zero" -> "0.2.0", "zero point five percent" -> "0.5%"
        // Guard idiom: "at one point ..." should NOT turn "one point <number>" into "1.<number>".
        let prev_is_at = out
            .last()
            .is_some_and(|t| t.trailing_punct.is_empty() && t.word.eq_ignore_ascii_case("at"));
        let is_at_one_point = prev_is_at && tokens[i].word.eq_ignore_ascii_case("one");

        if !is_at_one_point {
            // Try with "point" only first (1+ dots), or with "dot" if 2+ dots.
            let dotted_match = parse_dotted_sequence(&tokens, i, false).or_else(|| {
                parse_dotted_sequence(&tokens, i, true).filter(|(_, _, dots)| *dots >= 2)
            });

            if let Some((dotted, len, _)) = dotted_match {
                let end = i + len - 1;
                // Check if immediately followed by "percent" -> attach "%".
                if end + 1 < tokens.len()
                    && tokens[end].can_join_next(&tokens[end + 1])
                    && tokens[end + 1].word.eq_ignore_ascii_case("percent")
                {
                    out.push(merge_range(&tokens, i, end + 1, format!("{dotted}%")));
                    i = end + 2;
                    continue;
                }
                out.push(merge_range(&tokens, i, end, dotted));
                i = end + 1;
                continue;
            }
        }

        // 5. Existing dotted literal + "percent": "99.9 percent" -> "99.9%"
        if is_numeric_dotted_literal(&tokens[i].word)
            && i + 1 < tokens.len()
            && tokens[i].can_join_next(&tokens[i + 1])
            && tokens[i + 1].word.eq_ignore_ascii_case("percent")
        {
            out.push(merge_range(&tokens, i, i + 1, format!("{}%", tokens[i].word)));
            i += 2;
            continue;
        }

        // 6a. "a hundred/thousand/million" when followed by "percent" or a technical unit:
        // "a hundred percent" -> "100%", "a hundred milliseconds" -> "100 milliseconds"
        if tokens[i].word.eq_ignore_ascii_case("a")
            && i + 2 < tokens.len()
            && tokens[i].can_join_next(&tokens[i + 1])
            && tokens[i + 1].can_join_next(&tokens[i + 2])
        {
            let scale_val = match tokens[i + 1].word.to_ascii_lowercase().as_str() {
                "hundred" => Some(100u64),
                "thousand" => Some(1_000u64),
                "million" => Some(1_000_000u64),
                _ => None,
            };
            if let Some(val) = scale_val {
                let unit_lower = tokens[i + 2].word.to_ascii_lowercase();
                if unit_lower == "percent" {
                    out.push(merge_range(&tokens, i, i + 2, format!("{val}%")));
                    i += 3;
                    continue;
                }
                if is_always_digit_unit(&unit_lower) {
                    out.push(merge_range(&tokens, i, i + 1, val.to_string()));
                    i += 2;
                    continue;
                }
            }
        }

        // 6b. Spoken integer + "percent", + technical unit, OR standalone >= 10:
        // "fifty percent" -> "50%"
        // "thirty five milliseconds" -> "35 milliseconds"
        // "One hundred and twenty." -> "120."
        // "One hundred, one thousand, one million." -> "100, 1,000, 1,000,000."
        // Small prose numbers 1..9 stay words unless paired with percent or a technical unit.
        if let Some((val, len)) = parse_integer(&tokens, i, false) {
            let end = i + len - 1;
            if end + 1 < tokens.len() && tokens[end].can_join_next(&tokens[end + 1]) {
                let unit_lower = tokens[end + 1].word.to_ascii_lowercase();
                if unit_lower == "percent" {
                    out.push(merge_range(&tokens, i, end + 1, format!("{val}%")));
                    i = end + 2;
                    continue;
                }
                if is_always_digit_unit(&unit_lower) {
                    out.push(merge_range(&tokens, i, end, val.to_string()));
                    i = end + 1;
                    continue;
                }
            }
            if val >= 10 && span_has_spoken_word(&tokens, i, end) {
                out.push(merge_range(&tokens, i, end, format_prose_number(val)));
                i = end + 1;
                continue;
            }
        }

        out.push(tokens[i].clone());
        i += 1;
    }

    out
}

fn polish_spacing(input: &str) -> String {
    let mut out = String::with_capacity(input.len());
    let chars: Vec<char> = input.chars().collect();
    let mut i = 0;

    while i < chars.len() {
        let c = chars[i];
        // Collapse consecutive spaces (but keep newlines intact).
        if c == ' ' {
            while i + 1 < chars.len() && chars[i + 1] == ' ' {
                i += 1;
            }
            // Drop stray space directly before closing punctuation (unless ellipsis "...").
            if let Some(&next) = chars.get(i + 1) {
                let is_ellipsis = next == '.' && chars.get(i + 2) == Some(&'.');
                if !is_ellipsis && matches!(next, ',' | '.' | '?' | '!' | ';' | ':') {
                    i += 1;
                    continue;
                }
            }
            out.push(' ');
        } else {
            out.push(c);
        }
        i += 1;
    }

    out.trim().to_string()
}

/// Fast, deterministic (< 1 ms) cleanup for ASR output:
/// resolves explicit spoken self-corrections ("Tuesday, no wait, Wednesday"),
/// removes safe hesitation fillers and normalizes spoken versions, decimals,
/// alphanumeric codes, percentages, and technical units without altering normal prose.
pub fn cleanup_fast(input: &str) -> String {
    if input.trim().is_empty() {
        return input.trim().to_string();
    }
    let (tokens, trailing_ws) = tokenize(input);
    let tokens = self_correction::resolve_self_corrections(tokens);
    let tokens = strip_fillers(tokens);
    if tokens.is_empty() {
        return String::new();
    }
    let tokens = normalize_structured_tokens(tokens);
    let rendered = render_tokens(&tokens, &trailing_ws);
    polish_spacing(&rendered)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn paul_real_world_examples() {
        assert_eq!(
            cleanup_fast("Okay, let's move on to v zero point two point zero."),
            "Okay, let's move on to v0.2.0."
        );
        assert_eq!(
            cleanup_fast("like zero point two comes up like this, and T three comes up like this"),
            "like 0.2 comes up like this, and T3 comes up like this"
        );
        assert_eq!(
            cleanup_fast("Another example, V one point one."),
            "Another example, v1.1."
        );
        assert_eq!(
            cleanup_fast("I've got like the uh T three code open."),
            "I've got like the T3 code open."
        );
        assert_eq!(
            cleanup_fast("Uh see the screenshot. Um so yeah, you know."),
            "See the screenshot. So yeah, you know."
        );
        assert_eq!(
            cleanup_fast("Can you just um explain to me how this works?"),
            "Can you just explain to me how this works?"
        );
        assert_eq!(
            cleanup_fast("Um I find the speed now great, um, but the quality varies."),
            "I find the speed now great, but the quality varies."
        );
        assert_eq!(
            cleanup_fast("But that will just be off and fast. Um to begin with, default to fast on."),
            "But that will just be off and fast. To begin with, default to fast on."
        );
    }

    #[test]
    fn versions_and_decimals() {
        assert_eq!(cleanup_fast("v zero point two"), "v0.2");
        assert_eq!(cleanup_fast("V zero point two point zero"), "v0.2.0");
        assert_eq!(cleanup_fast("v one point oh"), "v1.0");
        assert_eq!(cleanup_fast("v 0.2.0"), "v0.2.0");
        assert_eq!(cleanup_fast("V 1.1"), "v1.1");
        assert_eq!(cleanup_fast("v0 point two"), "v0.2");
        assert_eq!(cleanup_fast("v zero dot two dot zero"), "v0.2.0");
        assert_eq!(cleanup_fast("version two point one"), "version 2.1");
        assert_eq!(cleanup_fast("Version three point zero point one"), "Version 3.0.1");
        assert_eq!(cleanup_fast("version two"), "version 2");
        assert_eq!(cleanup_fast("three point one four"), "3.14");
        assert_eq!(cleanup_fast("zero point zero five"), "0.05");
        assert_eq!(cleanup_fast("zero point oh five"), "0.05");
        assert_eq!(cleanup_fast("twenty five point five"), "25.5");
        assert_eq!(cleanup_fast("one point five seconds"), "1.5 seconds");
        assert_eq!(cleanup_fast("(v zero point two)"), "(v0.2)");
        assert_eq!(cleanup_fast("zero point two."), "0.2.");
        assert_eq!(cleanup_fast("Um, v one point one is out."), "v1.1 is out.");
    }

    #[test]
    fn alphanumeric_codes_and_tech_prefixes() {
        assert_eq!(cleanup_fast("T three"), "T3");
        assert_eq!(cleanup_fast("T 3"), "T3");
        assert_eq!(cleanup_fast("T three point five"), "T3.5");
        assert_eq!(cleanup_fast("T three four five six."), "T3456.");
        assert_eq!(cleanup_fast("P zero one"), "P01");
        assert_eq!(cleanup_fast("S three oh one"), "S301");
        assert_eq!(cleanup_fast("T twenty eighty"), "T2080");
        assert_eq!(cleanup_fast("t three code"), "T3 code");
        assert_eq!(cleanup_fast("M five Max"), "M5 Max");
        assert_eq!(cleanup_fast("P zero bug"), "P0 bug");
        assert_eq!(cleanup_fast("S three bucket"), "S3 bucket");
        assert_eq!(cleanup_fast("press F twelve"), "press F12");
        assert_eq!(cleanup_fast("H one heading"), "H1 heading");
        assert_eq!(cleanup_fast("Q four earnings"), "Q4 earnings");
        assert_eq!(cleanup_fast("EC two instance"), "EC2 instance");
        assert_eq!(cleanup_fast("V eight engine"), "V8 engine");
        assert_eq!(cleanup_fast("RTX twenty eighty Ti"), "RTX 2080 Ti");
        assert_eq!(cleanup_fast("RTX forty ninety"), "RTX 4090");
        assert_eq!(cleanup_fast("Opus five point five"), "Opus 5.5");
        assert_eq!(cleanup_fast("GPT four"), "GPT 4");
        assert_eq!(cleanup_fast("TLS one point three"), "TLS 1.3");
        assert_eq!(cleanup_fast("HTTP four oh four"), "HTTP 404");
        assert_eq!(cleanup_fast("HTTP two hundred"), "HTTP 200");
        assert_eq!(cleanup_fast("SHA two fifty six"), "SHA 256");
    }

    #[test]
    fn percentages_and_units() {
        assert_eq!(cleanup_fast("fifty percent"), "50%");
        assert_eq!(cleanup_fast("one hundred percent"), "100%");
        assert_eq!(cleanup_fast("zero point five percent"), "0.5%");
        assert_eq!(cleanup_fast("99.9 percent."), "99.9%.");
        assert_eq!(cleanup_fast("thirty five milliseconds"), "35 milliseconds");
        assert_eq!(cleanup_fast("six hundred megabytes"), "600 megabytes");
        assert_eq!(cleanup_fast("three hundred twenty four pixels"), "324 pixels");
        assert_eq!(cleanup_fast("sixteen kilohertz"), "16 kilohertz");
        assert_eq!(cleanup_fast("fifteen seconds"), "15 seconds");
        assert_eq!(cleanup_fast("a fifty percent chance"), "a 50% chance");
        assert_eq!(cleanup_fast("a hundred percent"), "100%");
        assert_eq!(cleanup_fast("a hundred milliseconds"), "100 milliseconds");
    }

    #[test]
    fn standalone_numbers_ten_and_up() {
        assert_eq!(cleanup_fast("One hundred and twenty."), "120.");
        assert_eq!(
            cleanup_fast("One hundred, one thousand, one million."),
            "100, 1,000, 1,000,000."
        );
        assert_eq!(cleanup_fast("Twenty five people showed up."), "25 people showed up.");
        assert_eq!(cleanup_fast("Two thousand five hundred."), "2,500.");
        assert_eq!(cleanup_fast("Two million five hundred thousand."), "2,500,000.");
        assert_eq!(cleanup_fast("In two thousand twenty six."), "In 2026.");
        assert_eq!(cleanup_fast("One point five million users."), "1.5 million users.");
        assert_eq!(cleanup_fast("Listening on port 8765."), "Listening on port 8765.");
        assert_eq!(cleanup_fast("I told you a hundred times."), "I told you a hundred times.");
        assert_eq!(cleanup_fast("It feels like a million years."), "It feels like a million years.");
    }

    #[test]
    fn preserves_normal_prose_and_edge_cases() {
        assert_eq!(
            cleanup_fast("One other minor bug I don't like."),
            "One other minor bug I don't like."
        );
        assert_eq!(
            cleanup_fast("I have a three hour meeting tomorrow."),
            "I have a three hour meeting tomorrow."
        );
        assert_eq!(
            cleanup_fast("Give me one second to check two options."),
            "Give me one second to check two options."
        );
        assert_eq!(
            cleanup_fast("At one point two people walked in."),
            "At one point two people walked in."
        );
        assert_eq!(
            cleanup_fast("Take an umbrella, uh-huh, no error here."),
            "Take an umbrella, uh-huh, no error here."
        );
        assert_eq!(
            cleanup_fast("Oh, I see. Well, like, that makes sense."),
            "Oh, I see. Well, like, that makes sense."
        );
        assert_eq!(
            cleanup_fast("He went to the ER after tea three times."),
            "He went to the ER after tea three times."
        );
        assert_eq!(cleanup_fast("2 x 3 grid"), "2 x 3 grid");
        assert_eq!(cleanup_fast("T, three of them"), "T, three of them");
        assert_eq!(cleanup_fast("Um, uh, let's go."), "Let's go.");
        assert_eq!(cleanup_fast("I thought about it, um."), "I thought about it.");
        assert_eq!(cleanup_fast("We can, um, test it."), "We can test it.");
        assert_eq!(cleanup_fast("Um."), "");
    }
}
