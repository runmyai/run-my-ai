//! Wire protocol between the harness and the terminal helper: newline-delimited
//! JSON (same framing as the harness RPC), plus the small JSON reader/writer
//! both sides of this crate share. The helper's dependency list is only
//! portable-pty (+ windows-sys on Windows), so JSON is implemented here
//! instead of pulling a serializer crate in for one socket.

#[derive(Debug, Clone, PartialEq)]
pub enum Value {
    Null,
    Bool(bool),
    Num(f64),
    Str(String),
    Arr(Vec<Value>),
    Obj(Vec<(String, Value)>),
}

impl Value {
    pub fn obj(fields: Vec<(String, Value)>) -> Value {
        Value::Obj(fields)
    }

    pub fn get(&self, key: &str) -> Option<&Value> {
        match self {
            Value::Obj(fields) => fields.iter().find(|(k, _)| k == key).map(|(_, v)| v),
            _ => None,
        }
    }

    pub fn as_str(&self) -> Option<&str> {
        match self {
            Value::Str(s) => Some(s),
            _ => None,
        }
    }

    pub fn as_bool(&self) -> Option<bool> {
        match self {
            Value::Bool(b) => Some(*b),
            _ => None,
        }
    }

    pub fn as_i64(&self) -> Option<i64> {
        match self {
            Value::Num(n) if n.fract() == 0.0 && *n >= i64::MIN as f64 && *n <= i64::MAX as f64 => {
                Some(*n as i64)
            }
            _ => None,
        }
    }

    pub fn as_u64(&self) -> Option<u64> {
        match self {
            Value::Num(n) if *n >= 0.0 && n.fract() == 0.0 && *n <= u64::MAX as f64 => Some(*n as u64),
            _ => None,
        }
    }

    pub fn as_seq(&self) -> Option<&Vec<Value>> {
        match self {
            Value::Arr(items) => Some(items),
            _ => None,
        }
    }
}

/// Parse one JSON text. Numbers become f64 (protocol numbers are small
/// integers: sizes, pids, ports).
pub fn parse(input: &str) -> Result<Value, String> {
    let mut p = Parser {
        bytes: input.as_bytes(),
        pos: 0,
    };
    let v = p.value()?;
    p.ws();
    if p.pos != p.bytes.len() {
        return Err(format!("trailing characters at byte {}", p.pos));
    }
    Ok(v)
}

struct Parser<'a> {
    bytes: &'a [u8],
    pos: usize,
}

impl<'a> Parser<'a> {
    fn ws(&mut self) {
        while self.pos < self.bytes.len() && matches!(self.bytes[self.pos], b' ' | b'\t' | b'\n' | b'\r') {
            self.pos += 1;
        }
    }

    fn peek(&self) -> Option<u8> {
        self.bytes.get(self.pos).copied()
    }

    fn value(&mut self) -> Result<Value, String> {
        self.ws();
        match self.peek() {
            Some(b'{') => {
                self.pos += 1;
                let mut fields = Vec::new();
                self.ws();
                if self.peek() == Some(b'}') {
                    self.pos += 1;
                    return Ok(Value::Obj(fields));
                }
                loop {
                    self.ws();
                    let key = match self.value()? {
                        Value::Str(s) => s,
                        _ => return Err("object key must be a string".to_string()),
                    };
                    self.ws();
                    if self.peek() != Some(b':') {
                        return Err("expected ':' in object".to_string());
                    }
                    self.pos += 1;
                    let val = self.value()?;
                    fields.push((key, val));
                    self.ws();
                    match self.peek() {
                        Some(b',') => self.pos += 1,
                        Some(b'}') => {
                            self.pos += 1;
                            return Ok(Value::Obj(fields));
                        }
                        _ => return Err("expected ',' or '}' in object".to_string()),
                    }
                }
            }
            Some(b'[') => {
                self.pos += 1;
                let mut items = Vec::new();
                self.ws();
                if self.peek() == Some(b']') {
                    self.pos += 1;
                    return Ok(Value::Arr(items));
                }
                loop {
                    items.push(self.value()?);
                    self.ws();
                    match self.peek() {
                        Some(b',') => self.pos += 1,
                        Some(b']') => {
                            self.pos += 1;
                            return Ok(Value::Arr(items));
                        }
                        _ => return Err("expected ',' or ']' in array".to_string()),
                    }
                }
            }
            Some(b'"') => Ok(Value::Str(self.string()?)),
            Some(b't') => self.literal("true", Value::Bool(true)),
            Some(b'f') => self.literal("false", Value::Bool(false)),
            Some(b'n') => self.literal("null", Value::Null),
            Some(b'-' | b'0'..=b'9') => self.number(),
            _ => Err(format!("unexpected character at byte {}", self.pos)),
        }
    }

