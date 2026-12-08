//! Splitting long recordings at pauses before transcription.
//!
//! Parakeet TDT v3 often returns nothing, or unrelated text, for a window that
//! starts in the middle of speech. scriptrs' long-form path cuts audio longer than
//! one model window into a fixed grid of overlapping windows, so every window after
//! the first starts wherever the grid falls, often mid-word. When one of those
//! windows goes quiet, the words it alone covered are lost. Cutting at the quietest
//! moment instead, and transcribing each piece as one window, means every piece
//! starts at a pause, the way a dictation does.
//!
//! A window that starts at a pause can still go quiet partway through, for example
//! after a short gap where a new speaker starts. So when a piece's last word ends
//! well before the piece does and the rest is not silent, the rest is transcribed
//! again from just after that word.

// One piece covering the whole input is a real result here, not a mistyped range.
#![allow(clippy::single_range_in_vec_init)]

use std::ops::Range;

use crate::is_effectively_silent;

/// Energy is measured in 20 ms frames at 16 kHz.
const FRAME: usize = 320;
/// A cut goes in the middle of the quietest 200 ms stretch.
const PAUSE_FRAMES: usize = 10;
/// The shortest last piece a cut may leave. `is_effectively_silent` treats anything
/// under 180 ms as an accidental tap, and the model hears little in less than a second.
const MIN_LAST_PIECE: usize = crate::SAMPLE_RATE as usize;
/// Sample rate the durations below assume.
const SR_F: f64 = crate::SAMPLE_RATE as f64;
/// Audio left after a piece's last word that is worth transcribing again.
const MIN_RETRY_SAMPLES: usize = 2 * crate::SAMPLE_RATE as usize;
/// Gap left after the last word before a retry starts, so its tail is not cut.
const RETRY_GAP_S: f64 = 0.1;
/// Most retries per piece; each one needs the model to have gone quiet again.
const MAX_RETRIES: usize = 3;

/// What the model heard in one piece of audio.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct PieceTranscript {
    pub text: String,
    /// End of the last word, in seconds from the start of the audio passed in, or
    /// None when the model heard no words.
    pub last_word_end_s: Option<f64>,
}

/// Splits `samples` into consecutive pieces of at most `max_piece` samples.
///
/// Audio that fits in one piece is returned whole. Otherwise each cut goes in the
/// middle of the quietest 200 ms in the back half of the span a piece may cover, so
/// pieces start at pauses and no piece is shorter than half of `max_piece`, except
/// possibly the last. The pieces cover every sample, in order, with no overlap.
pub fn split_at_pauses(samples: &[f32], max_piece: usize) -> Vec<Range<usize>> {
    let len = samples.len();
    if len <= max_piece {
        return vec![0..len];
    }
    let max_frames = max_piece / FRAME;
    if max_frames < 2 * PAUSE_FRAMES {
        // Too short to search for a pause; plain fixed cuts.
        let step = max_piece.max(1);
        return (0..len)
            .step_by(step)
            .map(|s| s..(s + step).min(len))
            .collect();
    }

    // prefix[i] is the energy of frames 0..i, so a stretch's energy is one subtraction.
    let mut prefix = Vec::with_capacity(len / FRAME + 2);
    prefix.push(0.0f64);
    for frame in samples.chunks(FRAME) {
        let energy: f64 = frame.iter().map(|&s| f64::from(s) * f64::from(s)).sum();
        prefix.push(prefix.last().unwrap() + energy);
    }
    let stretch = |f: usize| prefix[f + PAUSE_FRAMES] - prefix[f];

    let mut pieces = Vec::new();
    let mut start = 0usize; // always on a frame boundary
    while len - start > max_piece {
        let first = start / FRAME;
        let lo = first + max_frames / 2;
        let latest = first + max_frames - PAUSE_FRAMES;
        // Later wins a tie, so a long silence yields the longest piece.
        let quietest = |hi: usize| {
            (lo..=hi)
                .min_by(|&a, &b| stretch(a).total_cmp(&stretch(b)).then(b.cmp(&a)))
                .expect("lo <= hi because max_frames >= 2 * PAUSE_FRAMES")
        };
        let mut best = quietest(latest);
        // A cut this late can leave a sliver as the last piece, too short to transcribe. If
        // that sliver holds sound, the end of the final word would be lost, so cut earlier
        // and leave the last piece enough audio. A silent sliver is fine where it is.
        let tail = (best + PAUSE_FRAMES / 2) * FRAME;
        if len - tail < MIN_LAST_PIECE && !crate::is_quiet(&samples[tail..]) {
            let last_allowed = (len - MIN_LAST_PIECE.min(len)) / FRAME;
            best = quietest(
                latest
                    .min(last_allowed.saturating_sub(PAUSE_FRAMES / 2))
                    .max(lo),
            );
        }
        let cut = (best + PAUSE_FRAMES / 2) * FRAME;
        pieces.push(start..cut);
        start = cut;
    }
    pieces.push(start..len);
    pieces
}

