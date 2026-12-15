use base64::Engine as _;
use base64::engine::general_purpose::STANDARD as BASE64;
use tiny_skia::{Pixmap, PixmapPaint, Transform};
use typst::diag::SourceDiagnostic;
use typst::utils::Scalar;
use typst_layout::PagedDocument;
use typst_render::RenderOptions;

use crate::latex;
use crate::protocol::{ErrorKind, Lang, RenderRequest};
use crate::world::{LATEX_EXPR_VPATH, MITEX_MOD_VPATH, MathpeekWorld, SharedAssets};

const EVICT_INTERVAL: u64 = 16;
const EVICT_MAX_AGE: usize = 10;
/// Relative shave applied to a downscale factor so renderer rounding (nearest or up)
/// cannot push the raster one pixel past its cell-aligned budget.
const SCALE_SAFETY_EPSILON: f64 = 1e-9;
/// Absolute slack applied when deciding whether a raster must be downscaled. `typst_render`
/// rasterizes in `f32` and rounds to nearest, so a page whose natural size sits exactly on
/// the cell-aligned budget can still come out one pixel wider/taller and overflow the canvas
/// asserted further down. Scaling a hair early costs no visible detail and keeps that
/// invariant safe.
const LIMIT_TRIGGER_EPSILON: f64 = 1e-6;

pub struct Renderer {
    shared: SharedAssets,
    render_count: u64,
}

impl Renderer {
    pub fn new() -> Self {
        Self {
            shared: SharedAssets::load(),
            render_count: 0,
        }
    }

    pub fn render(
        &mut self,
        req: &RenderRequest,
    ) -> Result<(String, u32, u32), (ErrorKind, String)> {
        let fg = normalize_hex_color(&req.style.fg).ok_or_else(|| {
            (
                ErrorKind::Protocol,
                format!("invalid style.fg color: {:?}", req.style.fg),
            )
        })?;
        if !req.style.px_per_pt.is_finite() || req.style.px_per_pt <= 0.0 {
            return Err((
                ErrorKind::Protocol,
                format!("invalid style.px_per_pt: {}", req.style.px_per_pt),
            ));
        }
        let [cell_w, cell_h] = req.style.cell_px;
        if cell_w == 0 || cell_h == 0 {
            return Err((
                ErrorKind::Protocol,
                format!("invalid style.cell_px: {:?}", req.style.cell_px),
            ));
        }
        let [max_w, max_h] = req.style.max_px;
        if max_w == 0 || max_h == 0 {
            return Err((
                ErrorKind::Protocol,
                format!("invalid style.max_px: {:?}", req.style.max_px),
            ));
        }

        let doc = match req.lang {
            Lang::Latex => self.compile_latex(req, &fg)?,
            Lang::Typst => self.compile_typst(req, &fg)?,
        };

        let page = doc.pages().first().ok_or_else(|| {
            (
                ErrorKind::Compile,
                "rendered document produced zero pages".to_string(),
            )
        })?;

        let size = page.frame.size();
        let nat_w = req.style.px_per_pt * size.x.to_pt();
        let nat_h = req.style.px_per_pt * size.y.to_pt();

        // Round the pixel budget *down* to whole cells: `align_up` then cannot push the
        // final image past `max_px`, because the budget is already cell-aligned.
        let limit_w = cell_aligned_limit(max_w, cell_w);
        let limit_h = cell_aligned_limit(max_h, cell_h);

        let mut effective_px_per_pt = req.style.px_per_pt;
        if exceeds_pixel_budget(nat_w, limit_w) || exceeds_pixel_budget(nat_h, limit_h) {
            let scale_w = limit_w as f64 / nat_w.max(f64::MIN_POSITIVE);
            let scale_h = limit_h as f64 / nat_h.max(f64::MIN_POSITIVE);
            effective_px_per_pt *= scale_w.min(scale_h) * (1.0 - SCALE_SAFETY_EPSILON);
        }

        let pixmap = typst_render::render(
            page,
            &RenderOptions {
                pixel_per_pt: Scalar::new(effective_px_per_pt),
                render_bleed: false,
            },
        );

        let aligned_w = align_up(pixmap.width().max(1), cell_w);
        let aligned_h = align_up(pixmap.height().max(1), cell_h);
        debug_assert!(
            aligned_w <= limit_w,
            "aligned width {aligned_w} exceeds cell-aligned budget {limit_w}"
        );
        debug_assert!(
            aligned_h <= limit_h,
            "aligned height {aligned_h} exceeds cell-aligned budget {limit_h}"
        );

        let final_pixmap = place_on_cell_canvas(pixmap, aligned_w, aligned_h)?;

        let png_bytes = final_pixmap
            .encode_png()
            .map_err(|err| (ErrorKind::Compile, format!("PNG encoding failed: {err}")))?;

        self.render_count += 1;
        if self.render_count.is_multiple_of(EVICT_INTERVAL) {
            comemo::evict(EVICT_MAX_AGE);
        }

        Ok((BASE64.encode(&png_bytes), aligned_w, aligned_h))
    }