    fn literal(&mut self, lit: &str, value: Value) -> Result<Value, String> {
        if self.bytes[self.pos..].starts_with(lit.as_bytes()) {
            self.pos += lit.len();
            Ok(value)
        } else {
            Err(format!("invalid literal at byte {}", self.pos))
        }
    }

    fn number(&mut self) -> Result<Value, String> {
        let start = self.pos;
        if self.peek() == Some(b'-') {
            self.pos += 1;
        }
        while matches!(self.peek(), Some(b'0'..=b'9' | b'.' | b'e' | b'E' | b'+' | b'-')) {
            self.pos += 1;
        }
        let text = std::str::from_utf8(&self.bytes[start..self.pos]).map_err(|e| e.to_string())?;
        text.parse::<f64>()
            .map(Value::Num)
            .map_err(|e| format!("bad number {text:?}: {e}"))
    }

    fn string(&mut self) -> Result<String, String> {
        // assumes current byte is '"'
        self.pos += 1;
        let mut out = String::new();
        loop {
            let b = self.peek().ok_or_else(|| "unterminated string".to_string())?;
            self.pos += 1;
            match b {
                b'"' => return Ok(out),
                b'\\' => {
                    let e = self.peek().ok_or_else(|| "unterminated escape".to_string())?;
                    self.pos += 1;
                    match e {
                        b'"' => out.push('"'),
                        b'\\' => out.push('\\'),
                        b'/' => out.push('/'),
                        b'b' => out.push('\u{0008}'),
                        b'f' => out.push('\u{000c}'),
                        b'n' => out.push('\n'),
                        b'r' => out.push('\r'),
                        b't' => out.push('\t'),
                        b'u' => {
                            let cp = self.hex4()?;
                            if (0xD800..0xDC00).contains(&u32::from(cp)) {
                                // high surrogate: expect \uXXXX low half
                                if self.peek() == Some(b'\\') {
                                    self.pos += 1;
                                    if self.peek() == Some(b'u') {
                                        self.pos += 1;
                                        let lo = self.hex4()?;
                                        let combined =
                                            0x10000 + (((u32::from(cp) - 0xD800) << 10) | (u32::from(lo) - 0xDC00));
                                        out.push(char::from_u32(combined).ok_or("bad surrogate pair")?);
                                    } else {
                                        return Err("bad surrogate pair".to_string());
                                    }
                                } else {
                                    return Err("lone high surrogate".to_string());
                                }
                            } else {
                                out.push(char::from_u32(u32::from(cp)).ok_or("bad \\u escape")?);
                            }
                        }
                        _ => return Err(format!("bad escape at byte {}", self.pos - 1)),
                    }
                }
                _ => {
                    // Re-decode the full UTF-8 sequence starting at b.
                    let start = self.pos - 1;
                    let width = if b < 0x80 {
                        1
                    } else if b >= 0xF0 {
                        4
                    } else if b >= 0xE0 {
                        3
                    } else {
                        2
                    };
                    let end = (start + width).min(self.bytes.len());
                    match std::str::from_utf8(&self.bytes[start..end]) {
                        Ok(s) => {
                            out.push_str(s);
                            self.pos = end;
                        }
                        Err(_) => return Err(format!("invalid UTF-8 at byte {start}")),
                    }
                }
            }
        }
    }

