use std::sync::LazyLock;

use fxhash::FxHashMap;
use mitex::{ArgPattern, ArgShape, CmdShape, CommandSpec, CommandSpecItem};
use mitex_spec_gen::DEFAULT_SPEC;

static MATHPEEK_SPEC: LazyLock<CommandSpec> = LazyLock::new(|| {
    let mut commands: FxHashMap<String, CommandSpecItem> = DEFAULT_SPEC
        .items()
        .map(|(k, v)| (k.to_string(), v.clone()))
        .collect();

    commands.insert(
        "mathpeekcursor".to_string(),
        CommandSpecItem::Cmd(CmdShape {
            args: ArgShape::Right {
                pattern: ArgPattern::None,
            },
            alias: Some("#mathpeek-cursor;".to_string()),
        }),
    );

    CommandSpec::new(commands)
});

/// Normalize top-level LaTeX math environments before passing to mitex:
/// - `equation` / `equation*` are unwrapped to bare math content
/// - `align` / `align*` / `flalign` / `flalign*` / `eqnarray` / `eqnarray*` -> `aligned`
/// - `gather` / `gather*` / `multline` / `multline*` -> `gathered`
pub fn normalize_math_envs(source: &str) -> String {
    let mut out = source.to_string();

    for env in ["equation*", "equation"] {
        let begin = format!("\\begin{{{env}}}");
        let end = format!("\\end{{{env}}}");
        out = out.replace(&begin, "").replace(&end, "");
    }

    for (from, to) in [
        ("align*", "aligned"),
        ("align", "aligned"),
        ("flalign*", "aligned"),
        ("flalign", "aligned"),
        ("eqnarray*", "aligned"),
        ("eqnarray", "aligned"),
        ("gather*", "gathered"),
        ("gather", "gathered"),
        ("multline*", "gathered"),
        ("multline", "gathered"),
    ] {
        let begin_from = format!("\\begin{{{from}}}");
        let end_from = format!("\\end{{{from}}}");
        let begin_to = format!("\\begin{{{to}}}");
        let end_to = format!("\\end{{{to}}}");
        out = out
            .replace(&begin_from, &begin_to)
            .replace(&end_from, &end_to);
    }

    out
}

const CURSOR_SENTINEL: char = '\u{E000}';
const CURSOR_TYPST: &str = "#mathpeek-cursor;";

/// Maximum number of unknown-command placeholders substituted before giving up
/// and returning the original MiTeX error.
pub const MAX_UNKNOWN_CMD_FALLBACKS: usize = 16;

/// Low-level TeX spacing primitives MiTeX does not implement, paired with a flag
/// telling whether TeX also accepts `plus <dimen>` / `minus <dimen>` glue.
const SPACING_PRIMITIVES: [(&[u8], bool); 4] = [
    (b"\\mkern", false),
    (b"\\kern", false),
    (b"\\mskip", true),
    (b"\\hskip", true),
];

/// TeX units accepted after a dimension value. Two ASCII letters each, so a
/// match always ends on a character boundary.
const TEX_UNITS: [&[u8]; 12] = [
    b"mu", b"pt", b"em", b"ex", b"in", b"cm", b"mm", b"bp", b"dd", b"cc", b"sp", b"pc",
];

/// Glue keywords that may follow the natural width of `\mskip` / `\hskip`.
const GLUE_KEYWORDS: [&[u8]; 2] = [b"plus", b"minus"];

fn skip_hspace(bytes: &[u8], mut i: usize) -> usize {
    while matches!(bytes.get(i), Some(b' ' | b'\t')) {
        i += 1;
    }
    i
}

/// Parse `[+|-]? <number> [<hspace>] <unit>` at `i`, returning the index just
/// past the unit. Returns `None` when there is no well-formed dimension, so the
/// caller can leave the source untouched.
fn parse_tex_dimen(bytes: &[u8], i: usize) -> Option<usize> {
    let mut i = skip_hspace(bytes, i);
    if matches!(bytes.get(i), Some(b'+' | b'-')) {
        i = skip_hspace(bytes, i + 1);
    }

    // A number is `123`, `1.5`, or `.5` — at least one digit overall.
    let mut has_digit = false;
    while matches!(bytes.get(i), Some(b'0'..=b'9')) {
        has_digit = true;
        i += 1;
    }
    if matches!(bytes.get(i), Some(b'.')) {
        i += 1;
        while matches!(bytes.get(i), Some(b'0'..=b'9')) {
            has_digit = true;
            i += 1;
        }
    }
    if !has_digit {
        return None;
    }

    i = skip_hspace(bytes, i);

    let unit = bytes.get(i..i + 2)?;
    if !unit.iter().all(u8::is_ascii_alphabetic) {
        return None;
    }
    // A letter right after the unit means we are eating the head of a word
    // (`\kern 1index`), not a dimension.
    if matches!(bytes.get(i + 2), Some(c) if c.is_ascii_alphabetic()) {
        return None;
    }
    if !TEX_UNITS.contains(&unit) {
        return None;
    }

    Some(i + 2)
}