    fn compile_latex(
        &self,
        req: &RenderRequest,
        fg: &str,
    ) -> Result<PagedDocument, (ErrorKind, String)> {
        let typst_math = latex::convert_math(&req.source).map_err(|e| (ErrorKind::Convert, e))?;
        let cursor_def = cursor_typst_def(fg);
        let display_flag = if req.display { "true" } else { "false" };

        let main_text = format!(
            "#set page(width: auto, height: auto, margin: 3pt, fill: none)\n\
             #set text(fill: rgb(\"{fg}\"), size: 11pt)\n\
             #import \"{MITEX_MOD_VPATH}\": mitex-scope\n\
             #let diff = sym.partial\n\
             {cursor_def}\n\
             #let _scope = mitex-scope + (\"mathpeek-cursor\": mathpeek-cursor, \"diff\": diff)\n\
             #let _expr = read(\"{LATEX_EXPR_VPATH}\")\n\
             #let _eq = eval(\"$\" + _expr + \"$\", scope: _scope)\n\
             #math.equation(block: {display_flag}, _eq)\n"
        );

        let world = MathpeekWorld::new(
            &self.shared,
            main_text,
            Some(typst_math),
            req.root.as_deref(),
        );
        compile_world(&world)
    }

    fn compile_typst(
        &self,
        req: &RenderRequest,
        fg: &str,
    ) -> Result<PagedDocument, (ErrorKind, String)> {
        let preamble = req.preamble.as_deref().unwrap_or("");
        let source_trimmed = req.source.trim();
        if source_trimmed.is_empty() {
            return Err((ErrorKind::Compile, "empty typst math source".to_string()));
        }

        let main_text = build_typst_main(fg, preamble, source_trimmed, req.display);
        let world = MathpeekWorld::new(&self.shared, main_text, None, req.root.as_deref());

        match compile_world(&world) {
            Ok(doc) => Ok(doc),
            Err((kind, msg)) => {
                if has_preview_import(preamble) && looks_like_import_error(kind.clone(), &msg) {
                    let stripped_preamble = strip_preview_imports(preamble);
                    let retry_text =
                        build_typst_main(fg, &stripped_preamble, source_trimmed, req.display);
                    let retry_world =
                        MathpeekWorld::new(&self.shared, retry_text, None, req.root.as_deref());
                    compile_world(&retry_world)
                } else {
                    Err((kind, msg))
                }
            }
        }
    }
}

fn build_typst_main(fg: &str, preamble: &str, source_trimmed: &str, display: bool) -> String {
    let cursor_def = cursor_typst_def(fg);
    let eq = if display {
        format!("$ {source_trimmed} $")
    } else {
        format!("${source_trimmed}$")
    };

    if preamble.trim().is_empty() {
        format!(
            "#set page(width: auto, height: auto, margin: 3pt, fill: none)\n\
             #set text(fill: rgb(\"{fg}\"), size: 11pt)\n\
             {cursor_def}\n\
             {eq}\n"
        )
    } else {
        format!(
            "#set page(width: auto, height: auto, margin: 3pt, fill: none)\n\
             #set text(fill: rgb(\"{fg}\"), size: 11pt)\n\
             {cursor_def}\n\
             {preamble}\n\
             {eq}\n"
        )
    }
}

fn cursor_typst_def(fg: &str) -> String {
    format!(
        "#let mathpeek-cursor = box(\
           width: 0pt, \
           height: 0.7em, \
           baseline: 0.15em, \
           place(left + horizon, line(start: (0pt, -0.5em), end: (0pt, 0.5em), stroke: 1.2pt + rgb(\"{fg}\")))\
         )"
    )
}