    fn hex4(&mut self) -> Result<u16, String> {
        let mut val: u32 = 0;
        for _ in 0..4 {
            let b = self.peek().ok_or_else(|| "short \\u escape".to_string())?;
            self.pos += 1;
            let digit = (b as char).to_digit(16).ok_or("bad hex digit in \\u escape")?;
            val = val * 16 + digit;
        }
        Ok(val as u16)
    }
}

/// Serialize one value as compact JSON (no insignificant whitespace).
pub fn serialize(value: &Value) -> String {
    let mut out = String::new();
    write_value(value, &mut out);
    out
}

fn write_value(value: &Value, out: &mut String) {
    match value {
        Value::Null => out.push_str("null"),
        Value::Bool(true) => out.push_str("true"),
        Value::Bool(false) => out.push_str("false"),
        Value::Num(n) => {
            if n.fract() == 0.0 && n.abs() < 9.0e15 {
                out.push_str(&format!("{}", *n as i64));
            } else {
                out.push_str(&format!("{n}"));
            }
        }
        Value::Str(s) => write_string(s, out),
        Value::Arr(items) => {
            out.push('[');
            for (i, item) in items.iter().enumerate() {
                if i > 0 {
                    out.push(',');
                }
                write_value(item, out);
            }
            out.push(']');
        }
        Value::Obj(fields) => {
            out.push('{');
            for (i, (k, v)) in fields.iter().enumerate() {
                if i > 0 {
                    out.push(',');
                }
                write_string(k, out);
                out.push(':');
                write_value(v, out);
            }
            out.push('}');
        }
    }
}

fn write_string(s: &str, out: &mut String) {
    out.push('"');
    for ch in s.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            '\u{0008}' => out.push_str("\\b"),
            '\u{000c}' => out.push_str("\\f"),
            c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
            c => out.push(c),
        }
    }
    out.push('"');
}

const B64: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

pub fn b64_encode(data: &[u8]) -> String {
    let mut out = String::with_capacity(data.len() / 3 * 4 + 4);
    for chunk in data.chunks(3) {
        let b0 = u32::from(chunk[0]);
        let b1 = u32::from(*chunk.get(1).unwrap_or(&0));
        let b2 = u32::from(*chunk.get(2).unwrap_or(&0));
        let n = (b0 << 16) | (b1 << 8) | b2;
        out.push(B64[(n >> 18) as usize & 63] as char);
        out.push(B64[(n >> 12) as usize & 63] as char);
        out.push(if chunk.len() > 1 { B64[(n >> 6) as usize & 63] as char } else { '=' });
        out.push(if chunk.len() > 2 { B64[n as usize & 63] as char } else { '=' });
    }
    out
}

pub fn b64_decode(text: &str) -> Result<Vec<u8>, String> {
    let mut vals = Vec::with_capacity(text.len());
    for ch in text.chars() {
        if ch.is_whitespace() {
            continue;
        }
        if ch == '=' {
            break;
        }
        let v = B64.iter().position(|&c| c == ch as u8).ok_or_else(|| format!("bad base64 character {ch:?}"))?;
        vals.push(v as u32);
    }
    let mut out = Vec::with_capacity(vals.len() * 3 / 4);
    for chunk in vals.chunks(4) {
        let mut n: u32 = 0;
        for i in 0..4 {
            n = (n << 6) | chunk.get(i).copied().unwrap_or(0);
        }
        out.push((n >> 16) as u8);
        if chunk.len() > 2 {
            out.push((n >> 8) as u8);
        }
        if chunk.len() > 3 {
            out.push(n as u8);
        }
    }
    Ok(out)
}

/// One decoded request line.
pub struct ParsedRequest {
    pub id: Value,
    pub request: Request,
}

