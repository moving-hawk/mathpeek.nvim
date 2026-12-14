mod latex;
mod protocol;
mod render;
mod world;

use std::io::{self, BufRead, BufWriter, Write};

use protocol::{ErrorKind, HelloResponse, RenderResponse, Request, parse_request_line};
use render::Renderer;

/// Hard cap on a single NDJSON request line so one oversized (or unterminated) line
/// cannot exhaust daemon memory.
const MAX_LINE_BYTES: usize = 2 * 1024 * 1024;

/// Outcome of reading one bounded line from the request stream.
#[derive(Debug, PartialEq, Eq)]
enum LineRead {
    /// The stream ended before any byte of a line was seen.
    Eof,
    /// One complete line was stored in the buffer (terminator excluded).
    Line,
    /// The line exceeded the limit; the rest of it was drained and discarded.
    TooLong,
}

/// Reads one line into `buf` without its trailing `\n`, keeping at most `max` bytes.
/// An over-long line is drained up to and including its terminator so the next call
/// resumes at the following line; `buf` is left empty in that case.
fn read_line_bounded<R: BufRead>(
    reader: &mut R,
    buf: &mut Vec<u8>,
    max: usize,
) -> io::Result<LineRead> {
    buf.clear();
    let mut stored = 0usize;

    loop {
        let mut overflow = false;
        let newline_at;
        let take;
        {
            let chunk = match reader.fill_buf() {
                Ok(chunk) => chunk,
                Err(err) if err.kind() == io::ErrorKind::Interrupted => continue,
                Err(err) => return Err(err),
            };
            if chunk.is_empty() {
                return Ok(if stored == 0 {
                    LineRead::Eof
                } else {
                    LineRead::Line
                });
            }
            newline_at = chunk.iter().position(|&b| b == b'\n');
            take = newline_at.unwrap_or(chunk.len());
            if stored + take > max {
                overflow = true;
            } else {
                buf.extend_from_slice(&chunk[..take]);
                stored += take;
            }
        }

        if overflow {
            buf.clear();
            match newline_at {
                Some(_) => reader.consume(take + 1),
                None => {
                    reader.consume(take);
                    drain_until_newline(reader)?;
                }
            }
            return Ok(LineRead::TooLong);
        }

        match newline_at {
            Some(_) => {
                reader.consume(take + 1);
                return Ok(LineRead::Line);
            }
            None => reader.consume(take),
        }
    }
}

/// Discards buffered bytes up to and including the next `\n` (or end of stream).
fn drain_until_newline<R: BufRead>(reader: &mut R) -> io::Result<()> {
    loop {
        let (newline_at, take);
        {
            let chunk = match reader.fill_buf() {
                Ok(chunk) => chunk,
                Err(err) if err.kind() == io::ErrorKind::Interrupted => continue,
                Err(err) => return Err(err),
            };
            if chunk.is_empty() {
                return Ok(());
            }
            newline_at = chunk.iter().position(|&b| b == b'\n');
            // Consume the terminator itself, otherwise it stays buffered and the next
            // `read_line_bounded` would return an empty line instead of the next record.
            take = newline_at.map_or(chunk.len(), |pos| pos + 1);
        }
        reader.consume(take);
        if newline_at.is_some() {
            return Ok(());
        }
    }
}

fn write_response<W: Write, T: serde::Serialize>(writer: &mut W, resp: &T) -> io::Result<()> {
    serde_json::to_writer(&mut *writer, resp).map_err(io::Error::other)?;
    writer.write_all(b"\n")?;
    writer.flush()
}

fn handle_stream<R: BufRead, W: Write>(reader: R, writer: W) -> io::Result<()> {
    handle_stream_with_limit(reader, writer, MAX_LINE_BYTES)
}