fn compile_world(world: &MathpeekWorld<'_>) -> Result<PagedDocument, (ErrorKind, String)> {
    let warned = typst::compile::<PagedDocument>(world);
    match warned.output {
        Ok(doc) => Ok(doc),
        Err(diags) => Err(classify_diagnostics(&diags)),
    }
}

fn classify_diagnostics(diags: &[SourceDiagnostic]) -> (ErrorKind, String) {
    let messages: Vec<String> = diags.iter().map(|d| d.message.to_string()).collect();
    let combined = if messages.is_empty() {
        "typst compilation failed".to_string()
    } else {
        messages.join("; ")
    };

    let lower = combined.to_lowercase();
    let is_import = lower.contains("package")
        || lower.contains("file not found")
        || lower.contains("failed to load file")
        || lower.contains("access denied")
        || lower.contains("@preview");

    let kind = if is_import {
        ErrorKind::Import
    } else {
        ErrorKind::Compile
    };
    (kind, combined)
}

fn has_preview_import(preamble: &str) -> bool {
    preamble.lines().any(is_preview_import_line)
}

fn is_preview_import_line(line: &str) -> bool {
    let trimmed = line.trim_start();
    trimmed.starts_with("#import") && trimmed.contains("\"@preview/")
}

fn strip_preview_imports(preamble: &str) -> String {
    preamble
        .lines()
        .filter(|line| !is_preview_import_line(line))
        .collect::<Vec<_>>()
        .join("\n")
}

fn looks_like_import_error(kind: ErrorKind, msg: &str) -> bool {
    kind == ErrorKind::Import || msg.to_lowercase().contains("unknown variable")
}

fn align_up(value: u32, step: u32) -> u32 {
    if step <= 1 {
        return value.max(1);
    }
    let rem = value % step;
    if rem == 0 {
        value.max(step)
    } else {
        value + (step - rem)
    }
}

/// Largest pixel budget that is a whole multiple of `cell_px`: `(max_px / cell_px) * cell_px`,
/// floored at one cell so a budget smaller than a cell still yields one renderable cell.
fn cell_aligned_limit(max_px: u32, cell_px: u32) -> u32 {
    (max_px / cell_px).max(1) * cell_px
}

/// Whether a raster of natural size `nat` would burst the `limit` pixel budget.
///
/// The comparison carries `LIMIT_TRIGGER_EPSILON` of slack, so the exact `nat == limit`
/// boundary already counts as overflow; see `LIMIT_TRIGGER_EPSILON` for why.
fn exceeds_pixel_budget(nat: f64, limit: u32) -> bool {
    nat > limit as f64 - LIMIT_TRIGGER_EPSILON
}

/// Paints `pixmap` centered inside a transparent `aligned_w` × `aligned_h` cell canvas.
///
/// `aligned_*` always come from `align_up(raw_*, cell_*)`, so they are whole-cell multiples
/// that are at least the raster size. Splitting the leftover padding in half keeps the
/// glyphs centered in the cell grid instead of hugging the top-left corner; when the
/// padding is odd the extra pixel falls on the right/bottom edge.
fn place_on_cell_canvas(
    pixmap: Pixmap,
    aligned_w: u32,
    aligned_h: u32,
) -> Result<Pixmap, (ErrorKind, String)> {
    let raw_w = pixmap.width();
    let raw_h = pixmap.height();
    if raw_w == aligned_w && raw_h == aligned_h {
        return Ok(pixmap);
    }

    let mut canvas = Pixmap::new(aligned_w, aligned_h).ok_or_else(|| {
        (
            ErrorKind::Compile,
            format!("failed to allocate {aligned_w}x{aligned_h} pixmap"),
        )
    })?;
    let offset_x = ((aligned_w - raw_w) / 2) as i32;
    let offset_y = ((aligned_h - raw_h) / 2) as i32;
    canvas.draw_pixmap(
        offset_x,
        offset_y,
        pixmap.as_ref(),
        &PixmapPaint::default(),
        Transform::identity(),
        None,
    );
    Ok(canvas)
}