/// A card answer from the harness: allow this once (this job), always
/// (record it in the app's list too), or deny (the syscall gets EACCES).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Decision {
    AllowOnce,
    Always,
    Deny,
}

impl Decision {
    pub fn from_wire(s: &str) -> Decision {
        match s {
            "allow_once" => Decision::AllowOnce,
            "always" => Decision::Always,
            _ => Decision::Deny,
        }
    }

    pub fn allows(self) -> bool {
        !matches!(self, Decision::Deny)
    }
}

/// The per-job safe-workspace spec carried by `spawn` (its `box` field).
/// Plain data: the sandbox module turns it into Landlock rules and judge state.
#[derive(Debug, Clone, PartialEq)]
pub struct BoxSpec {
    pub version: u64,
    pub profile: String,
    pub project_roots: Vec<String>,
    pub tmp_dir: Option<String>,
    pub backup_dir: Option<String>,
    pub deny_paths: Vec<String>,
    pub preallowed: Vec<(String, String)>,
    pub gate_port: u16,
    pub offline: bool,
    pub admin: bool,
}

impl Default for BoxSpec {
    fn default() -> BoxSpec {
        BoxSpec {
            version: 1,
            profile: "none".to_string(),
            project_roots: Vec::new(),
            tmp_dir: None,
            backup_dir: None,
            deny_paths: Vec::new(),
            preallowed: Vec::new(),
            gate_port: 0,
            offline: false,
            admin: false,
        }
    }
}

fn parse_box_spec(v: &Value) -> BoxSpec {
    let mut spec = BoxSpec::default();
    spec.profile = "ask".to_string();
    let strs = |key: &str| -> Vec<String> {
        v.get(key)
            .and_then(Value::as_seq)
            .map(|items| items.iter().filter_map(Value::as_str).map(|s| s.to_string()).collect())
            .unwrap_or_default()
    };
    spec.version = v.get("version").and_then(Value::as_u64).unwrap_or(1);
    if let Some(p) = v.get("profile").and_then(Value::as_str) {
        spec.profile = p.to_string();
    }
    spec.project_roots = strs("projectRoots");
    spec.tmp_dir = v.get("tmpDir").and_then(Value::as_str).map(|s| s.to_string());
    spec.backup_dir = v.get("backupDir").and_then(Value::as_str).map(|s| s.to_string());
    spec.deny_paths = strs("denyPaths");
    if let Some(items) = v.get("preallowed").and_then(Value::as_seq) {
        for item in items {
            if let (Some(kind), Some(path)) = (
                item.get("kind").and_then(Value::as_str),
                item.get("path").and_then(Value::as_str),
            ) {
                spec.preallowed.push((kind.to_string(), path.to_string()));
            }
        }
    }
    spec.gate_port = v.get("gate").and_then(|g| g.get("port")).and_then(Value::as_u64).unwrap_or(0) as u16;
    spec.offline = v.get("offline").and_then(Value::as_bool).unwrap_or(false);
    spec.admin = v.get("admin").and_then(Value::as_bool).unwrap_or(false);
    spec
}

#[derive(Debug, PartialEq)]
pub enum Request {
    Hello { protocol: i64, harness_pid: i64 },
    Spawn {
        job_id: String,
        kind: String,
        argv: Vec<String>,
        env: Vec<(String, String)>,
        cwd: String,
        spool_path: String,
        cols: u16,
        rows: u16,
        box_spec: Option<BoxSpec>,
    },
    Write { job_id: String, data_b64: String, secret: bool },
    RegisterMasks { job_id: String, values: Vec<String> },
    Resize { job_id: String, cols: u16, rows: u16 },
    Snapshot { job_id: String, max_bytes: u64, from_offset: Option<u64> },
    List,
    Stop { job_id: String, grace_ms: Option<u64> },
    PermissionReply { permission_id: String, decision: Decision },
}

fn req_str<'a>(v: &'a Value, field: &str) -> Result<&'a str, String> {
    v.get(field)
        .and_then(Value::as_str)
        .ok_or_else(|| format!("request missing string field {field}"))
}

