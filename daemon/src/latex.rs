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

/// Convert macro-expanded LaTeX math content (without outer `$` delimiters)
/// into Typst math syntax using mitex with `\mathpeekcursor` registered.
pub fn convert_math(source: &str) -> Result<String, String> {
    let normalized = normalize_math_envs(source);
    let trimmed = normalized.trim();
    if trimmed.is_empty() {
        return Err("empty latex math source".to_string());
    }
    let encoded = encode_cursor_sentinel(trimmed);
    let converted = mitex::convert_math(&encoded, Some(MATHPEEK_SPEC.clone()))?;
    Ok(converted.replace(CURSOR_SENTINEL, CURSOR_TYPST))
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
    fn rejects_invalid_latex_syntax() {
        let res = convert_math(r"\unknownlatexcommand{a}");
        assert!(
            res.is_err(),
            "expected convert error on unknown command, got {res:?}"
        );
    }
}