/// Validates and normalizes `#RGB`, `#RRGGBB`, or `#RRGGBBAA` to `#RRGGBB` / `#RRGGBBAA`.
fn normalize_hex_color(raw: &str) -> Option<String> {
    let hex = raw.strip_prefix('#')?;
    if !hex.bytes().all(|b| b.is_ascii_hexdigit()) {
        return None;
    }
    match hex.len() {
        3 => {
            let mut out = String::with_capacity(7);
            out.push('#');
            for ch in hex.chars() {
                out.push(ch);
                out.push(ch);
            }
            Some(out)
        }
        6 | 8 => Some(raw.to_string()),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::protocol::RenderStyle;
    use tiny_skia::PremultipliedColorU8;

    fn default_style() -> RenderStyle {
        RenderStyle {
            fg: "#cdd6f4".to_string(),
            px_per_pt: 2.6,
            cell_px: [10, 21],
            max_px: [900, 420],
        }
    }

    fn decode_png_dims(b64: &str) -> (u32, u32, Vec<u8>) {
        let bytes = BASE64.decode(b64).expect("valid base64");
        assert!(
            bytes.starts_with(b"\x89PNG\r\n\x1a\n"),
            "valid PNG signature"
        );
        assert_eq!(&bytes[12..16], b"IHDR");
        let w = u32::from_be_bytes([bytes[16], bytes[17], bytes[18], bytes[19]]);
        let h = u32::from_be_bytes([bytes[20], bytes[21], bytes[22], bytes[23]]);
        (w, h, bytes)
    }

    fn render_decoded(renderer: &mut Renderer, req: &RenderRequest) -> (Pixmap, u32, u32) {
        let (png_b64, w, h) = renderer.render(req).expect("render succeeds");
        let (ihdr_w, ihdr_h, png_bytes) = decode_png_dims(&png_b64);
        assert_eq!((w, h), (ihdr_w, ihdr_h), "reported size matches IHDR");
        let pixmap = Pixmap::decode_png(&png_bytes).expect("tiny-skia decodes PNG");
        assert_eq!((pixmap.width(), pixmap.height()), (w, h));
        (pixmap, w, h)
    }

    /// Inclusive `(x0, y0, x1, y1)` bounding box of every non-transparent pixel.
    fn ink_bbox(pixmap: &Pixmap) -> (u32, u32, u32, u32) {
        let (mut x0, mut y0, mut x1, mut y1) = (u32::MAX, u32::MAX, 0, 0);
        for y in 0..pixmap.height() {
            for x in 0..pixmap.width() {
                if alpha_at(pixmap, x, y) > 0 {
                    x0 = x0.min(x);
                    y0 = y0.min(y);
                    x1 = x1.max(x);
                    y1 = y1.max(y);
                }
            }
        }
        assert!(x0 != u32::MAX, "rendered image has no visible pixels");
        (x0, y0, x1, y1)
    }

    #[test]
    fn renders_latex_fraction_with_cursor_and_cell_alignment() {
        let mut renderer = Renderer::new();
        let req = RenderRequest {
            id: 42,
            lang: Lang::Latex,
            display: false,
            source: r"\frac{a}{b+\mathpeekcursor }".to_string(),
            preamble: None,
            root: None,
            style: default_style(),
        };
        let (png_b64, w, h) = renderer.render(&req).expect("latex render succeeds");
        let (ihdr_w, ihdr_h, _) = decode_png_dims(&png_b64);
        assert_eq!(w, ihdr_w);
        assert_eq!(h, ihdr_h);
        assert_eq!(w % 10, 0);
        assert_eq!(h % 21, 0);
        assert!(w > 0 && h > 0);
    }

    #[test]
    fn renders_latex_aligned_matrix_sqrt_and_sum() {
        let mut renderer = Renderer::new();
        for src in [
            r"\sum_{i=1}^{n} \sqrt[3]{x_i} + \begin{pmatrix} 1 & 2 \\ 3 & 4 \end{pmatrix}",
            r"\begin{align} a &= b + c \\ d &= \frac{1}{2} \end{align}",
            r"\begin{gather} x^2 + y^2 = z^2 \\ \alpha + \beta \end{gather}",
            r"\begin{cases} x & x > 0 \\ -x & x \le 0 \end{cases}",
            r"A \xrightarrow{f} B",
        ] {
            let req = RenderRequest {
                id: 1,
                lang: Lang::Latex,
                display: true,
                source: src.to_string(),
                preamble: None,
                root: None,
                style: default_style(),
            };
            let (png_b64, w, h) = renderer
                .render(&req)
                .unwrap_or_else(|e| panic!("failed for {src}: {e:?}"));
            let (ihdr_w, ihdr_h, _) = decode_png_dims(&png_b64);
            assert_eq!((w, h), (ihdr_w, ihdr_h));
            assert_eq!(w % 10, 0);
            assert_eq!(h % 21, 0);
        }
    }

    #[test]
    fn renders_latex_partial_operator() {
        let mut renderer = Renderer::new();
        let req = RenderRequest {
            id: 61,
            lang: Lang::Latex,
            display: false,
            source: r"\partial_{0} + \partial_{1}".to_string(),
            preamble: None,
            root: None,
            style: default_style(),
        };
        let (png_b64, w, h) = renderer
            .render(&req)
            .expect("latex partial operator renders with the diff fallback");
        let (ihdr_w, ihdr_h, _) = decode_png_dims(&png_b64);
        assert_eq!((w, h), (ihdr_w, ihdr_h));
        assert!(w > 0 && h > 0, "rendered image must have positive size");
    }

    #[test]
    fn renders_transparent_bg_and_visible_fg_pixels() {
        let mut renderer = Renderer::new();
        let req = RenderRequest {
            id: 50,
            lang: Lang::Latex,
            display: false,
            source: r"x + \mathpeekcursor y".to_string(),
            preamble: None,
            root: None,
            style: RenderStyle {
                fg: "#ff0000".to_string(),
                px_per_pt: 2.6,
                cell_px: [10, 21],
                max_px: [900, 420],
            },
        };
        let (png_b64, w, h) = renderer.render(&req).unwrap();
        let (_, _, png_bytes) = decode_png_dims(&png_b64);
        let decoded = Pixmap::decode_png(&png_bytes).expect("tiny-skia decodes PNG");
        assert_eq!((decoded.width(), decoded.height()), (w, h));
        // Top-left margin pixel must be transparent (alpha == 0)
        let corner = decoded.pixel(0, 0).unwrap();
        assert_eq!(corner.alpha(), 0);
        // At least some pixels must have non-zero alpha and red > 0
        assert!(
            decoded
                .pixels()
                .iter()
                .any(|p| p.alpha() > 0 && p.red() > 0 && p.blue() == 0)
        );
    }

    #[test]
    fn typst_resolves_relative_import_within_root() {
        let test_root = std::path::PathBuf::from(env!("CARGO_MANIFEST_DIR"))
            .join("target")
            .join("test_typst_root");
        std::fs::create_dir_all(&test_root).unwrap();
        let defs_path = test_root.join("defs.typ");
        std::fs::write(&defs_path, "#let myvec(x) = math.bold(math.upright(x))\n").unwrap();

        let mut renderer = Renderer::new();
        let req = RenderRequest {
            id: 51,
            lang: Lang::Typst,
            display: false,
            source: "myvec(v) + #mathpeek-cursor; w".to_string(),
            preamble: Some("#import \"defs.typ\": *".to_string()),
            root: Some(test_root.to_str().unwrap().to_string()),
            style: default_style(),
        };
        let res = renderer.render(&req);
        let _ = std::fs::remove_dir_all(&test_root);

        let (png_b64, w, h) = res.expect("relative import inside root succeeds");
        let (ihdr_w, ihdr_h, _) = decode_png_dims(&png_b64);
        assert_eq!((w, h), (ihdr_w, ihdr_h));
        assert_eq!(w % 10, 0);
        assert_eq!(h % 21, 0);
    }

    #[test]
    fn renders_typst_with_preamble_and_cursor() {
        let mut renderer = Renderer::new();
        let req = RenderRequest {
            id: 43,
            lang: Lang::Typst,
            display: true,
            source: "vb(x) = sum_(i=1)^n #mathpeek-cursor; x_i".to_string(),
            preamble: Some("#let vb(x) = math.bold(math.upright(x))".to_string()),
            root: None,
            style: default_style(),
        };
        let (png_b64, w, h) = renderer.render(&req).expect("typst render succeeds");
        let (ihdr_w, ihdr_h, _) = decode_png_dims(&png_b64);
        assert_eq!((w, h), (ihdr_w, ihdr_h));
        assert_eq!(w % 10, 0);
        assert_eq!(h % 21, 0);
    }

    #[test]
    fn downscales_when_exceeding_max_px_and_keeps_cell_alignment() {
        let mut renderer = Renderer::new();
        let req = RenderRequest {
            id: 44,
            lang: Lang::Typst,
            display: true,
            source: "a + b + c + d + e + f + g + h + i + j + k + l + m + n".to_string(),
            preamble: None,
            root: None,
            style: RenderStyle {
                fg: "#cdd6f4".to_string(),
                px_per_pt: 5.0,
                cell_px: [10, 20],
                max_px: [120, 60],
            },
        };
        let (_, w, h) = renderer.render(&req).expect("scaled render succeeds");
        assert_eq!(w % 10, 0);
        assert_eq!(h % 20, 0);
        assert!(
            w <= 120,
            "downscaled width must not exceed max_px 120, got {w}"
        );
        assert!(
            h <= 60,
            "downscaled height must not exceed max_px 60, got {h}"
        );
        assert!(
            w >= 10,
            "downscaled width must keep at least one cell, got {w}"
        );
        assert!(
            h >= 20,
            "downscaled height must keep at least one cell, got {h}"
        );
    }

    #[test]
    fn downscale_respects_budget_that_is_not_a_cell_multiple() {
        let mut renderer = Renderer::new();
        let req = RenderRequest {
            id: 55,
            lang: Lang::Typst,
            display: true,
            source: "a + b + c + d + e + f + g + h + i + j + k + l + m + n".to_string(),
            preamble: None,
            root: None,
            style: RenderStyle {
                fg: "#cdd6f4".to_string(),
                px_per_pt: 5.0,
                cell_px: [10, 20],
                max_px: [125, 65],
            },
        };
        let (_, w, h) = renderer.render(&req).expect("scaled render succeeds");
        assert_eq!(w % 10, 0);
        assert_eq!(h % 20, 0);
        assert!(w <= 125, "width must stay within max_px 125, got {w}");
        assert!(h <= 65, "height must stay within max_px 65, got {h}");
    }

    #[test]
    fn budget_smaller_than_one_cell_renders_exactly_one_cell() {
        let mut renderer = Renderer::new();
        let req = RenderRequest {
            id: 56,
            lang: Lang::Latex,
            display: false,
            source: r"\frac{a}{b}".to_string(),
            preamble: None,
            root: None,
            style: RenderStyle {
                fg: "#cdd6f4".to_string(),
                px_per_pt: 2.6,
                cell_px: [10, 21],
                max_px: [5, 5],
            },
        };
        let (_, w, h) = renderer.render(&req).expect("tiny budget render succeeds");
        assert_eq!(
            (w, h),
            (10, 21),
            "budget below one cell still yields one cell"
        );
    }

    /// Marks the top-left and bottom-right pixel of a fresh pixmap so placements are
    /// observable without depending on any renderer output.
    fn corner_marked_pixmap(w: u32, h: u32) -> Pixmap {
        let mut pixmap = Pixmap::new(w, h).expect("pixmap");
        let marker = PremultipliedColorU8::from_rgba(255, 0, 0, 255).expect("valid rgba");
        for (x, y) in [(0u32, 0u32), (w - 1, h - 1)] {
            pixmap.pixels_mut()[(y * w + x) as usize] = marker;
        }
        pixmap
    }

    fn alpha_at(pixmap: &Pixmap, x: u32, y: u32) -> u8 {
        pixmap.pixel(x, y).expect("pixel in bounds").alpha()
    }

    #[test]
    fn place_on_cell_canvas_centers_even_padding() {
        let canvas = place_on_cell_canvas(corner_marked_pixmap(36, 20), 40, 40).unwrap();
        assert_eq!((canvas.width(), canvas.height()), (40, 40));
        // Padding of 4px horizontally and 20px vertically splits 2/4 and 10/10.
        assert_eq!(
            alpha_at(&canvas, 0, 0),
            0,
            "canvas corner stays transparent"
        );
        assert_eq!(alpha_at(&canvas, 1, 10), 0, "left padding is untouched");
        assert_eq!(
            alpha_at(&canvas, 2, 10),
            255,
            "raw top-left lands at (2, 10)"
        );
        assert_eq!(
            alpha_at(&canvas, 37, 29),
            255,
            "raw bottom-right lands at (37, 29)"
        );
        assert_eq!(alpha_at(&canvas, 38, 29), 0, "right padding is untouched");
        assert_eq!(
            alpha_at(&canvas, 39, 39),
            0,
            "canvas corner stays transparent"
        );
    }

    #[test]
    fn place_on_cell_canvas_puts_odd_padding_on_the_far_edge() {
        let canvas = place_on_cell_canvas(corner_marked_pixmap(35, 21), 40, 40).unwrap();
        assert_eq!((canvas.width(), canvas.height()), (40, 40));
        // 5px of horizontal and 19px of vertical padding: the extra pixel goes right/bottom.
        assert_eq!(alpha_at(&canvas, 2, 9), 255, "raw top-left lands at (2, 9)");
        assert_eq!(
            alpha_at(&canvas, 36, 29),
            255,
            "raw bottom-right lands at (36, 29)"
        );
        assert_eq!(alpha_at(&canvas, 0, 0), 0, "no top-left hugging");
        assert_eq!(
            alpha_at(&canvas, 1, 9),
            0,
            "left padding is the smaller half"
        );
        assert_eq!(
            alpha_at(&canvas, 37, 29),
            0,
            "right padding is the larger half"
        );
        assert_eq!(
            alpha_at(&canvas, 39, 39),
            0,
            "canvas corner stays transparent"
        );
        assert_eq!(
            canvas.pixels().iter().filter(|p| p.alpha() > 0).count(),
            2,
            "exactly the two markers survive the blit"
        );
    }

    #[test]
    fn place_on_cell_canvas_is_identity_when_already_aligned() {
        let canvas = place_on_cell_canvas(corner_marked_pixmap(40, 40), 40, 40).unwrap();
        assert_eq!((canvas.width(), canvas.height()), (40, 40));
        assert_eq!(
            alpha_at(&canvas, 0, 0),
            255,
            "already-aligned raster is reused as-is"
        );
        assert_eq!(
            alpha_at(&canvas, 39, 39),
            255,
            "already-aligned raster is reused as-is"
        );
    }

    #[test]
    fn rendered_image_is_centered_inside_the_cell_canvas() {
        // A `1x1` cell makes alignment the identity (`align_up(v, 1) == v`), so the same
        // request rendered that way exposes the raw raster. Comparing the ink bounding
        // boxes of both renders pins the exact shift applied inside the cell canvas:
        // centering moves the ink by half the leftover padding, top-left placement moves
        // it by nothing.
        let mut renderer = Renderer::new();
        let source = r"\frac{a}{b + c} + \sqrt{x}".to_string();
        let request = |cell_px: [u32; 2]| RenderRequest {
            id: 58,
            lang: Lang::Latex,
            display: true,
            source: source.clone(),
            preamble: None,
            root: None,
            style: RenderStyle {
                fg: "#cdd6f4".to_string(),
                px_per_pt: 2.6,
                cell_px,
                max_px: [900, 420],
            },
        };

        let (aligned, w, h) = render_decoded(&mut renderer, &request([10, 20]));
        let (raw, raw_w, raw_h) = render_decoded(&mut renderer, &request([1, 1]));

        // Canvas contract: whole-cell multiple of the requested cell and within max_px.
        assert_eq!(w % 10, 0, "aligned width {w} must be a multiple of cell_w");
        assert_eq!(h % 20, 0, "aligned height {h} must be a multiple of cell_h");
        assert!(
            w <= 900 && h <= 420,
            "canvas {w}x{h} must stay within max_px [900, 420]"
        );
        assert!(
            w >= raw_w && h >= raw_h,
            "canvas {w}x{h} must cover the raw raster {raw_w}x{raw_h}"
        );

        let offset_x = (w - raw_w) / 2;
        let offset_y = (h - raw_h) / 2;
        assert!(
            offset_x > 0 || offset_y > 0,
            "fixture needs real padding: raw {raw_w}x{raw_h} vs canvas {w}x{h}"
        );

        let (ax0, ay0, ax1, ay1) = ink_bbox(&aligned);
        let (bx0, by0, bx1, by1) = ink_bbox(&raw);
        assert_eq!(
            (ax0, ay0),
            (bx0 + offset_x, by0 + offset_y),
            "ink must sit half the leftover padding away from the top-left corner"
        );
        assert_eq!(
            (ax1 - ax0, ay1 - ay0),
            (bx1 - bx0, by1 - by0),
            "blitting must not rescale the raster"
        );
        assert_ne!(
            (ax0, ay0),
            (bx0, by0),
            "centered ink must not stay flush against the top-left corner"
        );
    }

    #[test]
    fn cell_aligned_limit_floors_to_whole_cells() {
        assert_eq!(cell_aligned_limit(900, 10), 900);
        assert_eq!(cell_aligned_limit(905, 10), 900);
        assert_eq!(cell_aligned_limit(125, 10), 120);
        assert_eq!(cell_aligned_limit(65, 20), 60);
        assert_eq!(cell_aligned_limit(10, 10), 10);
        assert_eq!(cell_aligned_limit(5, 10), 10, "at least one cell");
    }

    #[test]
    fn scale_trigger_covers_the_exact_budget_boundary() {
        // `nat == limit` must scale: `typst_render` rounds in `f32` and may emit one more
        // pixel, which would otherwise trip the aligned-canvas debug assertions.
        assert!(exceeds_pixel_budget(900.0, 900), "nat == limit must scale");
        assert!(
            exceeds_pixel_budget(900.0 + 1e-9, 900),
            "float noise above limit must scale"
        );
        assert!(exceeds_pixel_budget(901.0, 900));
        assert!(
            !exceeds_pixel_budget(899.0, 900),
            "below the limit stays untouched"
        );
        assert!(!exceeds_pixel_budget(0.0, 1));
    }

    #[test]
    fn strips_missing_preview_import_and_retries() {
        let mut renderer = Renderer::new();
        let req = RenderRequest {
            id: 45,
            lang: Lang::Typst,
            display: false,
            source: "x^2 + y^2".to_string(),
            preamble: Some(
                "#import \"@preview/nonexistent-pkg:9.9.9\": *\n#let myvar = 1".to_string(),
            ),
            root: None,
            style: default_style(),
        };
        let (_, w, h) = renderer
            .render(&req)
            .expect("retry after stripping @preview import succeeds");
        assert_eq!(w % 10, 0);
        assert_eq!(h % 21, 0);
    }

    #[test]
    fn renders_latex_with_unknown_commands_as_placeholders() {
        let mut renderer = Renderer::new();
        let req = RenderRequest {
            id: 62,
            lang: Lang::Latex,
            display: true,
            source: r"S_{\text{FI}} = \frac{ir}{2}\int d^{2}x \Tr \Upsilon".to_string(),
            preamble: None,
            root: None,
            style: default_style(),
        };
        let (png_b64, w, h) = renderer
            .render(&req)
            .expect("unknown LaTeX commands fall back and render");
        let (ihdr_w, ihdr_h, png_bytes) = decode_png_dims(&png_b64);
        assert_eq!((w, h), (ihdr_w, ihdr_h));
        assert!(w > 0 && h > 0, "rendered image must have positive size");
        let pixmap = Pixmap::decode_png(&png_bytes).expect("output must be a valid PNG");
        assert!(
            pixmap
                .pixels()
                .iter()
                .any(|p| p.alpha() > 0 && p.red() > p.green() && p.red() > p.blue()),
            "unknown-command placeholder must render in red"
        );
    }

    #[test]
    fn renders_latex_with_unknown_environments_as_placeholders() {
        let mut renderer = Renderer::new();
        let req = RenderRequest {
            id: 63,
            lang: Lang::Latex,
            display: true,
            source:
                r"(\lambda,\mu,\nu)=(\varnothing,\varnothing,\begin{tikzpicture}\draw (0,0) rectangle (1,1);\end{tikzpicture})"
                    .to_string(),
            preamble: None,
            root: None,
            style: default_style(),
        };
        let (png_b64, w, h) = renderer
            .render(&req)
            .expect("unknown LaTeX environment falls back and renders");
        let (ihdr_w, ihdr_h, png_bytes) = decode_png_dims(&png_b64);
        assert_eq!((w, h), (ihdr_w, ihdr_h));
        assert!(w > 0 && h > 0, "rendered image must have positive size");
        let pixmap = Pixmap::decode_png(&png_bytes).expect("output must be a valid PNG");
        assert!(
            pixmap
                .pixels()
                .iter()
                .any(|p| p.alpha() > 0 && p.red() > p.green() && p.red() > p.blue()),
            "unknown-environment placeholder must render in red"
        );
    }

    #[test]
    fn invalid_syntax_returns_error() {
        let mut renderer = Renderer::new();
        let bad_latex = RenderRequest {
            id: 46,
            lang: Lang::Latex,
            display: false,
            source: r"\end{}".to_string(),
            preamble: None,
            root: None,
            style: default_style(),
        };
        let (kind, _) = renderer.render(&bad_latex).unwrap_err();
        assert_eq!(kind, ErrorKind::Convert);

        let bad_typst = RenderRequest {
            id: 47,
            lang: Lang::Typst,
            display: false,
            source: "frac(a, ".to_string(),
            preamble: None,
            root: None,
            style: default_style(),
        };
        let (kind, _) = renderer.render(&bad_typst).unwrap_err();
        assert_eq!(kind, ErrorKind::Compile);
    }
}
