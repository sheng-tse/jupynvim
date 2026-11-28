//! Which font pack a character needs: the script it belongs to, as a bit of a mask.
//!
//! A text in an SVG can hold a character that no face of the machine and none of
//! the faces that ship with the library has. The library says which packs would
//! draw it (bit `n` of the mask in the answer), and the plugin fetches them on
//! first need (`lua/jupynvim/notebook/image_fonts.lua`, whose table has the same
//! bits). Arabic and Hebrew ship with the library, so they never ask.
//!
//! | bit | pack |
//! |---|---|
//! | 0 | Noto Sans CJK SC: Han, Hiragana, Katakana, Hangul and the CJK symbols |
//! | 1 | Noto Color Emoji: emoji presentation and Extended_Pictographic |
//! | 2, 3 | Liberation Sans and Liberation Mono (the metric families of Arial and Courier) |
//! | 4 to 19 | Noto Sans of Devanagari, Bengali, Gurmukhi, Gujarati, Tamil, Telugu, Kannada, Malayalam, Sinhala, Thai, Lao, Khmer, Myanmar, Georgian, Armenian, Ethiopic |

/// The pack of the CJK scripts.
pub const CJK: u32 = 0;
/// The pack of emoji.
pub const EMOJI: u32 = 1;
/// The packs of the Noto Sans faces of single scripts are bits 4 to 19, in this order.
pub const FIRST_SCRIPT: u32 = 4;
/// Every bit a pack has; a mask never holds one past it.
pub const PACK_BITS: u32 = 20;
/// The mask of every pack.
pub const ALL: u32 = (1 << PACK_BITS) - 1;
/// The bit past the packs that says the HTML of a `foreignObject` held what the layout does not model.
pub const HTML_BEYOND_BIT: u32 = PACK_BITS;
/// [`HTML_BEYOND_BIT`] as a mask (`FLAG_HTML_BEYOND` of the answer).
pub const FLAG_HTML_BEYOND: u32 = 1 << HTML_BEYOND_BIT;

/// A range of code points and the bit of its pack, sorted by start and disjoint.
type Range = (u32, u32, u32);

/// The scripts of the packs. Emoji and Extended_Pictographic are in [`EMOJI_RANGES`]: a character that is
/// both a symbol a text font has and an emoji is asked for only when no face has it, so the table can be
/// as wide as Unicode's own.
const RANGES: &[Range] = &[
    (0x0530, 0x058F, 18), // Armenian
    (0x0900, 0x097F, 4),  // Devanagari
    (0x0980, 0x09FF, 5),  // Bengali
    (0x0A00, 0x0A7F, 6),  // Gurmukhi
    (0x0A80, 0x0AFF, 7),  // Gujarati
    (0x0B80, 0x0BFF, 8),  // Tamil
    (0x0C00, 0x0C7F, 9),  // Telugu
    (0x0C80, 0x0CFF, 10), // Kannada
    (0x0D00, 0x0D7F, 11), // Malayalam
    (0x0D80, 0x0DFF, 12), // Sinhala
    (0x0E00, 0x0E7F, 13), // Thai
    (0x0E80, 0x0EFF, 14), // Lao
    (0x1000, 0x109F, 16), // Myanmar
    (0x10A0, 0x10FF, 17), // Georgian
    (0x1100, 0x11FF, 0),  // Hangul Jamo
    (0x1200, 0x139F, 19), // Ethiopic and its supplement
    (0x1780, 0x17FF, 15), // Khmer
    (0x19E0, 0x19FF, 15), // Khmer symbols
    (0x1C90, 0x1CBF, 17), // Georgian extended
    (0x2D00, 0x2D2F, 17), // Georgian supplement
    (0x2D80, 0x2DDF, 19), // Ethiopic extended
    (0x2E80, 0x2FDF, 0),  // CJK radicals and Kangxi radicals
    (0x2FF0, 0x2FFF, 0),  // ideographic description characters
    (0x3000, 0x303F, 0),  // CJK symbols and punctuation
    (0x3040, 0x309F, 0),  // Hiragana
    (0x30A0, 0x30FF, 0),  // Katakana
    (0x3100, 0x312F, 0),  // Bopomofo
    (0x3130, 0x318F, 0),  // Hangul compatibility Jamo
    (0x3190, 0x31FF, 0),  // Kanbun, Bopomofo extended, CJK strokes, Katakana extension
    (0x3200, 0x33FF, 0),  // enclosed CJK and CJK compatibility
    (0x3400, 0x4DBF, 0),  // CJK extension A
    (0x4E00, 0x9FFF, 0),  // CJK unified ideographs
    (0xA960, 0xA97F, 0),  // Hangul Jamo extended A
    (0xA9E0, 0xA9FF, 16), // Myanmar extended B
    (0xAA60, 0xAA7F, 16), // Myanmar extended A
    (0xAB00, 0xAB2F, 19), // Ethiopic extended A
    (0xAC00, 0xD7FF, 0),  // Hangul syllables and Jamo extended B
    (0xF900, 0xFAFF, 0),  // CJK compatibility ideographs
    (0xFB13, 0xFB17, 18), // Armenian ligatures
    (0xFE30, 0xFE4F, 0),  // CJK compatibility forms
    (0xFF00, 0xFFEF, 0),  // halfwidth and fullwidth forms
    (0x16FE0, 0x16FFF, 0), // ideographic symbols
    (0x1B000, 0x1B16F, 0), // Kana supplement, Kana extended A, small Kana extension
    (0x1F200, 0x1F2FF, 0), // enclosed ideographic supplement (its emoji are in the table of emoji)
    (0x20000, 0x2A6DF, 0), // CJK extension B
    (0x2A700, 0x2EBEF, 0), // CJK extensions C to F
    (0x2F800, 0x2FA1F, 0), // CJK compatibility supplement
    (0x30000, 0x3FFFD, 0), // the tertiary ideographic plane: extensions G and H, and what is still to come
];