fn req_i64(v: &Value, field: &str) -> Result<i64, String> {
    v.get(field)
        .and_then(Value::as_i64)
        .ok_or_else(|| format!("request missing integer field {field}"))
}

pub fn parse_request(value: &Value) -> Result<ParsedRequest, String> {
    let id = value.get("id").cloned().unwrap_or(Value::Null);
    let ty = req_str(value, "type")?;
    let request = match ty {
        "hello" => Request::Hello {
            protocol: req_i64(value, "protocol")?,
            harness_pid: value.get("harnessPid").and_then(Value::as_i64).unwrap_or(0),
        },
        "spawn" => {
            let argv_items = value
                .get("argv")
                .and_then(Value::as_seq)
                .ok_or("spawn missing argv array")?;
            let mut argv = Vec::new();
            for item in argv_items {
                argv.push(
                    item.as_str()
                        .ok_or_else(|| "spawn argv entries must be strings".to_string())?
                        .to_string(),
                );
            }
            let mut env = Vec::new();
            if let Some(env_obj) = value.get("env") {
                if let Value::Obj(fields) = env_obj {
                    for (k, val) in fields {
                        env.push((
                            k.clone(),
                            val.as_str()
                                .ok_or_else(|| "spawn env values must be strings".to_string())?
                                .to_string(),
                        ));
                    }
                } else {
                    return Err("spawn env must be an object".to_string());
                }
            }
            Request::Spawn {
                job_id: req_str(value, "jobId")?.to_string(),
                // `kind` is one of command|user|terminal; anything else is kept
                // verbatim so the registry can reject it with its own message.
                kind: value.get("kind").and_then(Value::as_str).unwrap_or("command").to_string(),
                argv,
                env,
                cwd: req_str(value, "cwd")?.to_string(),
                spool_path: req_str(value, "spoolPath")?.to_string(),
                cols: req_i64(value, "cols")? as u16,
                rows: req_i64(value, "rows")? as u16,
                box_spec: value.get("box").map(parse_box_spec),
            }
        }
        "write" => Request::Write {
            job_id: req_str(value, "jobId")?.to_string(),
            data_b64: req_str(value, "dataB64")?.to_string(),
            // `secret: true` marks a password fill: the helper registers the
            // value for masking before writing it to the PTY (design §7).
            secret: value.get("secret").and_then(Value::as_bool).unwrap_or(false),
        },
        "register_masks" => {
            let mut values = Vec::new();
            if let Some(items) = value.get("values").and_then(Value::as_seq) {
                for item in items {
                    if let Some(text) = item.as_str() {
                        values.push(text.to_string());
                    }
                }
            }
            Request::RegisterMasks {
                job_id: req_str(value, "jobId")?.to_string(),
                values,
            }
        }
        "permission_reply" => Request::PermissionReply {
            permission_id: req_str(value, "permissionId")?.to_string(),
            decision: Decision::from_wire(value.get("decision").and_then(Value::as_str).unwrap_or("deny")),
        },
        "resize" => Request::Resize {
            job_id: req_str(value, "jobId")?.to_string(),
            cols: req_i64(value, "cols")? as u16,
            rows: req_i64(value, "rows")? as u16,
        },
        "snapshot" => Request::Snapshot {
            job_id: req_str(value, "jobId")?.to_string(),
            max_bytes: value.get("maxBytes").and_then(Value::as_u64).unwrap_or(0),
            from_offset: value.get("fromOffset").and_then(Value::as_u64),
        },
        "list" => Request::List,
        "stop" => Request::Stop {
            job_id: req_str(value, "jobId")?.to_string(),
            grace_ms: value.get("graceMs").and_then(Value::as_u64),
        },
        other => return Err(format!("unknown request type {other:?}")),
    };
    Ok(ParsedRequest { id, request })
}

