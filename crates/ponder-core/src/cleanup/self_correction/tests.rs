use super::super::{cleanup_fast, render_tokens, tokenize};
use super::resolve_self_corrections;

/// The self-correction stage on its own, without the rest of `cleanup_fast`.
fn sc(input: &str) -> String {
    let (tokens, trailing) = tokenize(input);
    render_tokens(&resolve_self_corrections(tokens), &trailing)
}

#[test]
fn value_swaps() {
    let cases = [
        ("Send it Tuesday, no wait, Wednesday.", "Send it Wednesday."),
        ("send it Tuesday, no wait, Wednesday", "send it Wednesday"),
        ("The timeout is thirty seconds, sorry, sixty seconds.", "The timeout is 60 seconds."),
        ("Set the timeout to thirty seconds, no wait, sixty.", "Set the timeout to 60 seconds."),
        ("Let's meet at three pm, no wait, four pm.", "Let's meet at four pm."),
        ("Meet at 3pm, sorry, 4pm.", "Meet at 4pm."),
        ("Meet at 3:30, no wait, 4:15 tomorrow.", "Meet at 4:15 tomorrow."),
        ("Bump it to v zero point two, no wait, v zero point three.", "Bump it to v0.3."),
        ("Use version two, sorry, three.", "Use version 3."),
        ("Pin v0.2.1, no wait, v0.2.2 in the lockfile.", "Pin v0.2.2 in the lockfile."),
        ("Ship it in May, no wait, June.", "Ship it in June."),
        ("Deploy it next Tuesday, no wait, Wednesday.", "Deploy it next Wednesday."),
        ("Tomorrow, no wait, today.", "Today."),
        ("I'll send it next Monday, no wait, today.", "I'll send it today."),
        ("It shipped last Friday, no wait, yesterday.", "It shipped yesterday."),
        ("Let's meet next Monday, no wait, this Monday.", "Let's meet this Monday."),
        ("Let's meet next Monday, no wait, next Monday.", "Let's meet next Monday, no wait, next Monday."),
        ("We need two, actually three.", "We need three."),
        ("Retry five times, or rather ten times.", "Retry 10 times."),
        ("Set it to fifty percent, make that sixty percent.", "Set it to 60%."),
        ("Thirty, no wait, sixty seconds.", "60 seconds."),
        ("It's two, no, three, no, four.", "It's four."),
        ("The port is 8080, sorry, 8081.", "The port is 8081."),
        ("Give it twenty five, I mean thirty five.", "Give it 35."),
        ("Use three options, no, four options.", "Use four options."),
        ("Cap it at two gigabytes, correction, four gigabytes.", "Cap it at 4 gigabytes."),
        ("Send it Tuesday. No, wait, Wednesday.", "Send it Wednesday."),
        ("Send it Tuesday, uh, no wait, Wednesday.", "Send it Wednesday."),
        ("Set it to five, no sorry, six.", "Set it to six."),
        ("Use seven threads, sorry I meant eight threads.", "Use eight threads."),
        ("Run it at nine, wait, no, ten.", "Run it at 10."),
    ];
    for (input, expected) in cases {
        assert_eq!(cleanup_fast(input), expected, "input: {input}");
    }
}

#[test]
fn name_and_anchor_swaps() {
    let cases = [
        ("Use Postgres, no wait, SQLite for the cache.", "Use SQLite for the cache."),
        ("Ask Mark, I mean John.", "Ask John."),
        ("Rename it to fooBar, no wait, bazQux.", "Rename it to bazQux."),
        ("Put it on the shelf, no wait, on the desk.", "Put it on the desk."),
        ("Send it to Bob, no wait, to Alice.", "Send it to Alice."),
        ("Send it to Bob, sorry, to Alice.", "Send it to Alice."),
        ("Deploy it on Tuesday, no, on Wednesday.", "Deploy it on Wednesday."),
        ("Keep it in staging, no wait, in prod.", "Keep it in prod."),
        ("It's in the cache, I mean, in the database.", "It's in the database."),
        (
            "Move it to the staging cluster, or rather to the prod cluster, today.",
            "Move it to the prod cluster, today.",
        ),
        ("(Tuesday, no wait, Wednesday)", "(Wednesday)"),
    ];
    for (input, expected) in cases {
        assert_eq!(cleanup_fast(input), expected, "input: {input}");
    }
}