/// Transcribes `samples` piece by piece, split at pauses as [`split_at_pauses`]
/// does, and joins the pieces' text with spaces.
///
/// Pass the longest audio the model transcribes as one window as `max_piece`, so no
/// piece is cut up again on a fixed grid. Silent pieces are skipped. When the model
/// stops at least 2 s before a piece ends and the rest is not silent, the rest is
/// transcribed again from just after the last word, up to three times per piece.
///
/// Audio that fits in one window is never retried. That is every ordinary dictation,
/// and it gets exactly one model call, as it always has: a take that ends with a few
/// seconds of room noise must not pay for a second call.
pub fn transcribe_in_pieces<E>(
    samples: &[f32],
    max_piece: usize,
    mut transcribe: impl FnMut(&[f32]) -> Result<PieceTranscript, E>,
) -> Result<String, E> {
    let pieces = split_at_pauses(samples, max_piece);
    let retries = if pieces.len() > 1 { MAX_RETRIES } else { 0 };
    let mut texts = Vec::new();
    for piece in pieces {
        let mut start = piece.start;
        for _ in 0..=retries {
            let audio = &samples[start..piece.end];
            if is_effectively_silent(audio) {
                break;
            }
            let heard = transcribe(audio)?;
            let text = heard.text.trim();
            if !text.is_empty() {
                texts.push(text.to_string());
            }
            // No words at all: running the same audio again would hear the same.
            let Some(end_s) = heard.last_word_end_s else {
                break;
            };
            let resume = start + ((end_s + RETRY_GAP_S).max(0.0) * SR_F) as usize;
            if resume >= piece.end
                || piece.end - resume < MIN_RETRY_SAMPLES
                || is_effectively_silent(&samples[resume..piece.end])
            {
                break;
            }
            start = resume;
        }
    }
    Ok(texts.join(" "))
}

#[cfg(test)]
mod tests {
    use super::*;

    const SR: usize = 16_000;

    /// Speech-like audio: a loud tone for each `(start_s, end_s)` span, silence elsewhere.
    fn tone_spans(total_s: f64, spans: &[(f64, f64)]) -> Vec<f32> {
        let mut out = vec![0.0f32; (total_s * SR as f64) as usize];
        for &(a, b) in spans {
            let (a, b) = ((a * SR as f64) as usize, (b * SR as f64) as usize);
            for (i, s) in out[a..b].iter_mut().enumerate() {
                *s = 0.3 * ((i as f32) * 0.07).sin();
            }
        }
        out
    }

    fn assert_covers(pieces: &[Range<usize>], len: usize, max_piece: usize) {
        assert_eq!(pieces.first().unwrap().start, 0);
        assert_eq!(pieces.last().unwrap().end, len);
        for pair in pieces.windows(2) {
            assert_eq!(pair[0].end, pair[1].start, "pieces must be contiguous");
        }
        for p in pieces {
            assert!(!p.is_empty());
            assert!(p.len() <= max_piece, "piece {p:?} longer than {max_piece}");
        }
    }

    #[test]
    fn short_audio_is_one_piece() {
        let audio = vec![0.1f32; 10 * SR];
        assert_eq!(split_at_pauses(&audio, 30 * SR), vec![0..audio.len()]);
        assert_eq!(split_at_pauses(&audio, 10 * SR), vec![0..audio.len()]);
        assert_eq!(split_at_pauses(&[], 30 * SR), vec![0..0]);
    }

    #[test]
    fn cuts_land_in_pauses() {
        // 56 s of "speech" broken by 0.4 s pauses every 7 s, like the LibriSpeech
        // clip that lost 40 words on the server's fixed 30 s window grid.
        let pauses: Vec<f64> = (1..8).map(|k| k as f64 * 7.0).collect();
        let mut spans = Vec::new();
        let mut t = 0.0;
        for &p in &pauses {
            spans.push((t, p));
            t = p + 0.4;
        }
        spans.push((t, 56.0));
        let audio = tone_spans(56.0, &spans);
        let pieces = split_at_pauses(&audio, 30 * SR);
        assert_covers(&pieces, audio.len(), 30 * SR);
        assert!(pieces.len() >= 2);
        for p in &pieces[1..] {
            let at = p.start as f64 / SR as f64;
            assert!(
                pauses.iter().any(|&q| at >= q && at <= q + 0.4),
                "cut at {at:.2}s is not inside a pause"
            );
        }
    }