fn handle_stream_with_limit<R: BufRead, W: Write>(
    mut reader: R,
    mut writer: W,
    max_line_bytes: usize,
) -> io::Result<()> {
    let mut renderer = Renderer::new();
    let mut line: Vec<u8> = Vec::new();

    loop {
        match read_line_bounded(&mut reader, &mut line, max_line_bytes)? {
            LineRead::Eof => break,
            LineRead::TooLong => {
                // Correlate with `id: 0`: the payload could not be parsed, so no id
                // exists. Keep reading subsequent lines instead of failing the stream.
                write_response(
                    &mut writer,
                    &RenderResponse::err(
                        0,
                        ErrorKind::Protocol,
                        format!("request line exceeds {max_line_bytes} bytes"),
                    ),
                )?;
            }
            LineRead::Line => {
                let trimmed = match std::str::from_utf8(&line) {
                    Ok(text) => text.trim(),
                    Err(_) => {
                        write_response(
                            &mut writer,
                            &RenderResponse::err(
                                0,
                                ErrorKind::Protocol,
                                "request line is not valid UTF-8",
                            ),
                        )?;
                        continue;
                    }
                };
                if trimmed.is_empty() {
                    continue;
                }

                match parse_request_line(trimmed) {
                    Ok(Request::Hello { protocol: _ }) => {
                        write_response(&mut writer, &HelloResponse::v1())?;
                    }
                    Ok(Request::Render(req)) => {
                        let id = req.id;
                        let resp = match renderer.render(&req) {
                            Ok((png, w, h)) => RenderResponse::ok(id, png, w, h),
                            Err((kind, msg)) => RenderResponse::err(id, kind, msg),
                        };
                        write_response(&mut writer, &resp)?;
                    }
                    Ok(Request::Shutdown) => break,
                    Err((id, msg)) => {
                        write_response(
                            &mut writer,
                            &RenderResponse::err(id, ErrorKind::Protocol, msg),
                        )?;
                    }
                }
            }
        }
    }

    Ok(())
}

