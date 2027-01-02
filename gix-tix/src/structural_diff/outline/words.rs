use gix::diff::blob::{Algorithm, Diff, InternedInput, sources::words};
use unicode_segmentation::UnicodeSegmentation;

use super::{Change, Fragment, Line};

pub(super) fn diff(before: &str, after: &str, omit_delimiters: bool) -> Vec<Line> {
    let mut input = InternedInput::default();
    input.update_before(whole_words(before));
    input.update_after(whole_words(after));
    let mut changes = Diff::compute(Algorithm::Myers, &input);
    changes.postprocess_no_heuristic(&input);
    let mut output = vec![Line {
        change: Change::Modified,
        fragments: Vec::new(),
    }];
    let mut previous = 0;
    for hunk in changes.hunks() {
        append(
            &mut output,
            &input.before[previous..hunk.before.start as usize]
                .iter()
                .map(|token| input.interner[*token])
                .collect::<String>(),
            Change::Context,
        );
        for (tokens, open, close, change) in [
            (
                &input.before[hunk.before.start as usize..hunk.before.end as usize],
                "[-",
                "-]",
                Change::Removed,
            ),
            (
                &input.after[hunk.after.start as usize..hunk.after.end as usize],
                "{+",
                "+}",
                Change::Added,
            ),
        ] {
            if !tokens.is_empty() {
                let text: String = tokens.iter().map(|token| input.interner[*token]).collect();
                if omit_delimiters {
                    append(&mut output, &text, change);
                } else {
                    append(&mut output, &format!("{open}{text}{close}"), change);
                }
            }
        }
        previous = hunk.before.end as usize;
    }
    append(
        &mut output,
        &input.before[previous..]
            .iter()
            .map(|token| input.interner[*token])
            .collect::<String>(),
        Change::Context,
    );
    output
}

/// Split `text` into words, but never within a grapheme.
/// An accent or joiner has no width without its base character, and `ratatui` doesn't draw such fragments.
fn whole_words(text: &str) -> impl Iterator<Item = &str> {
    let mut grapheme_ends = text
        .grapheme_indices(true)
        .map(|(start, grapheme)| start + grapheme.len());
    let (mut start, mut word_end) = (0, 0);
    words(text).filter_map(move |word| {
        word_end += word.len();
        if word_end <= start {
            return None;
        }
        let end = grapheme_ends.find(|end| *end >= word_end)?;
        let whole = &text[start..end];
        start = end;
        Some(whole)
    })
}

fn append(output: &mut Vec<Line>, text: &str, change: Change) {
    for (index, part) in text.split('\n').enumerate() {
        if index != 0 {
            output.push(Line {
                change: Change::Modified,
                fragments: Vec::new(),
            });
        }
        if !part.is_empty() {
            output
                .last_mut()
                .expect("word diffs always start with a row")
                .fragments
                .push(Fragment {
                    change,
                    text: part.to_owned(),
                });
        }
    }
}