/// Parse a dimension plus any `plus`/`minus` glue that TeX allows for skip
/// primitives, returning the index just past the last consumed token.
fn parse_tex_glue(bytes: &[u8], i: usize) -> Option<usize> {
    let mut i = parse_tex_dimen(bytes, i)?;

    loop {
        let at = skip_hspace(bytes, i);
        let mut advanced = None;
        for keyword in GLUE_KEYWORDS {
            if bytes.get(at..at + keyword.len()) != Some(keyword) {
                continue;
            }
            let after = at + keyword.len();
            if matches!(bytes.get(after), Some(c) if c.is_ascii_alphabetic()) {
                continue;
            }
            if let Some(end) = parse_tex_dimen(bytes, after) {
                advanced = Some(end);
                break;
            }
        }
        match advanced {
            Some(end) => i = end,
            None => return Some(i),
        }
    }
}

/// Strip TeX low-level unparenthesized spacing primitives (`\mkern`, `\kern`,
/// `\mskip`, `\hskip`) together with their dimension arguments, which MiTeX
/// cannot represent. Anything that is not a well-formed primitive+dimen is kept
/// verbatim, and escaped occurrences (`\\mkern`) are left alone.
pub fn strip_tex_spacing_primitives(input: &str) -> String {
    let bytes = input.as_bytes();
    let mut out = String::with_capacity(input.len());
    let mut copied = 0;
    let mut i = 0;

    while i < bytes.len() {
        if bytes[i] != b'\\' {
            i += 1;
            continue;
        }

        // A run of n backslashes is (n-1)/2 `\\` line breaks plus, when n is
        // odd, a real control-sequence prefix at its last backslash.
        let run = bytes[i..].iter().take_while(|&&b| b == b'\\').count();
        if run % 2 == 1 {
            let command_start = i + run - 1;
            if let Some(end) = match_spacing_primitive(bytes, command_start) {
                out.push_str(&input[copied..command_start]);
                copied = end;
                i = end;
                continue;
            }
        }
        i += run;
    }

    out.push_str(&input[copied..]);
    out
}

/// Match one spacing primitive at `start` (a backslash) and return the index
/// just past its dimension argument, or `None` when this is some other command
/// such as `\kernel`.
fn match_spacing_primitive(bytes: &[u8], start: usize) -> Option<usize> {
    for (name, has_glue) in SPACING_PRIMITIVES {
        if bytes.get(start..start + name.len()) != Some(name) {
            continue;
        }
        let after = start + name.len();
        if matches!(bytes.get(after), Some(c) if c.is_ascii_alphabetic()) {
            continue;
        }
        return if has_glue {
            parse_tex_glue(bytes, after)
        } else {
            parse_tex_dimen(bytes, after)
        };
    }
    None
}

/// Replace `\mathpeekcursor` control-word occurrences with a single PUA sentinel
/// character so `mitex` preserves exact attachment/argument structure even though
/// `mitex 0.2.4`'s internal `TypstRepr` hardcodes `DEFAULT_SPEC`.
fn encode_cursor_sentinel(source: &str) -> String {
    let target = r"\mathpeekcursor";
    let mut out = String::with_capacity(source.len());
    let mut rest = source;

    while let Some(idx) = rest.find(target) {
        // Count preceding backslashes to distinguish `\\mathpeekcursor` from `\mathpeekcursor`.
        let prefix = &rest[..idx];
        let backslashes = prefix.bytes().rev().take_while(|&b| b == b'\\').count();
        let after_idx = idx + target.len();
        let next_char = rest[after_idx..].chars().next();
        let is_control_word_boundary = !matches!(next_char, Some(c) if c.is_ascii_alphabetic());

        if backslashes % 2 == 0 && is_control_word_boundary {
            out.push_str(prefix);
            out.push(CURSOR_SENTINEL);
            let mut tail = &rest[after_idx..];
            // Consume whitespace immediately terminating the `\mathpeekcursor` control word.
            let ws_len = tail
                .bytes()
                .take_while(|&b| b == b' ' || b == b'\t')
                .count();
            tail = &tail[ws_len..];
            rest = tail;
        } else {
            out.push_str(&rest[..after_idx]);
            rest = &rest[after_idx..];
        }
    }

    out.push_str(rest);
    out
}