fn main() {
    let stdin = io::stdin();
    let stdout = io::stdout();
    let reader = io::BufReader::new(stdin.lock());
    let writer = BufWriter::new(stdout.lock());

    if let Err(err) = handle_stream(reader, writer) {
        eprintln!("mathpeek-daemon I/O error: {err}");
        std::process::exit(1);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Cursor;

    const HELLO: &str = r##"{"type":"hello","protocol":1}"##;
    const SHUTDOWN: &str = r##"{"type":"shutdown"}"##;

    fn response_lines(output: &[u8]) -> Vec<serde_json::Value> {
        String::from_utf8(output.to_vec())
            .unwrap()
            .lines()
            .map(|line| serde_json::from_str(line).unwrap())
            .collect()
    }

    #[test]
    fn stdio_handshake_render_and_shutdown() {
        let input = concat!(
            r##"{"type":"hello","protocol":1}"##,
            "\n",
            r##"{"type":"render","id":1,"lang":"latex","display":false,"source":"\\frac{a}{b+\\mathpeekcursor }","style":{"fg":"#cdd6f4","px_per_pt":2.6,"cell_px":[10,21],"max_px":[900,420]}}"##,
            "\n",
            r##"{"type":"render","id":2,"lang":"typst","display":true,"source":"vb(x) = sum_(i=1)^n #mathpeek-cursor; x_i","preamble":"#let vb(x) = math.bold(math.upright(x))","style":{"fg":"#cdd6f4","px_per_pt":2.6,"cell_px":[10,21],"max_px":[900,420]}}"##,
            "\n",
            r##"{"type":"render","id":3,"lang":"typst","display":false,"source":"unclosed(","style":{"fg":"#cdd6f4","px_per_pt":2.6,"cell_px":[10,21],"max_px":[900,420]}}"##,
            "\n",
            r##"{"type":"shutdown"}"##,
            "\n",
            r##"{"type":"render","id":4,"lang":"latex","display":false,"source":"x","style":{"fg":"#cdd6f4","px_per_pt":2.6,"cell_px":[10,21],"max_px":[900,420]}}"##,
            "\n",
        );

        let mut output = Vec::new();
        handle_stream(Cursor::new(input.as_bytes()), &mut output).unwrap();
        let text = String::from_utf8(output).unwrap();
        let lines: Vec<&str> = text.lines().collect();
        assert_eq!(lines.len(), 4, "shutdown must stop reading further lines");

        let v0: serde_json::Value = serde_json::from_str(lines[0]).unwrap();
        assert_eq!(v0["type"], "hello");
        assert_eq!(v0["protocol"], 1);
        assert_eq!(v0["version"], "0.1.0");

        let v1: serde_json::Value = serde_json::from_str(lines[1]).unwrap();
        assert_eq!(v1["id"], 1);
        assert_eq!(v1["ok"], true);
        assert_eq!(v1["w"].as_u64().unwrap() % 10, 0);
        assert_eq!(v1["h"].as_u64().unwrap() % 21, 0);

        let v2: serde_json::Value = serde_json::from_str(lines[2]).unwrap();
        assert_eq!(v2["id"], 2);
        assert_eq!(v2["ok"], true);
        assert_eq!(v2["w"].as_u64().unwrap() % 10, 0);
        assert_eq!(v2["h"].as_u64().unwrap() % 21, 0);

        let v3: serde_json::Value = serde_json::from_str(lines[3]).unwrap();
        assert_eq!(v3["id"], 3);
        assert_eq!(v3["ok"], false);
        assert_eq!(v3["error"]["kind"], "compile");
    }

    #[test]
    fn read_line_bounded_accepts_line_at_exact_limit() {
        let mut reader = Cursor::new(b"12345678\nok\n".to_vec());
        let mut buf = Vec::new();

        assert_eq!(
            read_line_bounded(&mut reader, &mut buf, 8).unwrap(),
            LineRead::Line
        );
        assert_eq!(buf.as_slice(), b"12345678");

        assert_eq!(
            read_line_bounded(&mut reader, &mut buf, 8).unwrap(),
            LineRead::Line
        );
        assert_eq!(buf.as_slice(), b"ok");

        assert_eq!(
            read_line_bounded(&mut reader, &mut buf, 8).unwrap(),
            LineRead::Eof
        );
        assert!(buf.is_empty());
    }

    #[test]
    fn read_line_bounded_drains_oversized_lines() {
        let mut reader = Cursor::new(b"xxxxxxxxxx\n0123456789abcdef\nok\n".to_vec());
        let mut buf = Vec::new();

        assert_eq!(
            read_line_bounded(&mut reader, &mut buf, 4).unwrap(),
            LineRead::TooLong
        );
        assert!(buf.is_empty(), "oversized line must not be retained");
        assert_eq!(
            read_line_bounded(&mut reader, &mut buf, 4).unwrap(),
            LineRead::TooLong
        );
        assert_eq!(
            read_line_bounded(&mut reader, &mut buf, 4).unwrap(),
            LineRead::Line
        );
        assert_eq!(buf.as_slice(), b"ok");
    }

    #[test]
    fn read_line_bounded_drains_oversized_line_at_eof() {
        let mut reader = Cursor::new(b"yyyyyyyyyy".to_vec());
        let mut buf = Vec::new();

        assert_eq!(
            read_line_bounded(&mut reader, &mut buf, 4).unwrap(),
            LineRead::TooLong
        );
        assert!(buf.is_empty());
        assert_eq!(
            read_line_bounded(&mut reader, &mut buf, 4).unwrap(),
            LineRead::Eof
        );
    }

    #[test]
    fn read_line_bounded_drains_multi_chunk_oversized_line() {
        // An 8-byte read buffer forces the oversized line to span several `fill_buf`
        // chunks, so the terminator arrives in a later chunk than the overflow itself.
        let mut reader = std::io::BufReader::with_capacity(
            8,
            Cursor::new(b"xxxxxxxxxxxxxxxxxxxx\nok\n".to_vec()),
        );
        let mut buf = Vec::new();

        assert_eq!(
            read_line_bounded(&mut reader, &mut buf, 4).unwrap(),
            LineRead::TooLong
        );
        assert!(buf.is_empty(), "oversized line must not be retained");

        assert_eq!(
            read_line_bounded(&mut reader, &mut buf, 4).unwrap(),
            LineRead::Line
        );
        assert_eq!(
            buf.as_slice(),
            b"ok",
            "the drain must consume the terminator, not stop just before it"
        );
    }

    #[test]
    fn oversized_line_yields_protocol_error_and_stream_continues() {
        let input = format!(
            "{}\n{}\n{HELLO}\n{SHUTDOWN}\n",
            "x".repeat(64),
            "y".repeat(64),
        );
        let mut output = Vec::new();
        handle_stream_with_limit(Cursor::new(input.into_bytes()), &mut output, 32).unwrap();

        let values = response_lines(&output);
        assert_eq!(values.len(), 3, "two errors then the hello reply");
        for err in &values[..2] {
            assert_eq!(err["type"], "render");
            assert_eq!(err["id"], 0);
            assert_eq!(err["ok"], false);
            assert_eq!(err["error"]["kind"], "protocol");
            let msg = err["error"]["message"].as_str().unwrap();
            assert!(
                msg.contains("exceeds 32 bytes"),
                "unexpected message: {msg}"
            );
        }
        assert_eq!(values[2]["type"], "hello");
        assert_eq!(values[2]["protocol"], 1);
    }

    #[test]
    fn invalid_utf8_line_yields_protocol_error_and_stream_continues() {
        let mut input = vec![0xff, 0xfe, b'\n'];
        input.extend_from_slice(HELLO.as_bytes());
        input.push(b'\n');
        input.extend_from_slice(SHUTDOWN.as_bytes());
        input.push(b'\n');

        let mut output = Vec::new();
        handle_stream(Cursor::new(input), &mut output).unwrap();

        let values = response_lines(&output);
        assert_eq!(values.len(), 2);
        assert_eq!(values[0]["id"], 0);
        assert_eq!(values[0]["error"]["kind"], "protocol");
        assert!(
            values[0]["error"]["message"]
                .as_str()
                .unwrap()
                .contains("UTF-8")
        );
        assert_eq!(values[1]["type"], "hello");
    }
}