    #[test]
    fn hour_long_audio_splits_into_bounded_pieces() {
        // One pause every 4.5 s, so every 15 s window has one to cut at.
        let spans: Vec<(f64, f64)> = (0..800)
            .map(|k| (k as f64 * 4.5, k as f64 * 4.5 + 4.2))
            .collect();
        let audio = tone_spans(3600.0, &spans);
        for max_s in [15, 30] {
            let pieces = split_at_pauses(&audio, max_s * SR);
            assert_covers(&pieces, audio.len(), max_s * SR);
            for p in &pieces[..pieces.len() - 1] {
                assert!(p.len() >= max_s * SR / 2 - FRAME);
            }
        }
    }

    #[test]
    fn continuous_audio_still_splits_within_limit() {
        let audio = vec![0.2f32; 95 * SR + 123];
        let pieces = split_at_pauses(&audio, 30 * SR);
        assert_covers(&pieces, audio.len(), 30 * SR);
    }

    #[test]
    fn a_recording_just_over_the_limit_keeps_a_usable_last_piece() {
        // Continuous loud audio a hair over one window. The latest allowed cut used to
        // leave 130 ms, which the silence check then dropped without transcribing.
        for extra_ms in [10, 30, 130, 500, 990] {
            let audio = vec![0.5f32; 30 * SR + extra_ms * SR / 1000];
            let pieces = split_at_pauses(&audio, 30 * SR);
            assert_covers(&pieces, audio.len(), 30 * SR);
            assert_eq!(pieces.len(), 2);
            assert!(
                pieces[1].len() >= MIN_LAST_PIECE,
                "last piece is {} samples",
                pieces[1].len()
            );

            let mut sent = 0;
            transcribe_in_pieces(&audio, 30 * SR, |piece| {
                sent += piece.len();
                Ok::<_, ()>(PieceTranscript {
                    text: "x".into(),
                    last_word_end_s: Some(piece.len() as f64 / SR as f64),
                })
            })
            .unwrap();
            assert_eq!(sent, audio.len(), "every sample reaches the model");
        }
    }

    #[test]
    fn a_silent_sliver_does_not_move_the_cut_into_speech() {
        // Loud to 29.55 s, then silence to 30.04 s. The quietest cut is in that silence and
        // leaves a silent sliver; moving it earlier would split the last word.
        let audio = tone_spans(30.04, &[(0.0, 29.55)]);
        let pieces = split_at_pauses(&audio, 30 * SR);
        assert_covers(&pieces, audio.len(), 30 * SR);
        assert_eq!(pieces.len(), 2);
        let cut_s = pieces[1].start as f64 / SR as f64;
        assert!(cut_s >= 29.55, "cut at {cut_s:.2}s is inside the speech");
    }

    #[test]
    fn tiny_limit_falls_back_to_fixed_cuts() {
        let audio = vec![0.2f32; 1000];
        let pieces = split_at_pauses(&audio, 300);
        assert_covers(&pieces, audio.len(), 300);
        assert_eq!(pieces.len(), 4);
    }

    fn heard(text: &str, last_word_end_s: Option<f64>) -> PieceTranscript {
        PieceTranscript {
            text: text.to_string(),
            last_word_end_s,
        }
    }

    #[test]
    fn transcribes_every_piece_in_order_and_skips_silence() {
        // Speech, 25 s of silence, speech: the silent middle piece is never sent.
        let audio = tone_spans(70.0, &[(0.0, 25.0), (50.0, 70.0)]);
        let pieces = split_at_pauses(&audio, 30 * SR);
        assert_eq!(pieces.len(), 3);
        let mut seen = Vec::new();
        let text = transcribe_in_pieces(&audio, 30 * SR, |piece| {
            seen.push(piece.len());
            // Every word heard, up to the end of the speech in the piece.
            let speech_s = if seen.len() == 1 { 25.0 } else { 20.0 };
            Ok::<_, ()>(heard(&format!(" piece{} ", seen.len()), Some(speech_s)))
        })
        .unwrap();
        assert_eq!(seen, vec![pieces[0].len(), pieces[2].len()]);
        assert_eq!(text, "piece1 piece2");
    }