/// Preprocess LaTeX math source before `mitex` conversion: normalize top-level
/// environments and drop spacing primitives MiTeX cannot parse.
pub fn normalize_latex(source: &str) -> String {
    strip_tex_spacing_primitives(&normalize_math_envs(source))
}

/// Extract the command name from a MiTeX `unknown command: \<name>` error.
///
/// A control word name is a run of ASCII letters; a control symbol name is a
/// single arbitrary character. Returns `None` when the message is not an
/// unknown-command error.
fn unknown_command_name(msg: &str) -> Option<&str> {
    const MARKER: &str = "unknown command: \\";
    let rest = msg.split_once(MARKER)?.1;
    let first = rest.chars().next()?;
    let mut end = first.len_utf8();
    if first.is_ascii_alphabetic() {
        for (idx, ch) in rest.char_indices().skip(1) {
            if ch.is_ascii_alphabetic() {
                end = idx + ch.len_utf8();
            } else {
                break;
            }
        }
    }
    Some(&rest[..end])
}

/// Extract the environment name from a MiTeX `unknown environment: \env` error.
///
/// Both the `\tikzpicture` form emitted by MiTeX and a bare `tikzpicture` form
/// are accepted. Returns `None` when the message is not an unknown-environment
/// error.
fn unknown_environment_name(msg: &str) -> Option<&str> {
    const MARKER: &str = "unknown environment: ";
    let rest = msg.split_once(MARKER)?.1;
    let rest = rest.strip_prefix('\\').unwrap_or(rest);
    let end = rest
        .char_indices()
        .find(|&(_, ch)| ch.is_whitespace() || ch == '}' || ch == '\\')
        .map_or(rest.len(), |(idx, _)| idx);
    if end == 0 {
        return None;
    }
    Some(&rest[..end])
}

/// Typst-side replacement for an unknown command: a conspicuous red upright
/// literal rendering of the original control sequence.
fn unknown_command_placeholder(name: &str) -> String {
    format!(r"\textcolor{{red}}{{\text{{\textbackslash {name}}}}}")
}

/// Replace unescaped `\<name>` occurrences with `unknown_command_placeholder`.
///
/// A letter command name must not be followed by an ASCII letter, so `\Tr`
/// does not clobber `\Trace`. The backslash run ending at the candidate must
/// have odd length, so `\\Tr` (a line break followed by text) is untouched.
fn replace_unknown_command(source: &str, name: &str) -> String {
    let target = format!("\\{name}");
    let replacement = unknown_command_placeholder(name);
    let name_is_letter_command = name.chars().next().is_some_and(|c| c.is_ascii_alphabetic());

    let mut out = String::with_capacity(source.len());
    let mut rest = source;
    let mut changed = false;

    while let Some(idx) = rest.find(&target) {
        let prefix = &rest[..idx];
        let preceding_backslashes = prefix.bytes().rev().take_while(|&b| b == b'\\').count();
        let after_idx = idx + target.len();
        let tail = &rest[after_idx..];
        let boundary_ok = !name_is_letter_command
            || !matches!(tail.chars().next(), Some(c) if c.is_ascii_alphabetic());

        if (preceding_backslashes + 1) % 2 == 1 && boundary_ok {
            out.push_str(prefix);
            out.push_str(&replacement);
            changed = true;
        } else {
            out.push_str(&rest[..after_idx]);
        }
        rest = tail;
    }

    out.push_str(rest);
    if changed { out } else { source.to_string() }
}

/// Whether the `\` at byte offset `idx` starts a real control sequence rather
/// than being escaped by a preceding even-length backslash run.
fn is_unescaped_backslash_at(input: &str, idx: usize) -> bool {
    let preceding = input[..idx]
        .bytes()
        .rev()
        .take_while(|&b| b == b'\\')
        .count();
    preceding % 2 == 0
}