#[test]
fn restarts() {
    let cases = [
        ("Use Postgres, scratch that, use SQLite.", "Use SQLite."),
        ("Add a retry loop. Scratch that. Remove the retries entirely.", "Remove the retries entirely."),
        ("We need tests. Use Redis, scratch that, use Memcached.", "We need tests. Use Memcached."),
        ("Use Redis. Oh, scratch that, use Memcached instead.", "Use Memcached instead."),
        ("Use Redis, no, scratch that, use Memcached.", "Use Memcached."),
        ("Call it parse. Scratch all that, call it read config.", "Call it read config."),
        ("Make it blue. Strike that. Make it green.", "Make it green."),
        ("First line.\nUse Redis, scratch that, use Postgres.", "First line.\nUse Postgres."),
    ];
    for (input, expected) in cases {
        assert_eq!(cleanup_fast(input), expected, "input: {input}");
    }
}

/// Ordinary uses of every marker, and corrections with no confident alignment.
/// The stage must return them unchanged, marker words included.
#[test]
fn leaves_ordinary_speech_alone() {
    let unchanged = [
        // no wait / wait no
        "I told him no, wait for the build to finish.",
        "No wait times were reported.",
        "There's no wait, the queue is empty.",
        "Don't merge it for now, no, wait for the build.",
        "Wait, no one told me.",
        "Did they wait? No, they left.",
        "Tuesday, no wait list this time.",
        // no no / no sorry / sorry no
        "No, no, that's fine.",
        "We said no, sorry, that's final.",
        "I'm sorry, no, I can't make it.",
        // sorry
        "I'm sorry, Tuesday doesn't work for me.",
        "Sorry, I meant to call you.",
        "Thanks for that, sorry for the noise.",
        "It took five minutes, sorry for the delay.",
        "Ten minutes, sorry, I lost track.",
        "Ask Mark, sorry, John was there too.",
        // no
        "Is it Tuesday? No, Wednesday.",
        "There are five, no more, no less.",
        "Yes, no, maybe, it depends.",
        "Do it on Monday, no, not on Tuesday.",
        "Turn it on, no, on second thought leave it.",
        "Hey John, no, Mark said that.",
        // actually / actually no / no actually
        "I actually like this plan.",
        "Two, actually.",
        "It was fine, actually, that works.",
        "It works on mobile, actually on desktop too.",
        "We tried version two, actually three is fine too.",
        "Is it ready? Actually no, it isn't.",
        "No actually, I think it's fine.",
        // I mean / I meant
        "I mean, it's fine.",
        "It's fine, I mean, it works.",
        "Talk to Mark, I mean, he knows the code.",
        "It's two, I mean, two is plenty.",
        "That's what I meant.",
        "It's fine, I meant to ask about the tests.",
        "I sent it to Bob, I meant to say thanks.",
        // or rather
        "Two or three, or rather a handful.",
        "We could use Redis or rather keep Postgres.",
        // make that
        "Make that change in the config.",
        "Can you make that faster?",
        "Use five threads, make that configurable.",
        // correction / oops
        "Apply the correction, then rerun.",
        "Oops, I broke it.",
        "It crashed, oops, sorry.",
        // scratch that / strike that
        "Scratch that itch.",
        "Then scratch that, and move on.",
        "Use Redis, scratch that.",
        "Scratch that, use Postgres.",
        "For the cache, use Redis, scratch that, use Memcached.",
        "There's a scratch that won't buff out.",
        "Use Redis, scratch that, and also Postgres.",
        "Strike that from the record.",
        "Use Redis,\nscratch that, use Postgres.",
        // Names that are part of a longer name, or not a name at all.
        "Open Visual Studio, no wait, Xcode.",
        "Visual Studio, no wait, Xcode.",
        "Use Postgres, no wait, Visual Studio Code.",
        "Use Redis, no wait. Postgres.",
        // Anchors that aren't parallel, or set phrases.
        "I want to go, no wait, to the store.",
        "Put it on the desk, no, on the other hand, it's fine.",
        "Leave it on hold, no wait, on second thought, drop it.",
        "Send it to Bob, sorry, to be honest I forgot.",
        "Keep it in staging, no, in fact, delete it.",
        "Run it at noon, no, at least once a day.",
        "Ship it by Friday, no wait, by the way, who owns this?",
        "Store it in the cache, no wait, in my opinion we shouldn't.",
        "Put it on the shelf, no wait, on Tuesday.",
        "Don't do that, no, do this instead.",
        // Values that don't align.
        "It costs two thirty, no wait, three.",
        "Send it Tuesday, no wait, Bob.",
        "Thirty seconds, no wait, six options.",
        "Tuesday morning, no wait, Wednesday.",
        "Five, no, five.",
        "Retry five times, no, three tries.",
        "The meeting is at noon, no wait, I forgot.",
        "Thirty seconds, sorry, sixty and then retry.",
        "Use Redis, no wait, I'll do it myself.",
        "I may, sorry, I can't.",
        // The new value runs on into a new clause.
        "Send it Tuesday, no wait, Wednesday is better.",
        "Send it Tuesday, no wait, today is busy.",
        "We need five, no wait, two of them are broken.",
        "Use version two, or rather three is fine too.",
        "Ask Mark, no wait, Bob knows.",
        "Use Postgres, I meant GitHub is down.",
        "Deploy it on Friday, no wait, on Monday we'll know.",
        "Meet at three pm, no wait, five more minutes.",
        "Ask Mark, no wait, Thanks!",
    ];
    for text in unchanged {
        assert_eq!(sc(text), text, "self-correction changed: {text}");
    }
}