/// Extended_Pictographic and the emoji presentation sequences' bases, as Unicode lists them.
const EMOJI_RANGES: &[(u32, u32)] = &[
    (0x00A9, 0x00A9),
    (0x00AE, 0x00AE),
    (0x203C, 0x203C),
    (0x2049, 0x2049),
    (0x2122, 0x2122),
    (0x2139, 0x2139),
    (0x2194, 0x21AA),
    (0x231A, 0x23FF),
    (0x24C2, 0x24C2),
    (0x25AA, 0x25FE),
    (0x2600, 0x27BF),
    (0x2934, 0x2935),
    (0x2B05, 0x2B55),
    (0x3030, 0x3030),
    (0x303D, 0x303D),
    (0x3297, 0x3299),
    (0x1F000, 0x1F0FF),
    (0x1F10D, 0x1F10F),
    (0x1F12F, 0x1F12F),
    (0x1F16C, 0x1F171),
    (0x1F17E, 0x1F17F),
    (0x1F18E, 0x1F18E),
    (0x1F191, 0x1F19A),
    (0x1F1AD, 0x1F1FF),
    (0x1F201, 0x1F3FA),
    (0x1F400, 0x1FAFF),
];

/// The bit of the pack that has `c`, or `None` for a character no pack is made for.
pub fn pack_of(c: char) -> Option<u32> {
    let c = c as u32;
    // the scripts of the packs come first: the CJK enclosed forms (U+3297) and the Kana
    // letters are text, and so is everything else in these ranges
    for &(lo, hi, bit) in RANGES {
        if lo <= c && c <= hi {
            return Some(bit);
        }
    }
    if EMOJI_RANGES.iter().any(|&(lo, hi)| lo <= c && c <= hi) {
        return Some(EMOJI);
    }
    None
}

/// The mask of the packs `chars` need.
pub fn mask_of(chars: impl IntoIterator<Item = char>) -> u32 {
    chars.into_iter().filter_map(pack_of).fold(0, |m, bit| m | 1 << bit)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_scripts_of_the_packs_map_to_their_bits() {
        let cases = [
            ('\u{4E2D}', 0),
            ('\u{3042}', 0),
            ('\u{30AB}', 0),
            ('\u{D55C}', 0),
            ('\u{FF21}', 0),
            ('\u{1F600}', 1),
            ('\u{2764}', 1),
            ('\u{0915}', 4),
            ('\u{0995}', 5),
            ('\u{0A15}', 6),
            ('\u{0A95}', 7),
            ('\u{0B95}', 8),
            ('\u{0C15}', 9),
            ('\u{0C95}', 10),
            ('\u{0D15}', 11),
            ('\u{0D9A}', 12),
            ('\u{0E01}', 13),
            ('\u{0E81}', 14),
            ('\u{1780}', 15),
            ('\u{1000}', 16),
            ('\u{10D0}', 17),
            ('\u{0531}', 18),
            ('\u{1200}', 19),
        ];
        for (c, bit) in cases {
            assert_eq!(pack_of(c), Some(bit), "U+{:04X}", c as u32);
        }
        // Latin, Greek, Cyrillic, Arabic and Hebrew need no pack
        for c in ['a', '\u{0416}', '\u{03B1}', '\u{0627}', '\u{05D0}', '\u{00E9}'] {
            assert_eq!(pack_of(c), None, "U+{:04X}", c as u32);
        }
    }

    #[test]
    fn the_scripts_do_not_overlap_and_stay_in_the_packs() {
        let mut last = 0u32;
        for &(lo, hi, bit) in RANGES {
            assert!(lo <= hi && bit < PACK_BITS);
            assert!(lo > last, "U+{lo:04X} overlaps or is not sorted");
            last = hi;
        }
    }

    #[test]
    fn a_mask_holds_one_bit_a_pack() {
        assert_eq!(mask_of("a\u{4E2D}\u{1F600}\u{0915}".chars()), 1 | 2 | 1 << 4);
        assert_eq!(mask_of("plain".chars()), 0);
    }
}