/// Find the first unescaped occurrence of `needle` at or after byte offset `from`.
fn find_unescaped(haystack: &str, needle: &str, from: usize) -> Option<usize> {
    let mut pos = from;
    while let Some(rel) = haystack[pos..].find(needle) {
        let idx = pos + rel;
        if is_unescaped_backslash_at(haystack, idx) {
            return Some(idx);
        }
        pos = idx + needle.len();
    }
    None
}

/// Replace every complete unescaped `\begin{<env>}...\end{<env>}` block with a
/// red upright placeholder `\textcolor{red}{\text{[<env>]}}`.
///
/// Same-name nesting is counted so an inner block does not terminate the outer
/// one. Blocks without a matching closing `\end{<env>}` are left untouched, so
/// incomplete syntax keeps surfacing the original error instead of silently
/// swallowing the body.
fn replace_unknown_environment(input: &str, env_name: &str) -> String {
    let begin = format!("\\begin{{{env_name}}}");
    let end = format!("\\end{{{env_name}}}");
    let placeholder = format!("\\textcolor{{red}}{{\\text{{[{env_name}]}}}}");

    let mut out = String::with_capacity(input.len());
    let mut copied = 0;
    let mut search_from = 0;
    let mut changed = false;

    while let Some(start) = find_unescaped(input, &begin, search_from) {
        let mut depth = 1usize;
        let mut cursor = start + begin.len();
        let mut block_end = None;

        loop {
            let next_begin = find_unescaped(input, &begin, cursor);
            let next_end = find_unescaped(input, &end, cursor);
            match (next_begin, next_end) {
                (Some(b), Some(e)) if b < e => {
                    depth += 1;
                    cursor = b + begin.len();
                }
                (_, Some(e)) => {
                    depth -= 1;
                    cursor = e + end.len();
                    if depth == 0 {
                        block_end = Some(cursor);
                        break;
                    }
                }
                _ => break,
            }
        }

        match block_end {
            Some(end_idx) => {
                out.push_str(&input[copied..start]);
                out.push_str(&placeholder);
                copied = end_idx;
                search_from = end_idx;
                changed = true;
            }
            // No closing environment: keep scanning after this `\begin` so an
            // unclosed outer block cannot hide a well-formed inner block.
            None => search_from = start + begin.len(),
        }
    }

    if !changed {
        return input.to_string();
    }
    out.push_str(&input[copied..]);
    out
}

