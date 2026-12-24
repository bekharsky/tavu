use unicode_normalization::UnicodeNormalization;

/// Recognize a contents heading before interpreting the following blocks.
pub(super) fn contents_heading(text: &str) -> bool {
    let normalized = text
        .trim()
        .trim_matches(|c: char| !c.is_alphanumeric())
        .to_lowercase();
    matches!(
        normalized.as_str(),
        "contents"
            | "table of contents"
            | "sommaire"
            | "table des matières"
            | "índice"
            | "indice"
            | "inhalt"
            | "inhaltsverzeichnis"
            | "оглавление"
            | "содержание"
            | "sisällys"
            | "sisällysluettelo"
            | "目次"
    )
}

fn roman(s: &str) -> Option<i32> {
    if s.is_empty() || s.len() > 8 {
        return None;
    }
    let value = |c| match c {
        'I' => 1,
        'V' => 5,
        'X' => 10,
        'L' => 50,
        'C' => 100,
        'D' => 500,
        'M' => 1000,
        _ => 0,
    };
    let chars: Vec<_> = s.chars().collect();
    if chars.iter().any(|&c| value(c) == 0) {
        return None;
    }
    let mut total = 0;
    for (i, &c) in chars.iter().enumerate() {
        let v = value(c);
        total += if chars.get(i + 1).is_some_and(|&next| value(next) > v) {
            -v
        } else {
            v
        };
    }
    if !(1..=3999).contains(&total) {
        return None;
    }
    let mut n = total;
    let mut canonical = String::new();
    for (v, text) in [
        (1000, "M"),
        (900, "CM"),
        (500, "D"),
        (400, "CD"),
        (100, "C"),
        (90, "XC"),
        (50, "L"),
        (40, "XL"),
        (10, "X"),
        (9, "IX"),
        (5, "V"),
        (4, "IV"),
        (1, "I"),
    ] {
        while n >= v {
            canonical.push_str(text);
            n -= v;
        }
    }
    (canonical == s).then_some(total)
}

fn japanese(s: &str) -> Option<i32> {
    let inner = s.strip_prefix('第')?;
    let inner = ['章', '話', '部', '節']
        .iter()
        .find_map(|&c| inner.strip_suffix(c))?;
    if let Ok(n) = inner.parse::<i32>() {
        return (n > 0 && n <= 3999).then_some(n);
    }
    let digit = |c| match c {
        '一' => 1,
        '二' => 2,
        '三' => 3,
        '四' => 4,
        '五' => 5,
        '六' => 6,
        '七' => 7,
        '八' => 8,
        '九' => 9,
        _ => 0,
    };
    if let Some((a, b)) = inner.split_once('十') {
        let tens = if a.is_empty() {
            1
        } else if a.chars().count() == 1 {
            digit(a.chars().next()?)
        } else {
            0
        };
        let units = if b.is_empty() {
            0
        } else if b.chars().count() == 1 {
            digit(b.chars().next()?)
        } else {
            return None;
        };
        return (tens > 0 && (b.is_empty() || units > 0)).then_some(tens * 10 + units);
    }
    let mut chars = inner.chars();
    let n = digit(chars.next()?);
    (n > 0 && chars.next().is_none()).then_some(n)
}