#[derive(Debug, Clone, PartialEq)]
pub struct ExitInfo {
    pub code: Option<i64>,
    pub signal: Option<String>,
    pub duration_ms: u64,
}

#[derive(Debug, Clone)]
pub struct JobInfo {
    pub job_id: String,
    pub kind: String,
    pub pid: u32,
    pub session_id: Option<u32>,
    pub cgroup_path: Option<String>,
    pub started_at_ms: i64,
    pub exit: Option<ExitInfo>,
    pub spool_size: u64,
    pub listening_ports: Vec<u16>,
    /// (kind, place) pairs a boxed job was denied, in order, deduplicated.
    pub denied_accesses: Vec<(String, String)>,
    /// Wall-clock time of the last output (epoch ms).
    pub last_output_at_ms: i64,
    /// CPU use over the last minute (percent of one core).
    pub cpu_percent: f64,
    /// Waiting for input or a password right now (detector state).
    pub waiting: bool,
}

impl JobInfo {
    pub fn to_json(&self) -> Value {
        let mut fields = vec![
            ("jobId".to_string(), Value::Str(self.job_id.clone())),
            ("kind".to_string(), Value::Str(self.kind.clone())),
            ("pid".to_string(), Value::Num(f64::from(self.pid))),
            ("startedAtMs".to_string(), Value::Num(self.started_at_ms as f64)),
            (
                "state".to_string(),
                Value::Str(if self.exit.is_some() { "exited" } else { "running" }.to_string()),
            ),
            ("spoolSize".to_string(), Value::Num(self.spool_size as f64)),
            (
                "listeningPorts".to_string(),
                Value::Arr(self.listening_ports.iter().map(|p| Value::Num(f64::from(*p))).collect()),
            ),
            ("lastOutputAtMs".to_string(), Value::Num(self.last_output_at_ms as f64)),
            ("cpuPercent".to_string(), Value::Num(self.cpu_percent)),
            ("waiting".to_string(), Value::Bool(self.waiting)),
        ];
        if !self.denied_accesses.is_empty() {
            let denied = self
                .denied_accesses
                .iter()
                .map(|(kind, place)| {
                    Value::Obj(vec![
                        ("kind".to_string(), Value::Str(kind.clone())),
                        ("place".to_string(), Value::Str(place.clone())),
                    ])
                })
                .collect();
            fields.push(("deniedAccesses".to_string(), Value::Arr(denied)));
        }
        if let Some(session_id) = self.session_id {
            fields.push(("sessionId".to_string(), Value::Num(f64::from(session_id))));
        }
        if let Some(path) = &self.cgroup_path {
            fields.push(("cgroupPath".to_string(), Value::Str(path.clone())));
        }
        if let Some(exit) = &self.exit {
            if let Some(code) = exit.code {
                fields.push(("exitCode".to_string(), Value::Num(code as f64)));
            }
            if let Some(signal) = &exit.signal {
                fields.push(("signal".to_string(), Value::Str(signal.clone())));
            }
            fields.push(("durationMs".to_string(), Value::Num(exit.duration_ms as f64)));
        }
        Value::Obj(fields)
    }
}

pub fn reply_ok(id: Value, extra: Vec<(String, Value)>) -> Value {
    let mut fields = vec![("id".to_string(), id), ("ok".to_string(), Value::Bool(true))];
    fields.extend(extra);
    Value::Obj(fields)
}

