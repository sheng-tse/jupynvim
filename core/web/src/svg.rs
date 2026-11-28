//! SVG renders: the page that draws an SVG as an image, and the PNG a
//! frame is encoded to.
//!
//! A `RENDER` with `content: "svg"` carries an SVG document, not HTML. It
//! is drawn the way a browser draws an `image/svg+xml` output or an SVG in
//! an `<img>`: as an image, so its own scripts never run and it loads
//! nothing outside itself. The helper loads [`page`] in its place: one
//! `<img>` filling the viewport, whose source is a blob URL the page's own
//! script builds from the SVG's base64 (a data URL would meet Chrome's
//! 2 MiB cap on URLs). The page is ready once the image is decoded; an SVG
//! that cannot be decoded hides the image, so the page measures nothing
//! and the render fails. An SVG with a `width` and `height` and no
//! `viewBox` scales to the box all the same: every engine draws an SVG
//! image so, as a browser does.
//!
//! [`encode_png`] encodes a frame's straight RGBA for a render asked with
//! `format: "png"`.

use base64::Engine as _;

/// The page before the SVG's base64.
const PAGE_HEAD: &str = concat!(
    "<!doctype html><html><head><meta charset=\"utf-8\"><style>",
    "html,body{margin:0;padding:0;overflow:hidden;background:transparent}",
    "#jnv-svg{display:block;width:100vw;height:100vh}",
    "</style></head><body><img id=\"jnv-svg\" alt=\"\"><script>(function(){var s=atob(\""
);

/// The page after the SVG's base64.
const PAGE_TAIL: &str = concat!(
    "\"),u=new Uint8Array(s.length);for(var i=0;i<s.length;i++)u[i]=s.charCodeAt(i);",
    "var g=document.getElementById(\"jnv-svg\");",
    "g.src=URL.createObjectURL(new Blob([u],{type:\"image/svg+xml\"}));",
    "jupynvim.ready(g.decode().then(null,function(){g.style.display=\"none\";}));",
    "})();</script></body></html>"
);

/// The CSS selector the page's image is measured by.
pub const MEASURE: &str = "#jnv-svg";

/// The page that draws `svg` as an image filling the viewport: its bytes
/// travel exactly, as base64.
pub fn page(svg: &[u8]) -> Vec<u8> {
    let b64 = base64::engine::general_purpose::STANDARD;
    let mut out = String::with_capacity(PAGE_HEAD.len() + svg.len().div_ceil(3) * 4 + PAGE_TAIL.len());
    out.push_str(PAGE_HEAD);
    b64.encode_string(svg, &mut out);
    out.push_str(PAGE_TAIL);
    out.into_bytes()
}

/// The PNG of `rgba` (straight alpha, `w` x `h` pixels, rows of `w` x 4
/// bytes), 8 bits a channel.
pub fn encode_png(rgba: &[u8], w: u32, h: u32) -> Result<Vec<u8>, String> {
    let need = w as usize * h as usize * 4;
    if w == 0 || h == 0 || rgba.len() != need {
        return Err(format!("{} bytes for {w} x {h} pixels", rgba.len()));
    }
    // Most frames are flat colors and text: about a tenth of the pixels.
    let mut out = Vec::with_capacity(need / 8 + 1024);
    let mut e = png::Encoder::new(&mut out, w, h);
    e.set_color(png::ColorType::Rgba);
    e.set_depth(png::BitDepth::Eight);
    e.set_compression(png::Compression::Fast);
    let mut wr = e.write_header().map_err(|e| e.to_string())?;
    wr.write_image_data(rgba).map_err(|e| e.to_string())?;
    wr.finish().map_err(|e| e.to_string())?;
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_page_carries_the_svg_exactly() {
        let b64 = base64::engine::general_purpose::STANDARD;
        for svg in [
            &b"<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"200\" height=\"100\"><text>\xe4\xb8\xad \xf0\x9f\x98\x80</text></svg>"[..],
            &b"<svg viewBox=\"0 0 1 1\"></svg>"[..],
            &b"not an svg \x00\xff"[..],
            &b""[..],
        ] {
            let p = String::from_utf8(page(svg)).expect("the page is text");
            let (head, rest) = p.split_at(PAGE_HEAD.len());
            assert_eq!(head, PAGE_HEAD);
            let (enc, tail) = rest.split_at(rest.len() - PAGE_TAIL.len());
            assert_eq!(tail, PAGE_TAIL);
            assert_eq!(b64.decode(enc).expect("standard base64"), svg, "{p}");
        }
        assert_eq!(
            String::from_utf8(page(b"<svg width=\"2\" height=\"1\"/>")).unwrap(),
            concat!(
                "<!doctype html><html><head><meta charset=\"utf-8\"><style>html,body{margin:0;padding:0;overflow:hidden;",
                "background:transparent}#jnv-svg{display:block;width:100vw;height:100vh}</style></head><body>",
                "<img id=\"jnv-svg\" alt=\"\"><script>(function(){var s=atob(\"",
                "PHN2ZyB3aWR0aD0iMiIgaGVpZ2h0PSIxIi8+",
                "\"),u=new Uint8Array(s.length);for(var i=0;i<s.length;i++)u[i]=s.charCodeAt(i);",
                "var g=document.getElementById(\"jnv-svg\");g.src=URL.createObjectURL(new Blob([u],{type:\"image/svg+xml\"}));",
                "jupynvim.ready(g.decode().then(null,function(){g.style.display=\"none\";}));})();</script></body></html>"
            )
        );
    }

    #[test]
    fn png_encodes_the_pixels_exactly() {
        for (w, h) in [(1u32, 1u32), (3, 2), (37, 19), (400, 200)] {
            let mut px = vec![0u8; w as usize * h as usize * 4];
            let mut x: u32 = 0x9e37_79b9 ^ w ^ (h << 16);
            for (i, b) in px.iter_mut().enumerate() {
                x ^= x << 13;
                x ^= x >> 17;
                x ^= x << 5;
                // Flat runs and noise, alpha from 0 to 255.
                *b = if (i / 64) % 2 == 0 { (i / 256) as u8 } else { x as u8 };
            }
            let png = encode_png(&px, w, h).expect("encoded");
            assert!(png.starts_with(b"\x89PNG\r\n\x1a\n"));
            let d = png::Decoder::new(std::io::Cursor::new(&png[..]));
            let mut r = d.read_info().expect("a PNG");
            let mut out = vec![0u8; r.output_buffer_size().expect("a size")];
            let info = r.next_frame(&mut out).expect("its pixels");
            assert_eq!((info.width, info.height, info.color_type, info.bit_depth), (w, h, png::ColorType::Rgba, png::BitDepth::Eight));
            assert_eq!(&out[..info.buffer_size()], &px[..], "{w} x {h}");
        }
        assert!(encode_png(&[0; 8], 3, 1).is_err());
        assert!(encode_png(&[], 0, 0).is_err());
    }
}
