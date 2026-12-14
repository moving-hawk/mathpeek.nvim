use serde::{Deserialize, Serialize};

pub const PROTOCOL_VERSION: u32 = 1;
pub const DAEMON_VERSION: &str = env!("CARGO_PKG_VERSION");

#[derive(Debug, Clone, Copy, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
pub enum Lang {
    Latex,
    Typst,
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq)]
pub struct RenderStyle {
    pub fg: String,
    pub px_per_pt: f64,
    pub cell_px: [u32; 2],
    pub max_px: [u32; 2],
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq)]
pub struct RenderRequest {
    pub id: u64,
    pub lang: Lang,
    pub display: bool,
    pub source: String,
    #[serde(default)]
    pub preamble: Option<String>,
    #[serde(default)]
    pub root: Option<String>,
    pub style: RenderStyle,
}

#[derive(Debug, Clone, Deserialize, PartialEq)]
#[serde(tag = "type", rename_all = "lowercase")]
pub enum Request {
    Hello { protocol: u32 },
    Render(RenderRequest),
    Shutdown,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
pub enum ErrorKind {
    Convert,
    Compile,
    Import,
    Timeout,
    Protocol,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ErrorBody {
    pub kind: ErrorKind,
    pub message: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct HelloResponse {
    #[serde(rename = "type")]
    pub msg_type: &'static str,
    pub protocol: u32,
    pub version: &'static str,
}

impl HelloResponse {
    pub fn v1() -> Self {
        Self {
            msg_type: "hello",
            protocol: PROTOCOL_VERSION,
            version: DAEMON_VERSION,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct RenderResponse {
    #[serde(rename = "type")]
    pub msg_type: &'static str,
    pub id: u64,
    pub ok: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub png: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub w: Option<u32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub h: Option<u32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<ErrorBody>,
}

impl RenderResponse {
    pub fn ok(id: u64, png: String, w: u32, h: u32) -> Self {
        Self {
            msg_type: "render",
            id,
            ok: true,
            png: Some(png),
            w: Some(w),
            h: Some(h),
            error: None,
        }
    }

    pub fn err(id: u64, kind: ErrorKind, message: impl Into<String>) -> Self {
        Self {
            msg_type: "render",
            id,
            ok: false,
            png: None,
            w: None,
            h: None,
            error: Some(ErrorBody {
                kind,
                message: message.into(),
            }),
        }
    }
}

/// Parse one NDJSON line into a typed Request, recovering any numeric `id` field
/// if the payload fails schema validation so callers receive a correlated protocol error.
pub fn parse_request_line(line: &str) -> Result<Request, (u64, String)> {
    match serde_json::from_str::<Request>(line) {
        Ok(req) => Ok(req),
        Err(err) => {
            let fallback_id = serde_json::from_str::<serde_json::Value>(line)
                .ok()
                .and_then(|v| v.get("id").and_then(|id| id.as_u64()))
                .unwrap_or(0);
            Err((fallback_id, format!("invalid request JSON: {err}")))
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn roundtrip_hello_and_shutdown() {
        let hello: Request = serde_json::from_str(r#"{"type":"hello","protocol":1}"#).unwrap();
        assert_eq!(hello, Request::Hello { protocol: 1 });

        let shutdown: Request = serde_json::from_str(r#"{"type":"shutdown"}"#).unwrap();
        assert_eq!(shutdown, Request::Shutdown);

        let resp_json = serde_json::to_string(&HelloResponse::v1()).unwrap();
        let val: serde_json::Value = serde_json::from_str(&resp_json).unwrap();
        assert_eq!(val["type"], "hello");
        assert_eq!(val["protocol"], 1);
        assert_eq!(val["version"], "0.1.0");
    }

    #[test]
    fn roundtrip_render_request_and_responses() {
        let line = r##"{"type":"render","id":42,"lang":"latex","display":false,"source":"\\frac{a}{b+\\mathpeekcursor }","style":{"fg":"#cdd6f4","px_per_pt":2.6,"cell_px":[10,21],"max_px":[900,420]}}"##;
        let req = parse_request_line(line).unwrap();
        match req {
            Request::Render(r) => {
                assert_eq!(r.id, 42);
                assert_eq!(r.lang, Lang::Latex);
                assert!(!r.display);
                assert_eq!(r.style.cell_px, [10, 21]);
                assert_eq!(r.style.max_px, [900, 420]);
                assert!(r.preamble.is_none());
                assert!(r.root.is_none());
            }
            other => panic!("unexpected variant: {other:?}"),
        }

        let ok_json =
            serde_json::to_string(&RenderResponse::ok(42, "abc".into(), 180, 42)).unwrap();
        let ok_val: serde_json::Value = serde_json::from_str(&ok_json).unwrap();
        assert_eq!(ok_val["type"], "render");
        assert_eq!(ok_val["id"], 42);
        assert_eq!(ok_val["ok"], true);
        assert_eq!(ok_val["png"], "abc");
        assert_eq!(ok_val["w"], 180);
        assert_eq!(ok_val["h"], 42);
        assert!(ok_val.get("error").is_none());

        let err_json = serde_json::to_string(&RenderResponse::err(
            43,
            ErrorKind::Compile,
            "unclosed delimiter",
        ))
        .unwrap();
        let err_val: serde_json::Value = serde_json::from_str(&err_json).unwrap();
        assert_eq!(err_val["ok"], false);
        assert_eq!(err_val["error"]["kind"], "compile");
        assert_eq!(err_val["error"]["message"], "unclosed delimiter");
        assert!(err_val.get("png").is_none());
    }

    #[test]
    fn invalid_request_recovers_id() {
        let bad = r##"{"type":"render","id":99,"lang":"python","display":false,"source":"x","style":{"fg":"#fff","px_per_pt":2.0,"cell_px":[10,20],"max_px":[500,300]}}"##;
        let (id, msg) = parse_request_line(bad).unwrap_err();
        assert_eq!(id, 99);
        assert!(msg.contains("invalid request JSON"));
    }
}