    #[test]
    fn single_piece_is_passed_through_whole() {
        let audio = tone_spans(5.0, &[(0.0, 5.0)]);
        let text = transcribe_in_pieces(&audio, 30 * SR, |piece| {
            assert_eq!(piece.len(), 5 * SR);
            Ok::<_, ()>(heard("  hello ", Some(4.9)))
        })
        .unwrap();
        assert_eq!(text, "hello");
    }

    #[test]
    fn model_going_quiet_mid_piece_is_retried_after_the_last_word() {
        // 50 s of speech with one pause at 28 s, so two pieces. In the first, the model
        // stops after the word ending at 12 s, like the window that lost a new speaker's
        // sentence in a 60 min file.
        let audio = tone_spans(50.0, &[(0.0, 28.0), (28.4, 50.0)]);
        let pieces = split_at_pauses(&audio, 30 * SR);
        assert_eq!(pieces.len(), 2);
        let mut calls = Vec::new();
        let text = transcribe_in_pieces(&audio, 30 * SR, |piece| {
            calls.push(piece.len());
            let to_the_end = Some(piece.len() as f64 / SR as f64 - 0.2);
            Ok::<_, ()>(match calls.len() {
                1 => heard("first half.", Some(12.0)),
                2 => heard("second half.", to_the_end),
                _ => heard("next piece.", to_the_end),
            })
        })
        .unwrap();
        assert_eq!(text, "first half. second half. next piece.");
        let resumed_at = ((12.0 + RETRY_GAP_S) * SR as f64) as usize;
        assert_eq!(
            calls,
            vec![
                pieces[0].len(),
                pieces[0].len() - resumed_at,
                pieces[1].len()
            ]
        );
    }

    #[test]
    fn audio_that_fits_one_window_gets_exactly_one_call() {
        // An ordinary dictation: the last word ends 6 s before the key is released and
        // the tail is not silent (room noise). No second call, whatever the model heard.
        let audio = tone_spans(20.0, &[(0.0, 20.0)]);
        let mut calls = 0;
        let text = transcribe_in_pieces(&audio, 30 * SR, |_| {
            calls += 1;
            Ok::<_, ()>(heard("what I said", Some(14.0)))
        })
        .unwrap();
        assert_eq!((calls, text.as_str()), (1, "what I said"));
    }

    #[test]
    fn no_retry_when_only_silence_or_a_short_tail_follows() {
        // Speech ends at 10 s; the model heard all of it. 5 s of silence follows.
        let audio = tone_spans(15.0, &[(0.0, 10.0)]);
        let mut calls = 0;
        transcribe_in_pieces(&audio, 30 * SR, |_| {
            calls += 1;
            Ok::<_, ()>(heard("all of it", Some(10.0)))
        })
        .unwrap();
        assert_eq!(calls, 1);

        // Speech to the end, but the last word ends 1.5 s before it: too little to retry.
        let audio = tone_spans(15.0, &[(0.0, 15.0)]);
        let mut calls = 0;
        transcribe_in_pieces(&audio, 30 * SR, |_| {
            calls += 1;
            Ok::<_, ()>(heard("nearly all", Some(13.5)))
        })
        .unwrap();
        assert_eq!(calls, 1);
    }

    #[test]
    fn retries_are_capped_and_stop_when_nothing_is_heard() {
        let audio = tone_spans(50.0, &[(0.0, 28.0), (28.4, 50.0)]);
        assert_eq!(split_at_pauses(&audio, 30 * SR).len(), 2);
        // The model always hears one word and stops 0.5 s in, in both pieces.
        let mut calls = 0;
        transcribe_in_pieces(&audio, 30 * SR, |_| {
            calls += 1;
            Ok::<_, ()>(heard("word", Some(0.5)))
        })
        .unwrap();
        assert_eq!(calls, 2 * (1 + MAX_RETRIES));

        // The model hears nothing: the same audio is not sent again.
        let mut calls = 0;
        let text = transcribe_in_pieces(&audio, 30 * SR, |_| {
            calls += 1;
            Ok::<_, ()>(heard("", None))
        })
        .unwrap();
        assert_eq!((calls, text.as_str()), (2, ""));
    }

    #[test]
    fn errors_stop_transcription() {
        let audio = tone_spans(70.0, &[(0.0, 70.0)]);
        let mut calls = 0;
        let result = transcribe_in_pieces(&audio, 30 * SR, |piece| {
            calls += 1;
            if calls == 2 {
                Err("boom")
            } else {
                Ok(heard("x", Some(piece.len() as f64 / SR as f64)))
            }
        });
        assert_eq!(result, Err("boom"));
        assert_eq!(calls, 2);
    }
}
