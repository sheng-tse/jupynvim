//! The offscreen web engine's library side.
//!
//! HTML is rendered to pixels by a separate helper process, `jupynvim-web`
//! (the `core/web` package), one per Neovim. The library and the helper talk
//! over one Unix stream socket with the framed protocol of [`proto`]; pixels
//! never travel in that stream but as anonymous shared memory regions
//! ([`shm`]) whose descriptors ride along with their frames. Both modules
//! are shared with the helper, which links this crate for them, and both
//! use only `libc`.
//!
//! The client side: [`client`] (the `jnv_web_*` exports' engine: the
//! helper's lifetime, the request queue, replies, events, deadlines and
//! crash recovery), [`store`] (the frames and the frame cache) and
//! [`spawn`] (starting and reaping the helper). The library never parses
//! the JSON heads it carries; the helpers below only add members to an
//! object the helper wrote, read the engine's name from its hello, and read
//! a request's scale for the hello.

pub mod client;
pub mod proto;
pub mod shm;
pub mod spawn;
pub mod store;

/// The inside of a JSON object `{...}`, when `head` is one: it must start
/// with `{` and end with `}` exactly (no blanks around), as every head the
/// helper writes does.
fn object_inside(head: &[u8]) -> Option<&[u8]> {
    if head.len() < 2 || head[0] != b'{' || head[head.len() - 1] != b'}' {
        return None;
    }
    Some(&head[1..head.len() - 1])
}

/// Whether `head` is a JSON object as [`splice_tail`] and [`splice_head`]
/// take one.
pub fn is_object(head: &[u8]) -> bool {
    object_inside(head).is_some()
}

/// `head` (a JSON object) with the members `extra` (`"k":v,...`) added
/// last. An empty object gets no comma. `None` when `head` is not an object.
pub fn splice_tail(head: &[u8], extra: &str) -> Option<Vec<u8>> {
    let inside = object_inside(head)?;
    let mut v = Vec::with_capacity(head.len() + extra.len() + 1);
    v.push(b'{');
    if !inside.iter().all(u8::is_ascii_whitespace) {
        v.extend_from_slice(inside);
        v.push(b',');
    }
    v.extend_from_slice(extra.as_bytes());
    v.push(b'}');
    Some(v)
}

/// `head` (a JSON object) with the members `extra` added first. `None`
/// when `head` is not an object.
pub fn splice_head(head: &[u8], extra: &str) -> Option<Vec<u8>> {
    let inside = object_inside(head)?;
    let mut v = Vec::with_capacity(head.len() + extra.len() + 1);
    v.push(b'{');
    v.extend_from_slice(extra.as_bytes());
    if !inside.iter().all(u8::is_ascii_whitespace) {
        v.push(b',');
        v.extend_from_slice(inside);
    }
    v.push(b'}');
    Some(v)
}

/// `s` as a JSON string, quotes included.
pub fn json_string(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 2);
    out.push('"');
    for c in s.chars() {
        match c {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
            c => out.push(c),
        }
    }
    out.push('"');
    out
}

/// The string value of member `key` of the JSON object `obj`, at its top
/// level only; `None` when there is none, the value is not a string or
/// `obj` is not a well formed object up to that member. A scanner of
/// strings and nesting, not a parser: the only JSON the library reads is
/// the engine's name in its own helper's hello reply, and a request's scale.
pub fn top_level_string(obj: &[u8], key: &str) -> Option<String> {
    let i = member_value(obj, key)?;
    if obj.get(i)? == &b'"' {
        read_string(obj, i).map(|(s, _)| s)
    } else {
        None
    }
}

/// The text of the number that is the value of member `key` of the JSON
/// object `obj`, at its top level only, as [`top_level_string`] finds it;
/// `None` when the value is anything but a number as JSON writes one.
pub fn top_level_number(obj: &[u8], key: &str) -> Option<String> {
    let i = member_value(obj, key)?;
    let end = skip_value(obj, i)?;
    let text = std::str::from_utf8(&obj[i..end]).ok()?;
    is_number(text.as_bytes()).then(|| text.to_string())
}

/// Whether `b` is exactly a JSON number.
fn is_number(b: &[u8]) -> bool {
    fn digits(b: &[u8], i: usize) -> usize {
        i + b[i..].iter().take_while(|c| c.is_ascii_digit()).count()
    }
    let mut i = usize::from(b.first() == Some(&b'-'));
    let int = digits(b, i);
    if int == i || (b[i] == b'0' && int > i + 1) {
        return false;
    }
    i = int;
    if b.get(i) == Some(&b'.') {
        let frac = digits(b, i + 1);
        if frac == i + 1 {
            return false;
        }
        i = frac;
    }
    if matches!(b.get(i), Some(b'e' | b'E')) {
        i += 1;
        if matches!(b.get(i), Some(b'+' | b'-')) {
            i += 1;
        }
        let exp = digits(b, i);
        if exp == i {
            return false;
        }
        i = exp;
    }
    i == b.len()
}

