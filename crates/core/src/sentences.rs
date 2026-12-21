// Merge Unicode sentence boundaries after common titles and initials.
// Operate within a reading block so paragraph boundaries remain intact.
use unicode_segmentation::UnicodeSegmentation;

fn last_word(text: &str) -> &str {
    text.split_whitespace()
        .last()
        .unwrap_or("")
        .trim_start_matches(['"', '“', '«', '(', '—', '–'])
}

fn continues(text: &str, next: &str, lang: &str) -> bool {
    let word = last_word(text);
    let Some(stem) = word.strip_suffix('.') else {
        return false;
    };
    let next = next
        .trim_start()
        .trim_start_matches(['"', '“', '«', '(', '—', '–']);
    let Some(first) = next.chars().next() else {
        return false;
    };
    if !first.is_alphabetic() {
        return false;
    }
    let initial =
        stem.chars().count() == 1 && stem.chars().next().is_some_and(|c| c.is_uppercase());
    // A standalone numeral or initial can itself be a heading or answer.
    if initial {
        if stem == "I" && lang.eq_ignore_ascii_case("en") {
            let previous = text.split_whitespace().rev().nth(1).unwrap_or("");
            return first.is_uppercase()
                && (next.chars().nth(1) == Some('.')
                    || (previous.chars().count() == 2 && previous.ends_with('.')));
        }
        if stem == "M" && lang.eq_ignore_ascii_case("fr") {
            return first.is_uppercase() || next.starts_with("de ");
        }
        let numeral = matches!(stem, "I" | "V" | "X" | "L" | "C" | "D" | "M");
        return first.is_uppercase()
            && (!numeral
                || text.split_whitespace().count() > 1
                || next.chars().nth(1) == Some('.'));
    }
    let lower = stem.to_lowercase();
    let title = matches!(
        lower.as_str(),
        "mr" | "mrs"
            | "ms"
            | "dr"
            | "prof"
            | "rev"
            | "m"
            | "mme"
            | "mlle"
            | "mons"
            | "herr"
            | "frau"
            | "sr"
            | "sra"
            | "г-н"
            | "гр"
            | "тов"
    );
    if title {
        return true;
    }
    // Russian multiword abbreviations, including the first half of the pair.
    let lower_text = text.trim_end().to_lowercase();
    (lower == "т" && (next.starts_with("е.") || next.starts_with("д.") || next.starts_with("п.")))
        || (matches!(lower.as_str(), "е" | "д" | "п")
            && ["т. е.", "т. д.", "т. п."]
                .iter()
                .any(|suffix| lower_text.ends_with(suffix))
            && first.is_lowercase())
}

// Unicode can keep several Russian dialogue turns in one sentence.
// Require both a finished quotation and a new one. A dash alone often
// introduces the narrator or resumes the same speaker's sentence.
fn quoted_turns<'a>(sentence: &'a str, result: &mut Vec<&'a str>) {
    let mut start = 0;
    for (offset, dash) in sentence.match_indices(['—', '–']) {
        let before = sentence[start..offset].trim_end();
        let after = sentence[offset + dash.len()..].trim_start();
        if !after.starts_with('«') {
            continue;
        }
        let terminal = ['.', '!', '?', '…'];
        if before
            .strip_suffix('»')
            .is_some_and(|s| s.ends_with(terminal))
            || (before.ends_with(terminal) && before.trim_end_matches(terminal).ends_with('»'))
        {
            result.push(before);
            start = offset;
        }
    }
    result.push(&sentence[start..]);
}

pub(super) fn split<'a>(text: &'a str, language: &str) -> Vec<&'a str> {
    let lang = language.split(['-', '_']).next().unwrap_or_default();
    let mut result = Vec::new();
    let mut start = 0;
    for (offset, part) in text.split_sentence_bound_indices() {
        let end = offset + part.len();
        if end < text.len() && continues(&text[start..end], &text[end..], lang) {
            continue;
        }
        let sentence = text[start..end].trim();
        if lang.eq_ignore_ascii_case("ru") && sentence.contains('»') {
            quoted_turns(sentence, &mut result);
        } else if !sentence.is_empty() {
            result.push(sentence);
        }
        start = end;
    }
    result
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn splits_quoted_turns_without_detaching_attribution() {
        let turns = [
            "«Что это, мой батюшка? — сказала ему жена. — Кушанье подано».",
            "— «Я был занят, — отвечал он, — солдат учил!»",
            "— «И, полно! — возразила она. — Садись за стол».",
        ];
        let text = turns.join(" ");
        assert_eq!(split(&text, "ru-RU"), turns);
        assert_eq!(split("«Куда?» – «Домой».", "ru"), ["«Куда?»", "– «Домой»."]);
        assert_eq!(split("«Ну…» — «Да?»", "ru"), ["«Ну…»", "— «Да?»"]);
    }

    #[test]
    fn leaves_quoted_comparisons_and_speech_tags_intact() {
        for text in [
            "«Война» — «мир»",
            "«Куда?» — спросил он.",
            "«Нет, — ответил он, — я останусь».",
        ] {
            assert_eq!(split(text, "ru"), [text]);
        }
        assert_eq!(split("«Oui!» — «Non!»", "fr"), ["«Oui!» — «Non!»"]);
    }

    #[test]
    fn joins_titles_and_initials() {
        for text in [
            "Though Mlle. Blanche was beautiful. She smiled.",
            "С А. И. Швабриным я виделся каждый день. Потом ушёл.",
            "J. A. T. Lloyd wrote the book. Next came a letter.",
            "Mr. Bennet spoke. Mrs. Bennet listened.",
            "Dr. Smith arrived. He sat down.",
        ] {
            let parts = split(text, "en");
            assert_eq!(parts.len(), 2, "{text}: {parts:?}");
            assert_eq!(parts.join(" "), text);
        }
    }
    #[test]
    fn distinguishes_pronouns_titles_and_initials() {
        assert_eq!(
            split("Neither am I. However, Paul, I agree.", "en-GB"),
            ["Neither am I.", "However, Paul, I agree."]
        );
        assert_eq!(
            split("M. Homais arrive. Il entre.", "fr"),
            ["M. Homais arrive.", "Il entre."]
        );
        assert_eq!(split("J. I. Smith came.", "en"), ["J. I. Smith came."]);
    }
    #[test]
    fn preserves_real_boundaries() {
        for text in [
            "He left. She stayed.",
            "— Нет! — сказал он. Потом ушёл.",
            "The answer was no. Another day passed.",
        ] {
            assert_eq!(split(text, "en").len(), 2, "{text}");
        }
        assert_eq!(split("I.", "en"), ["I."]);
    }
}