pub fn reply_err(id: Value, error: &str) -> Value {
    Value::Obj(vec![
        ("id".to_string(), id),
        ("ok".to_string(), Value::Bool(false)),
        ("error".to_string(), Value::Str(error.to_string())),
    ])
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn json_round_trip_with_escapes_and_unicode() {
        let text = r#"{"id":"r1","type":"spawn","argv":["/bin/bash","-c","echo \"hi\"\nline2 é 😀"],"n":42,"ok":true,"x":null}"#;
        let v = parse(text).unwrap();
        assert_eq!(v.get("n").and_then(Value::as_i64), Some(42));
        let argv = v.get("argv").and_then(Value::as_seq).unwrap();
        assert_eq!(argv[2].as_str().unwrap(), "echo \"hi\"\nline2 é 😀");
        let out = serialize(&v);
        let v2 = parse(&out).unwrap();
        assert_eq!(v, v2);
    }

    #[test]
    fn json_rejects_garbage() {
        assert!(parse("{not json").is_err());
        assert!(parse("[1,").is_err());
        assert!(parse("{} extra").is_err());
        assert!(parse("\"bad\\q\"").is_err());
    }

    #[test]
    fn request_parsing_spawn_and_stop() {
        let v = parse(
            r#"{"id":7,"type":"spawn","jobId":"j1","kind":"command","argv":["bash","-c","true"],"env":{"PAGER":"cat"},"cwd":"/work","spoolPath":"/sp/j1.out","cols":120,"rows":30}"#,
        )
        .unwrap();
        let parsed = parse_request(&v).unwrap();
        assert_eq!(parsed.id, Value::Num(7.0));
        match parsed.request {
            Request::Spawn { job_id, argv, env, cols, rows, .. } => {
                assert_eq!(job_id, "j1");
                assert_eq!(argv, vec!["bash", "-c", "true"]);
                assert_eq!(env, vec![("PAGER".to_string(), "cat".to_string())]);
                assert_eq!((cols, rows), (120, 30));
            }
            other => panic!("expected spawn, got {other:?}"),
        }

        let v = parse(r#"{"id":"s1","type":"stop","jobId":"j1","graceMs":250}"#).unwrap();
        match parse_request(&v).unwrap().request {
            Request::Stop { job_id, grace_ms } => {
                assert_eq!(job_id, "j1");
                assert_eq!(grace_ms, Some(250));
            }
            other => panic!("expected stop, got {other:?}"),
        }
        assert!(parse_request(&parse(r#"{"type":"nope"}"#).unwrap()).is_err());
        assert!(parse_request(&parse(r#"{"type":"write"}"#).unwrap()).is_err());
    }

    #[test]
    fn base64_round_trip_and_padding() {
        assert_eq!(b64_encode(b""), "");
        assert_eq!(b64_encode(b"f"), "Zg==");
        assert_eq!(b64_encode(b"fo"), "Zm8=");
        assert_eq!(b64_encode(b"foo"), "Zm9v");
        assert_eq!(b64_decode("Zm9v").unwrap(), b"foo");
        assert_eq!(b64_decode("Zg==").unwrap(), b"f");
        let all: Vec<u8> = (0u8..=255).collect();
        assert_eq!(b64_decode(&b64_encode(&all)).unwrap(), all);
        assert!(b64_decode("not!base64").is_err());
    }

    #[test]
    fn job_info_json_shape() {
        let info = JobInfo {
            job_id: "j1".into(),
            kind: "command".into(),
            pid: 4242,
            session_id: None,
            cgroup_path: Some("/sys/fs/cgroup/user.slice/job-j1".into()),
            started_at_ms: 123,
            exit: Some(ExitInfo { code: Some(3), signal: None, duration_ms: 55 }),
            spool_size: 99,
            listening_ports: vec![8080],
            denied_accesses: vec![],
            last_output_at_ms: 456,
            cpu_percent: 12.5,
            waiting: true,
        };
        let v = info.to_json();
        assert_eq!(v.get("state").and_then(Value::as_str), Some("exited"));
        assert_eq!(v.get("exitCode").and_then(Value::as_i64), Some(3));
        assert_eq!(v.get("durationMs").and_then(Value::as_i64), Some(55));
        assert!(v.get("sessionId").is_none());
        assert_eq!(v.get("lastOutputAtMs").and_then(Value::as_i64), Some(456));
        assert_eq!(v.get("waiting").and_then(Value::as_bool), Some(true));
        let reparsed = parse(&serialize(&v)).unwrap();
        assert_eq!(reparsed, v);
    }
}