/// The index of the value of member `key` of the JSON object `obj`, at its
/// top level; `None` when there is none or `obj` is not a well formed
/// object up to that member.
fn member_value(obj: &[u8], key: &str) -> Option<usize> {
    let mut i = skip_ws(obj, 0);
    if obj.get(i) != Some(&b'{') {
        return None;
    }
    i += 1;
    loop {
        i = skip_ws(obj, i);
        match obj.get(i)? {
            b'}' => return None,
            b',' => {
                i += 1;
                continue;
            }
            b'"' => {}
            _ => return None,
        }
        let (k, next) = read_string(obj, i)?;
        i = skip_ws(obj, next);
        if obj.get(i)? != &b':' {
            return None;
        }
        i = skip_ws(obj, i + 1);
        if k == key {
            return Some(i);
        }
        i = skip_value(obj, i)?;
    }
}

fn skip_ws(b: &[u8], mut i: usize) -> usize {
    while i < b.len() && matches!(b[i], b' ' | b'\t' | b'\n' | b'\r') {
        i += 1;
    }
    i
}

/// The decoded string starting at the quote at `i`, and the index after
/// its closing quote.
fn read_string(b: &[u8], i: usize) -> Option<(String, usize)> {
    debug_assert_eq!(b.get(i), Some(&b'"'));
    let mut out: Vec<u8> = Vec::new();
    let mut j = i + 1;
    loop {
        match *b.get(j)? {
            b'"' => return String::from_utf8(out).ok().map(|s| (s, j + 1)),
            b'\\' => {
                let e = *b.get(j + 1)?;
                j += 2;
                match e {
                    b'"' => out.push(b'"'),
                    b'\\' => out.push(b'\\'),
                    b'/' => out.push(b'/'),
                    b'b' => out.push(8),
                    b'f' => out.push(12),
                    b'n' => out.push(b'\n'),
                    b'r' => out.push(b'\r'),
                    b't' => out.push(b'\t'),
                    b'u' => {
                        let hex = |at: usize| -> Option<u32> {
                            let s = std::str::from_utf8(b.get(at..at + 4)?).ok()?;
                            u32::from_str_radix(s, 16).ok()
                        };
                        let mut cp = hex(j)?;
                        j += 4;
                        if (0xd800..0xdc00).contains(&cp) && b.get(j) == Some(&b'\\') && b.get(j + 1) == Some(&b'u') {
                            let lo = hex(j + 2)?;
                            if (0xdc00..0xe000).contains(&lo) {
                                cp = 0x10000 + ((cp - 0xd800) << 10) + (lo - 0xdc00);
                                j += 6;
                            }
                        }
                        let c = char::from_u32(cp).unwrap_or('\u{fffd}');
                        let mut buf = [0u8; 4];
                        out.extend_from_slice(c.encode_utf8(&mut buf).as_bytes());
                    }
                    _ => return None,
                }
            }
            c => {
                out.push(c);
                j += 1;
            }
        }
    }
}

/// The index after the JSON value starting at `i`.
fn skip_value(b: &[u8], i: usize) -> Option<usize> {
    match *b.get(i)? {
        b'"' => read_string(b, i).map(|(_, n)| n),
        b'{' | b'[' => {
            let mut depth = 0usize;
            let mut j = i;
            loop {
                match *b.get(j)? {
                    b'"' => {
                        j = read_string(b, j)?.1;
                        continue;
                    }
                    b'{' | b'[' => depth += 1,
                    b'}' | b']' => {
                        depth -= 1;
                        if depth == 0 {
                            return Some(j + 1);
                        }
                    }
                    _ => {}
                }
                j += 1;
            }
        }
        _ => {
            let mut j = i;
            while j < b.len() && !matches!(b[j], b',' | b'}' | b']' | b' ' | b'\t' | b'\n' | b'\r') {
                j += 1;
            }
            (j > i).then_some(j)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_top_level_number_is_found_as_its_text() {
        let n = |o: &str, k: &str| top_level_number(o.as_bytes(), k);
        assert_eq!(n(r#"{"scale":2}"#, "scale").as_deref(), Some("2"));
        assert_eq!(n(r#"{"width":800,"scale":1.5,"x":[1,{"scale":3}]}"#, "scale").as_deref(), Some("1.5"));
        assert_eq!(n(r#" { "a" : "b" , "scale" : 1.25 } "#, "scale").as_deref(), Some("1.25"));
        assert_eq!(n(r#"{"scale":2.5e0}"#, "scale").as_deref(), Some("2.5e0"));
        assert_eq!(n(r#"{"scale":-1}"#, "scale").as_deref(), Some("-1"));
        assert_eq!(n(r#"{"a":{"scale":3}}"#, "scale"), None, "not at the top level");
        assert_eq!(n(r#"{"a":"\"scale\":3"}"#, "scale"), None, "not in a string");
        assert_eq!(n(r#"{"scale":"2"}"#, "scale"), None, "a string");
        for bad in [r#"{"scale":true}"#, r#"{"scale":null}"#, r#"{"scale":[2]}"#, r#"{"scale":2x}"#, r#"{"scale":1.}"#, r#"{"scale":.5}"#, r#"{"scale":1e}"#, r#"{"scale":01}"#, r#"{"scale":-}"#] {
            assert_eq!(n(bad, "scale"), None, "{bad}");
        }
        assert_eq!(n("[1]", "scale"), None, "not an object");
        assert_eq!(n("", "scale"), None);
    }
}