pub(super) fn ordinal(text: &str, explicit: bool) -> Option<i32> {
    // A subtitle may contain another numeral or exceed the usual heading limit.
    if explicit {
        if let Some((label, _)) = text.split_once('.') {
            if label.to_ascii_lowercase().starts_with("rune ") {
                if let Some(n) = roman(label[5..].trim()) {
                    return Some(n);
                }
            }
        }
    }
    if text.chars().count() > 60 {
        return None;
    }
    let trimmed = text.trim().trim_matches(|c: char| {
        matches!(
            c,
            '「' | '」' | '『' | '』' | '(' | ')' | '（' | '）' | '—' | '–' | '-' | ' ' | '.'
        )
    });
    if let Some(n) = japanese(trimmed) {
        return Some(n);
    }
    let normalized: String = trimmed
        .to_lowercase()
        .nfd()
        .filter(|c| !matches!(c, '\u{300}' | '\u{301}' | '\u{308}'))
        .nfc()
        .collect();
    let tokens: Vec<_> = normalized
        .split(|c: char| !c.is_alphanumeric())
        .filter(|s| !s.is_empty())
        .collect();
    if tokens.is_empty() || tokens.len() > 5 {
        return None;
    }
    let terms = [
        "chapter",
        "part",
        "night",
        "luku",
        "rune",
        "runo",
        "руна",
        "osa",
        "yo",
        "chapitre",
        "kapitel",
        "capitulo",
        "capitolo",
        "глава",
        "часть",
        "ночь",
    ];
    let context = tokens.iter().any(|t| terms.contains(t));
    if !explicit && (!context || tokens.len() != 2) {
        return None;
    }
    if tokens.contains(&"luku") || tokens.contains(&"runo") {
        // Historical Finnish ordinals count units towards the next decade.
        if let [word, "runo" | "luku"] = tokens.as_slice() {
            let units = [
                "yhdes",
                "kahdes",
                "kolmas",
                "neljas",
                "viides",
                "kuudes",
                "seitsemas",
                "kahdeksas",
                "yhdeksas",
            ];
            for (base, suffix) in [(20, "kolmatta"), (30, "neljatta"), (40, "viidetta")] {
                if let Some(unit) = word.strip_suffix(suffix) {
                    if let Some(i) = units.iter().position(|&u| u == unit) {
                        return Some(base + i as i32 + 1);
                    }
                }
            }
            if let Some(unit) = word.strip_suffix("kymmenes") {
                if let Some(i) = units.iter().position(|&u| u == unit) {
                    return Some(10 * (i as i32 + 1));
                }
            }
        }
        let finnish = [
            "kuudes",
            "seitsemas",
            "kahdeksas",
            "yhdeksas",
            "kymmenes",
            "yhdestoista",
            "kahdestoista",
            "kolmastoista",
            "neljastoista",
            "viidestoista",
            "kuudestoista",
            "seitsemastoista",
            "kahdeksastoista",
            "yhdeksastoista",
            "kahdeskymmenes",
        ];
        if let Some(i) = finnish.iter().position(|word| tokens.contains(word)) {
            return Some(i as i32 + 6);
        }
    }
    let words: &[&[&str]] = &[
        &[
            "first",
            "one",
            "ensimainen",
            "ensimmainen",
            "premiere",
            "premier",
            "erste",
            "primera",
            "primero",
            "prima",
            "первая",
            "первый",
            "первое",
        ],
        &[
            "second",
            "two",
            "toinen",
            "deuxieme",
            "deux",
            "zweite",
            "zwei",
            "segunda",
            "segundo",
            "seconda",
            "вторая",
            "второй",
            "второе",
        ],
        &[
            "third",
            "three",
            "kolmas",
            "troisieme",
            "trois",
            "dritte",
            "drei",
            "tercera",
            "tercero",
            "terza",
            "третья",
            "третий",
            "третье",
        ],
        &[
            "fourth",
            "four",
            "neljas",
            "quatrieme",
            "quatre",
            "vierte",
            "vier",
            "cuarta",
            "cuarto",
            "quarta",
            "четвертая",
            "четвертый",
            "четвертое",
        ],
        &[
            "fifth",
            "five",
            "viides",
            "cinquieme",
            "cinq",
            "funfte",
            "funf",
            "quinta",
            "quinto",
            "пятая",
            "пятый",
            "пятое",
        ],
    ];
    for (i, variants) in words.iter().enumerate() {
        if tokens.iter().any(|t| variants.contains(t)) {
            return Some(i as i32 + 1);
        }
    }
    if context || explicit {
        for token in &tokens {
            if let Ok(n) = token.parse::<i32>() {
                if (1..=3999).contains(&n) {
                    return Some(n);
                }
            }
        }
        // Roman numerals are case-sensitive to avoid interpreting ordinary words.
        for token in trimmed.split(|c: char| !c.is_alphanumeric()) {
            if let Some(n) = roman(token) {
                return Some(n);
            }
        }
    }
    None
}

/// # Safety
/// `text` must point to `len` readable UTF-8 bytes.
#[no_mangle]
pub unsafe extern "C" fn tavu_heading_ordinal(text: *const u8, len: usize, explicit: u8) -> i32 {
    if text.is_null() || len > 512 {
        return 0;
    }
    std::str::from_utf8(std::slice::from_raw_parts(text, len))
        .ok()
        .and_then(|s| ordinal(s, explicit != 0))
        .unwrap_or(0)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn recognizes_multilingual_headings_without_matching_prose() {
        for (text, n) in [
            ("– Toinen luku –", 2),
            ("CHAPTER TWO", 2),
            ("Глава вторая", 2),
            ("Chapitre première", 1),
            ("Kapitel IV", 4),
            ("Глава второй", 2),
            ("Часть третья", 3),
            ("Capítulo 12", 12),
            ("第十二章", 12),
            ("Chapter XIV", 14),
            ("Глава III", 3),
            ("第3話", 3),
        ] {
            assert_eq!(ordinal(text, false), Some(n), "{text}");
        }
        for text in [
            "Toinen aamu rannalla",
            "One more day.",
            "One night I woke.",
            "Two!",
            "Chapter IIX",
            "Chapter mix",
        ] {
            assert_eq!(ordinal(text, false), None, "{text}");
        }
        assert_eq!(
            ordinal("RUNE X. ILMARINEN FORGES THE SAMPO.", true),
            Some(10)
        );
        assert_eq!(ordinal("Yhdeskolmatta runo", false), Some(21));
        assert_eq!(ordinal("Seitsemäsneljättä runo", false), Some(37));
        assert_eq!(ordinal("Viideskymmenes runo", false), Some(50));
        assert_eq!(ordinal("I", true), Some(1));
        assert_eq!(ordinal("I", false), None);
    }
}