/// Convert macro-expanded LaTeX math content (without outer `$` delimiters)
/// into Typst math syntax using mitex with `\mathpeekcursor` registered.
///
/// Unknown commands and unknown environments are replaced by red upright
/// placeholders and the conversion is retried, up to
/// `MAX_UNKNOWN_CMD_FALLBACKS` substitutions shared between both kinds.
pub fn convert_math(source: &str) -> Result<String, String> {
    let normalized = normalize_latex(source);
    let trimmed = normalized.trim();
    if trimmed.is_empty() {
        return Err("empty latex math source".to_string());
    }

    let mut current = trimmed.to_string();
    let mut fallbacks = 0;
    loop {
        let encoded = encode_cursor_sentinel(&current);
        match mitex::convert_math(&encoded, Some(MATHPEEK_SPEC.clone())) {
            Ok(converted) => return Ok(converted.replace(CURSOR_SENTINEL, CURSOR_TYPST)),
            Err(msg) => {
                if fallbacks >= MAX_UNKNOWN_CMD_FALLBACKS {
                    return Err(msg);
                }
                let replaced = if let Some(name) = unknown_command_name(&msg) {
                    replace_unknown_command(&current, name)
                } else if let Some(env) = unknown_environment_name(&msg) {
                    replace_unknown_environment(&current, env)
                } else {
                    return Err(msg);
                };
                if replaced == current {
                    return Err(msg);
                }
                current = replaced;
                fallbacks += 1;
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn converts_fraction_with_cursor_placeholder() {
        let out = convert_math(r"\frac{a}{b+\mathpeekcursor }").unwrap();
        assert!(out.contains("frac"), "expected frac in: {out}");
        assert!(
            out.contains("#mathpeek-cursor;"),
            "expected #mathpeek-cursor; in: {out}"
        );

        let sub = convert_math(r"x_\mathpeekcursor + \mathpeekcursor(y)").unwrap();
        assert!(
            sub.contains("#mathpeek-cursor;"),
            "expected #mathpeek-cursor; in subscript/prefix: {sub}"
        );
    }

    #[test]
    fn normalizes_align_and_gather_environments() {
        let aligned = normalize_math_envs(r"\begin{align*}a &= 1 \\ b &= 2\end{align*}");
        assert_eq!(aligned, r"\begin{aligned}a &= 1 \\ b &= 2\end{aligned}");

        let gathered = normalize_math_envs(r"\begin{gather}x + y \\ z\end{gather}");
        assert_eq!(gathered, r"\begin{gathered}x + y \\ z\end{gathered}");

        let eq = normalize_math_envs(r"\begin{equation}E = mc^2\end{equation}");
        assert_eq!(eq, "E = mc^2");
    }

    #[test]
    fn strips_mkern_padding_around_accent() {
        let stripped = strip_tex_spacing_primitives(
            r"\mkern 1.5mu\overline{\mkern-1.5mu\mathcal{D}\mkern-1.5mu}\mkern 1.5mu",
        );
        assert_eq!(stripped, r"\overline{\mathcal{D}}");

        let converted =
            convert_math(r"\mkern 1.5mu\overline{\mkern-1.5mu\mathcal{D}\mkern-1.5mu}\mkern 1.5mu")
                .unwrap();
        assert!(!converted.contains("1.5"), "leftover dimen in: {converted}");
        assert!(!converted.contains("mu"), "leftover unit in: {converted}");
        assert!(
            converted.contains("overline"),
            "expected overline in: {converted}"
        );
    }

    #[test]
    fn strips_kern_and_skip_glue() {
        assert_eq!(strip_tex_spacing_primitives(r"\kern-0.2em x"), " x");
        assert_eq!(
            strip_tex_spacing_primitives(r"a\mskip 3mu plus 1mu minus 1mu b"),
            "a b"
        );
        // `.5`-style shorthand, `plus`/`minus` in either order, missing glue.
        assert_eq!(
            strip_tex_spacing_primitives(r"\hskip .5pt minus 0.1pt plus 2pt x"),
            " x"
        );
        assert_eq!(
            strip_tex_spacing_primitives(r"a\hskip1.5em\quad b"),
            "a\\quad b"
        );
        assert_eq!(strip_tex_spacing_primitives(r"x\mskip 3mu y"), "x y");
    }

    #[test]
    fn keeps_commands_sharing_a_prefix_and_escaped_backslashes() {
        // `\kernel` must not be mistaken for `\kern`.
        assert_eq!(strip_tex_spacing_primitives(r"\kernel{x}"), r"\kernel{x}");
        // `\\mkern 1.5mu` is a line break followed by the literal text `mkern`.
        assert_eq!(
            strip_tex_spacing_primitives(r"\\mkern 1.5mu"),
            r"\\mkern 1.5mu"
        );
        // No dimension after the primitive: keep everything verbatim.
        assert_eq!(strip_tex_spacing_primitives(r"\mkern {x}"), r"\mkern {x}");
        assert_eq!(
            strip_tex_spacing_primitives(r"\kern 1index"),
            r"\kern 1index"
        );
    }

    #[test]
    fn falls_back_for_single_unknown_command() {
        let out = convert_math(r"\Tr").expect("unknown command falls back");
        assert!(out.contains("Tr"), "placeholder keeps command name: {out}");
        assert!(
            out.contains("colortext"),
            "placeholder is wrapped in a color: {out}"
        );
    }

    #[test]
    fn falls_back_for_single_symbol_unknown_command() {
        let out = convert_math(r"\0").expect("single-symbol unknown command falls back");
        assert!(out.contains('0'), "placeholder keeps symbol: {out}");
        assert!(
            out.contains("colortext"),
            "placeholder is wrapped in a color: {out}"
        );
    }

    #[test]
    fn falls_back_for_multiple_unknown_commands() {
        let out = convert_math(r"\Tr + \MyOp").expect("multiple unknown commands fall back");
        assert!(out.contains("Tr"), "first name kept: {out}");
        assert!(out.contains("MyOp"), "second name kept: {out}");
        assert!(!out.contains("MyOpTr"), "names stay separate: {out}");
    }

    #[test]
    fn unknown_command_prefix_does_not_clobber_longer_command() {
        assert_eq!(
            replace_unknown_command(r"\Tr + \Trace", "Tr"),
            r"\textcolor{red}{\text{\textbackslash Tr}} + \Trace"
        );
        // End-to-end: `\fr` is unknown but must not corrupt the known `\frac`.
        let out = convert_math(r"\fr + \frac{1}{2}").expect("prefix-protected fallback converts");
        assert!(out.contains("frac"), "known \\frac survives: {out}");
    }

    #[test]
    fn rejects_invalid_latex_syntax() {
        let res = convert_math(r"\end{}");
        assert!(
            res.is_err(),
            "expected convert error on malformed environment, got {res:?}"
        );
    }

    #[test]
    fn unknown_environment_name_accepts_optional_leading_backslash() {
        assert_eq!(
            unknown_environment_name(r"unknown environment: \tikzpicture"),
            Some("tikzpicture")
        );
        assert_eq!(
            unknown_environment_name("unknown environment: tikzpicture"),
            Some("tikzpicture")
        );
        assert_eq!(unknown_environment_name("unknown command: \\Tr"), None);
        assert_eq!(unknown_environment_name("unknown environment: "), None);
    }

    #[test]
    fn replaces_unknown_environment_block_with_red_placeholder() {
        assert_eq!(
            replace_unknown_environment(
                r"\begin{tikzpicture}\draw (0,0) rectangle (1,1);\end{tikzpicture}",
                "tikzpicture"
            ),
            r"\textcolor{red}{\text{[tikzpicture]}}"
        );
        assert_eq!(
            replace_unknown_environment(r"a\begin{tikzpicture}x\end{tikzpicture}b", "tikzpicture"),
            r"a\textcolor{red}{\text{[tikzpicture]}}b"
        );

        let out = convert_math(r"\begin{tikzpicture}\draw (0,0) rectangle (1,1);\end{tikzpicture}")
            .expect("unknown environment falls back");
        assert!(
            out.contains("tikzpicture"),
            "placeholder keeps env name: {out}"
        );
        assert!(
            out.contains("colortext"),
            "placeholder is wrapped in a color: {out}"
        );
    }

    #[test]
    fn unknown_environment_replacement_counts_same_name_nesting() {
        assert_eq!(
            replace_unknown_environment(r"a\begin{foo}1\begin{foo}2\end{foo}3\end{foo}b", "foo"),
            r"a\textcolor{red}{\text{[foo]}}b"
        );
        // A different environment name must not close the outer block.
        assert_eq!(
            replace_unknown_environment(r"\begin{foo}1\begin{bar}2\end{bar}3\end{foo}", "foo"),
            r"\textcolor{red}{\text{[foo]}}"
        );
    }

    #[test]
    fn unknown_environment_without_closing_end_is_left_untouched() {
        assert_eq!(
            replace_unknown_environment(r"\begin{tikzpicture}\draw (0,0);", "tikzpicture"),
            r"\begin{tikzpicture}\draw (0,0);"
        );
        assert_eq!(
            replace_unknown_environment(
                r"a\begin{tikzpicture}b\begin{tikzpicture}c\end{tikzpicture}",
                "tikzpicture"
            ),
            r"a\begin{tikzpicture}b\textcolor{red}{\text{[tikzpicture]}}"
        );
        // Escaped `\\begin` is a line break followed by literal text, not an environment.
        assert_eq!(
            replace_unknown_environment(r"a\\begin{tikzpicture}x\end{tikzpicture}", "tikzpicture"),
            r"a\\begin{tikzpicture}x\end{tikzpicture}"
        );
        let res = convert_math(r"\begin{tikzpicture}\draw (0,0);");
        assert!(
            res.is_err(),
            "unclosed environment must keep the original error, got {res:?}"
        );
    }

    #[test]
    fn falls_back_for_mixed_unknown_command_and_environment() {
        let out =
            convert_math(r"\Tr + \begin{tikzpicture}\draw (0,0) rectangle (1,1);\end{tikzpicture}")
                .expect("mixed unknown command and environment fall back");
        assert!(out.contains("Tr"), "unknown command keeps its name: {out}");
        assert!(
            out.contains("tikzpicture"),
            "unknown environment keeps its name: {out}"
        );
        assert!(
            !out.contains("begin") && !out.contains("draw"),
            "environment body must be replaced: {out}"
        );
    }
}