/// Real corrections the rules deliberately skip because they can't be told apart
/// from ordinary speech with confidence. Listed so a change in behaviour is noticed.
#[test]
fn known_gaps_are_left_alone() {
    let unchanged = [
        // A weak marker whose new value runs on with a non-unit word.
        "Give it twenty five, I mean thirty five workers.",
        // "to" + a bare noun looks the same as "to" + a verb ("to go").
        "Move it to staging, or rather to prod.",
        // Weak markers need punctuation after them when they also start phrases.
        "Set it to five, no six.",
        // A unit after the new value only counts if it's a measurement unit or repeats
        // the old one, because "three work" can't be told from "eight threads".
        "Use seven, sorry I meant eight threads.",
        // The corrected value runs on into a predicate, which also happens when the
        // words after the marker aren't a correction ("five, no wait, two of them are").
        "Thirty, no wait, sixty seconds is enough.",
        // A time corrected to a bare number: did "pm" carry over?
        "Meet at three pm, no wait, four.",
        // Corrections that restart the whole clause without "scratch that".
        "Send the email, no wait, I'll do it myself.",
        // The words after the two prepositions are different kinds ("the cache" / "memory").
        "It's in the cache, I mean, in memory.",
        // Prepositions are the only anchor words.
        "Turn it on, no wait, turn it off.",
    ];
    for text in unchanged {
        assert_eq!(sc(text), text, "self-correction changed: {text}");
    }
}

#[test]
fn ordinary_paragraph_is_untouched() {
    let text = "Okay, so here's what I need. No, wait for the tests before you merge anything, \
        because the last run was flaky. I actually think the parser is fine, I mean, it handled \
        every case we threw at it. Sorry for the long message, but make that change carefully: \
        the timeout is thirty seconds and the retry count is five. Or rather, check both values \
        in the config first. If something breaks, scratch that branch and start over from main. \
        No one else is touching this code, so take your time, and wait until Tuesday if you need to.";
    assert_eq!(sc(text), text);
}
