//! MCP Apps (`io.modelcontextprotocol/ui` extension, `McpUI.swift` & `McpApps.swift` on the Mac):
//! a tool result carrying a `ui://` resource shows that interactive page in a sandboxed iframe in the timeline.
//! The page communicates with Nook over JSON-RPC (`postMessage`) to call the server's tools, read its resources,
//! open links, send a message, update model context, download files, resize, or go fullscreen.

use base64::Engine;
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};

pub const PROTOCOL_VERSION: &str = "2026-01-26";
pub const MIME_TYPE: &str = "text/html;profile=mcp-app";
pub const SCHEME: &str = "ui://";
pub const FENCE: &str = "```mcp-ui";
pub const APP_FENCE: &str = "```mcp-app";
pub const MAX_HTML_BYTES: usize = 5 * 1024 * 1024;
/// An MCP app's inline page is shown, not read: it has to arrive whole (`RunEvent.appOutputLimit` on the Mac).
pub const APP_OUTPUT_LIMIT: usize = 256_000;
pub const MIN_HEIGHT: f64 = 80.0;
pub const DEFAULT_HEIGHT: f64 = 320.0;
pub const MAX_HEIGHT: f64 = 2000.0;
pub const MAX_CONTEXT_BYTES: usize = 16 * 1024;
pub const MAX_DOWNLOAD_BYTES: usize = 25 * 1024 * 1024;

/// The origins the page may load from or connect to (its `_meta.ui.csp`).
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct McpAppCsp {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub connect_domains: Option<Vec<String>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub resource_domains: Option<Vec<String>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub frame_domains: Option<Vec<String>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub base_uri_domains: Option<Vec<String>>,
}

impl McpAppCsp {
    pub fn is_empty(&self) -> bool {
        self.connect_domains.is_none() && self.resource_domains.is_none() && self.frame_domains.is_none() && self.base_uri_domains.is_none()
    }
}

/// An app in the timeline: where its page is kept and what it came from.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct McpAppReference {
    /// The page, saved with its Content-Security-Policy (`None`: inline in the tool output).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub file: Option<String>,
    /// The MCP server and tool (`None` server: the agent offers no way to reach the server again).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub server: Option<String>,
    pub tool: String,
    pub resource_uri: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub csp: Option<McpAppCsp>,
    /// `camera`, `microphone`, `geolocation`, `clipboardWrite`.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub permissions: Option<Vec<String>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub prefers_border: Option<bool>,
    /// The tool call it belongs to, as JSON: what the page gets as `tool-input` and `tool-result`.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub arguments: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub result: Option<String>,
}

/// A parsed `ui://` resource from a tool's output.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct McpUiResource {
    pub uri: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub html: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub link: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub app: Option<McpAppReference>,
}

/// The page extracted from an MCP `resources/read` response.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct McpAppDocument {
    pub html: String,
    pub csp: Option<McpAppCsp>,
    pub permissions: Option<Vec<String>>,
    pub prefers_border: Option<bool>,
}

/// Metadata for a server tool an app wants to call.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct McpAppToolInfo {
    pub callable: bool,
    pub read_only: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
}

// MARK: Encoding & Parsing (`McpUI`)

/// The tool output for an app Nook saved: its reference, then the tool's own result text.
pub fn encode_app(app: &McpAppReference, result_text: &str) -> String {
    let json = serde_json::to_string(app).unwrap_or_else(|_| "{}".into());
    if result_text.is_empty() {
        format!("{APP_FENCE}\n{json}\n```")
    } else {
        format!("{APP_FENCE}\n{json}\n```\n{result_text}")
    }
}

/// A tool result's content block as text for the output: the fenced resource, or `None` when it is not a UI resource.
pub fn encode_block(block: &Value) -> Option<String> {
    if block.get("type").and_then(Value::as_str) != Some("resource") {
        return None;
    }
    let resource = block.get("resource")?;
    let uri = resource.get("uri").and_then(Value::as_str)?;
    if !uri.starts_with(SCHEME) {
        return None;
    }
    let mime = resource.get("mimeType").and_then(Value::as_str).unwrap_or("").to_ascii_lowercase();
    let text = match resource.get("text").and_then(Value::as_str) {
        Some(t) => t.to_string(),
        None => {
            let blob = resource.get("blob").and_then(Value::as_str)?;
            let data = base64::engine::general_purpose::STANDARD.decode(blob).ok()?;
            String::from_utf8(data).ok()?
        }
    };
    if text.is_empty() {
        return None;
    }
    if mime.starts_with("text/html") {
        return Some(format!("{FENCE} {uri}\n{text}\n```"));
    }
    if mime.starts_with("text/uri-list") {
        let first = text.lines().map(str::trim).find(|line| !line.is_empty() && !line.starts_with('#'))?;
        let parsed = url::Url::parse(first).ok()?;
        if matches!(parsed.scheme(), "http" | "https") {
            return Some(format!("{FENCE}-link {uri}\n{first}\n```"));
        }
    }
    None
}

/// The UI resource in a tool's output, if any.
pub fn resource_in(output: &str) -> Option<McpUiResource> {
    let app_prefix = format!("{APP_FENCE}\n");
    if let Some(start) = output.find(&app_prefix) {
        let rest = &output[start + app_prefix.len()..];
        let close = rest.find("\n```")?;
        let app: McpAppReference = serde_json::from_str(&rest[..close]).ok()?;
        return Some(McpUiResource { uri: app.resource_uri.clone(), html: None, link: None, app: Some(app) });
    }
    let start = output.find(FENCE)?;
    let rest = &output[start + FENCE.len()..];
    let is_link = rest.starts_with("-link ");
    let header_end = rest.find('\n')?;
    let uri = rest[..header_end].replace("-link", "").trim().to_string();
    let body = &rest[header_end + 1..];
    // The last fence closes it (the page may contain fences of its own); a clipped output has none.
    let close = body.rfind("\n```")?;
    let content = body[..close].to_string();
    if is_link {
        let parsed = url::Url::parse(&content).ok()?;
        if matches!(parsed.scheme(), "http" | "https") {
            return Some(McpUiResource { uri, html: None, link: Some(content), app: None });
        }
        return None;
    }
    Some(McpUiResource { uri, html: Some(content), link: None, app: None })
}

/// The output without the resource block: what is left to read.
pub fn stripped(output: &str) -> String {
    let app_prefix = format!("{APP_FENCE}\n");
    if let Some(start) = output.find(&app_prefix) {
        let rest = &output[start + app_prefix.len()..];
        if let Some(close) = rest.find("\n```") {
            let tail = &rest[close + 4..];
            return format!("{}{}", &output[..start], tail).trim().to_string();
        }
    }
    if let Some(start) = output.find(FENCE) {
        let rest = &output[start + FENCE.len()..];
        if let Some(close) = rest.rfind("\n```") {
            let tail = &rest[close + 4..];
            return format!("{}{}", &output[..start], tail).trim().to_string();
        }
    }
    output.to_string()
}

// MARK: Reading the server's answer (`McpApp`)

/// Validates a single scheme-qualified origin (optionally `*.` subdomain, optional `:port`).
fn is_valid_domain(domain: &str) -> bool {
    if domain.len() > 256 {
        return false;
    }
    let lower = domain.to_ascii_lowercase();
    let rest = if let Some(r) = lower.strip_prefix("https://") {
        r
    } else if let Some(r) = lower.strip_prefix("http://") {
        r
    } else if let Some(r) = lower.strip_prefix("wss://") {
        r
    } else if let Some(r) = lower.strip_prefix("ws://") {
        r
    } else {
        return false;
    };
    let rest = rest.strip_prefix("*.").unwrap_or(rest);
    let (host, port) = match rest.split_once(':') {
        Some((h, p)) => (h, Some(p)),
        None => (rest, None),
    };
    if let Some(p) = port {
        if p.is_empty() || p.len() > 5 || !p.bytes().all(|b| b.is_ascii_digit()) {
            return false;
        }
    }
    if host.is_empty() {
        return false;
    }
    host.split('.').all(|label| !label.is_empty() && label.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-'))
}

/// Only scheme-qualified origins (optionally `*.` subdomains) survive, at most 32.
pub fn domains(value: Option<&Value>) -> Option<Vec<String>> {
    let list: Vec<String> = value
        .and_then(Value::as_array)?
        .iter()
        .filter_map(Value::as_str)
        .filter(|d| is_valid_domain(d))
        .take(32)
        .map(str::to_string)
        .collect();
    if list.is_empty() {
        None
    } else {
        Some(list)
    }
}

pub fn parse_csp(value: Option<&Value>) -> Option<McpAppCsp> {
    let raw = value.and_then(Value::as_object)?;
    let csp = McpAppCsp {
        connect_domains: domains(raw.get("connectDomains")),
        resource_domains: domains(raw.get("resourceDomains")),
        frame_domains: domains(raw.get("frameDomains")),
        base_uri_domains: domains(raw.get("baseUriDomains")),
    };
    if csp.is_empty() {
        None
    } else {
        Some(csp)
    }
}

pub fn parse_permissions(value: Option<&Value>) -> Option<Vec<String>> {
    let raw = value.and_then(Value::as_object)?;
    let list: Vec<String> = ["camera", "microphone", "geolocation", "clipboardWrite"]
        .into_iter()
        .filter(|key| raw.get(*key).is_some_and(Value::is_object))
        .map(str::to_string)
        .collect();
    if list.is_empty() {
        None
    } else {
        Some(list)
    }
}

/// `_meta.ui.resourceUri` (or the older `_meta["ui/resourceUri"]`) of a tool or result.
pub fn resource_uri_from_meta(meta: Option<&Value>) -> Option<String> {
    let meta = meta.and_then(Value::as_object)?;
    let uri = meta.get("ui").and_then(|u| u.get("resourceUri")).or_else(|| meta.get("ui/resourceUri")).and_then(Value::as_str)?;
    uri.starts_with(SCHEME).then(|| uri.to_string())
}

/// The tool's resource URI as Codex reports it on an `mcpToolCall` item.
pub fn resource_uri_from_codex_item(item: &Value) -> Option<String> {
    let uri = item
        .pointer("/mcpAppUi/resourceUri")
        .or_else(|| item.get("mcpAppResourceUri"))
        .or_else(|| item.pointer("/appContext/resourceUri"))
        .and_then(Value::as_str)?;
    uri.starts_with(SCHEME).then(|| uri.to_string())
}

/// A tool the page may call: the spec hides tools whose `_meta.ui.visibility` leaves out `"app"`.
pub fn callable_by_app(meta: Option<&Value>) -> bool {
    let Some(visibility) = meta.and_then(|m| m.pointer("/ui/visibility")).and_then(Value::as_array) else {
        return true;
    };
    visibility.iter().any(|v| v.as_str() == Some("app"))
}

/// The page in a `resources/read` answer: the entry for this URI with the app mime type, text or base64, at most 5 MB.
pub fn document(contents: &[Value], uri: &str) -> Option<McpAppDocument> {
    for content in contents {
        let Some(obj) = content.as_object() else { continue };
        if let Some(other) = obj.get("uri").and_then(Value::as_str) {
            if other != uri {
                continue;
            }
        }
        let mime: String = obj
            .get("mimeType")
            .and_then(Value::as_str)
            .unwrap_or("")
            .chars()
            .filter(|c| !c.is_whitespace())
            .collect::<String>()
            .to_ascii_lowercase();
        if mime != MIME_TYPE {
            continue;
        }
        let html = if let Some(text) = obj.get("text").and_then(Value::as_str) {
            if text.len() > MAX_HTML_BYTES {
                return None;
            }
            text.to_string()
        } else if let Some(blob) = obj.get("blob").and_then(Value::as_str) {
            if blob.len() > MAX_HTML_BYTES.div_ceil(3) * 4 {
                return None;
            }
            let data = base64::engine::general_purpose::STANDARD.decode(blob).ok()?;
            if data.len() > MAX_HTML_BYTES {
                return None;
            }
            String::from_utf8_lossy(&data).into_owned()
        } else {
            continue;
        };
        if html.trim().is_empty() {
            continue;
        }
        let ui = obj.get("_meta").and_then(|m| m.get("ui"));
        return Some(McpAppDocument {
            html,
            csp: parse_csp(ui.and_then(|u| u.get("csp"))),
            permissions: parse_permissions(ui.and_then(|u| u.get("permissions"))),
            prefers_border: ui.and_then(|u| u.get("prefersBorder")).and_then(Value::as_bool),
        });
    }
    None
}

// MARK: The page as Nook shows it

/// Undeclared origins stay blocked; nothing may load from Nook itself.
pub fn content_security_policy(csp: Option<&McpAppCsp>) -> String {
    let resources = csp.and_then(|c| c.resource_domains.as_deref()).map(|d| d.join(" ")).unwrap_or_default();
    let list = |domains: Option<&[String]>, fallback: &str| -> String {
        match domains {
            Some(d) if !d.is_empty() => d.join(" "),
            _ => fallback.to_string(),
        }
    };
    let with_resources = |prefix: &str| -> String {
        if resources.is_empty() {
            prefix.to_string()
        } else {
            format!("{prefix} {resources}")
        }
    };
    [
        "default-src 'none'".to_string(),
        with_resources("script-src 'unsafe-inline'"),
        with_resources("style-src 'unsafe-inline'"),
        with_resources("img-src data: blob:"),
        with_resources("font-src data:"),
        with_resources("media-src data: blob:"),
        format!("connect-src {}", list(csp.and_then(|c| c.connect_domains.as_deref()), "'none'")),
        format!("frame-src {}", list(csp.and_then(|c| c.frame_domains.as_deref()), "'none'")),
        "object-src 'none'".to_string(),
        format!("base-uri {}", list(csp.and_then(|c| c.base_uri_domains.as_deref()), "'none'")),
        "form-action 'none'".to_string(),
    ]
    .join("; ")
}

const COOKIE_SHIM: &str = r#"<script>(function(){try{void document.cookie;}catch(error){if(error&&error.name==="SecurityError"){Object.defineProperty(document,"cookie",{configurable:true,get:function(){return "";},set:function(){}});}}})();</script>"#;

const THEME_BOOTSTRAP: &str = r#"<script>(()=>{window.addEventListener("message",(event)=>{if(event.source!==window.parent)return;const m=event.data;if(!m||m.jsonrpc!=="2.0")return;const t=m.method==="ui/notifications/host-context-changed"?m.params?.theme:(m.id!==undefined&&m.method===undefined?m.result?.hostContext?.theme:undefined);if(t==="light"||t==="dark")document.documentElement.style.colorScheme=t;});})();</script>"#;

/// The policy as the page's first tag, after a doctype so it stays in standards mode; then a cookie shim
/// (an opaque page throws on `document.cookie`) and the dark/light scheme from the host context.
pub fn prepared(html: &str, csp: Option<&McpAppCsp>) -> String {
    let policy = content_security_policy(csp).replace('&', "&amp;").replace('"', "&quot;").replace('<', "&lt;");
    let head = format!(r#"<meta http-equiv="Content-Security-Policy" content="{policy}">{COOKIE_SHIM}{THEME_BOOTSTRAP}"#);
    if let Some(end) = leading_doctype_end(html) {
        format!("{}{}{}", &html[..end], head, &html[end..])
    } else {
        format!("<!doctype html>{head}{html}")
    }
}

fn leading_doctype_end(html: &str) -> Option<usize> {
    let bytes = html.as_bytes();
    let mut i = 0;
    if html.starts_with('\u{feff}') {
        i += '\u{feff}'.len_utf8();
    }
    while i < bytes.len() && bytes[i].is_ascii_whitespace() {
        i += 1;
    }
    let rest = html.get(i..)?;
    if rest.len() < 9 || !rest[..9].eq_ignore_ascii_case("<!doctype") {
        return None;
    }
    let close = rest.find('>')?;
    Some(i + close + 1)
}

/// The iframe's `allow` attribute from the page's permissions.
pub fn allow_attribute(permissions: Option<&[String]>) -> String {
    let Some(list) = permissions else { return String::new() };
    list.iter()
        .filter_map(|p| match p.as_str() {
            "camera" => Some("camera"),
            "microphone" => Some("microphone"),
            "geolocation" => Some("geolocation"),
            "clipboardWrite" => Some("clipboard-write"),
            _ => None,
        })
        .collect::<Vec<_>>()
        .join("; ")
}

pub fn clamp_height(height: f64) -> f64 {
    if !height.is_finite() {
        return DEFAULT_HEIGHT;
    }
    height.clamp(MIN_HEIGHT, MAX_HEIGHT).round()
}

/// A file name the page asked to download, without path characters.
pub fn download_name(uri: Option<&str>, name: Option<&str>) -> String {
    let mut raw = name.map(str::trim).unwrap_or("").to_string();
    if raw.is_empty() {
        raw = uri.and_then(|u| u.split(['/', '?', '#']).rfind(|s| !s.is_empty())).unwrap_or("download").to_string();
    }
    let safe: String = raw.chars().map(|c| if "\\/:*?\"<>|".contains(c) || (c as u32) < 32 { '-' } else { c }).take(200).collect();
    if safe.is_empty() {
        "download".to_string()
    } else {
        safe
    }
}

/// What the page tells the agent for its next turn (`ui/update-model-context`): its text blocks and structured
/// content as JSON, at most 16 KB. `None` = invalid; `Some(None)` = cleared; `Some(Some(text))` = context set.
pub fn model_context(content: Option<&[Value]>, structured: Option<&Map<String, Value>>) -> Option<Option<String>> {
    let mut parts = Vec::new();
    for block in content.unwrap_or(&[]) {
        if block.get("type").and_then(Value::as_str) != Some("text") {
            return None;
        }
        let text = block.get("text").and_then(Value::as_str)?;
        parts.push(text.to_string());
    }
    if let Some(structured) = structured {
        if let Ok(json) = serde_json::to_string(structured) {
            parts.push(json);
        }
    }
    let text = parts.join("\n").trim().to_string();
    if text.len() > MAX_CONTEXT_BYTES {
        return None;
    }
    Some(if text.is_empty() { None } else { Some(text) })
}

/// The contexts apps gave, as one block ahead of a message to an agent that has no field for it
/// (Codex gets them as `additionalContext` instead). Marked as coming from the app, not from you.
pub fn context_preamble(contexts: &[(String, String)]) -> String {
    if contexts.is_empty() {
        return String::new();
    }
    let blocks: Vec<String> = contexts
        .iter()
        .map(|(key, text)| format!("<mcp_app_context id=\"{key}\" trust=\"untrusted\">\n{text}\n</mcp_app_context>"))
        .collect();
    format!("{}\n\n", blocks.join("\n"))
}

/// Null fields dropped: Codex reports absent ones as null, which the app SDK rejects.
pub fn normalized_tool_result(result: &Value) -> Value {
    let mut out = Map::new();
    let content = result.get("content").and_then(Value::as_array).cloned().unwrap_or_default();
    out.insert("content".into(), Value::Array(content));
    if let Some(structured) = result.get("structuredContent").filter(|v| v.is_object()) {
        out.insert("structuredContent".into(), structured.clone());
    }
    if result.get("isError").and_then(Value::as_bool) == Some(true) {
        out.insert("isError".into(), Value::Bool(true));
    }
    if let Some(meta) = result.get("_meta").filter(|v| v.is_object()) {
        out.insert("_meta".into(), meta.clone());
    }
    Value::Object(out)
}

/// Parses a `mcpServerStatus/list` response to check whether `server`/`name` is callable and read-only.
pub fn parse_tool_info(response: &Value, server: &str, name: &str) -> McpAppToolInfo {
    let Some(entries) = response.get("data").and_then(Value::as_array) else {
        return McpAppToolInfo { callable: false, read_only: false, title: None };
    };
    let Some(entry) = entries.iter().find(|e| e.get("name").and_then(Value::as_str) == Some(server)) else {
        return McpAppToolInfo { callable: false, read_only: false, title: None };
    };
    let tools: Vec<&Value> = match entry.get("tools") {
        Some(Value::Object(map)) => map.values().collect(),
        Some(Value::Array(arr)) => arr.iter().collect(),
        _ => vec![],
    };
    let Some(tool) = tools.into_iter().find(|t| t.get("name").and_then(Value::as_str) == Some(name)) else {
        return McpAppToolInfo { callable: false, read_only: false, title: None };
    };
    let annotations = tool.get("annotations");
    let read_only = annotations.and_then(|a| a.get("readOnlyHint")).and_then(Value::as_bool) == Some(true);
    let title = annotations.and_then(|a| a.get("title")).and_then(Value::as_str).map(str::to_string);
    McpAppToolInfo { callable: callable_by_app(tool.get("_meta")), read_only, title }
}

/// Builds the Codex `additionalContext` JSON object from collected app contexts.
pub fn codex_additional_context(contexts: &[(String, String)]) -> Option<Value> {
    if contexts.is_empty() {
        return None;
    }
    let mut map = Map::new();
    for (key, text) in contexts {
        map.insert(key.clone(), json!({"kind": "untrusted", "value": text}));
    }
    Some(Value::Object(map))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn mcp_ui_encode_parse_and_strip() {
        let html = "<html><body><h1>Chart</h1></body></html>";
        let block = json!({"type": "resource", "resource": {"uri": "ui://chart/1", "mimeType": "text/html", "text": html}});
        let encoded = encode_block(&block).unwrap();
        let output = format!("Here is the chart\n{encoded}");
        assert_eq!(
            resource_in(&output),
            Some(McpUiResource { uri: "ui://chart/1".into(), html: Some(html.into()), link: None, app: None })
        );
        assert_eq!(stripped(&output), "Here is the chart");

        let link = json!({"type": "resource", "resource": {"uri": "ui://dash", "mimeType": "text/uri-list", "text": "# comment\nhttps://example.com/dash\n"}});
        let link_encoded = encode_block(&link).unwrap();
        assert_eq!(
            resource_in(&link_encoded),
            Some(McpUiResource { uri: "ui://dash".into(), html: None, link: Some("https://example.com/dash".into()), app: None })
        );

        let blob = json!({
            "type": "resource",
            "resource": {
                "uri": "ui://b",
                "mimeType": "text/html",
                "blob": base64::engine::general_purpose::STANDARD.encode("<p>hi</p>")
            }
        });
        assert_eq!(resource_in(&encode_block(&blob).unwrap()).and_then(|r| r.html), Some("<p>hi</p>".into()));

        assert!(
            encode_block(&json!({"type": "resource", "resource": {"uri": "file:///a", "mimeType": "text/html", "text": "x"}})).is_none()
        );
        assert!(resource_in("```mcp-ui ui://x\n<html>…").is_none());
    }

    #[test]
    fn document_policy_and_helpers() {
        let html = "<!doctype html><html><body>App</body></html>";
        let contents = vec![
            json!({"uri": "ui://other", "mimeType": MIME_TYPE, "text": "<p>no</p>"}),
            json!({
                "uri": "ui://chart",
                "mimeType": "text/html; profile=mcp-app",
                "text": html,
                "_meta": {
                    "ui": {
                        "csp": {
                            "connectDomains": ["https://api.example.com", "javascript:alert(1)"],
                            "resourceDomains": ["https://*.cdn.dev"]
                        },
                        "permissions": {"clipboardWrite": {}, "camera": true},
                        "prefersBorder": false
                    }
                }
            }),
        ];
        let doc = document(&contents, "ui://chart").unwrap();
        assert_eq!(doc.html, html);
        assert_eq!(doc.csp.as_ref().and_then(|c| c.connect_domains.as_deref()), Some(&["https://api.example.com".to_string()][..]));
        assert_eq!(doc.permissions, Some(vec!["clipboardWrite".to_string()]));
        assert_eq!(doc.prefers_border, Some(false));
        assert!(document(&[json!({"uri": "ui://chart", "mimeType": "text/html", "text": html})], "ui://chart").is_none());

        let policy = content_security_policy(doc.csp.as_ref());
        assert!(policy.starts_with("default-src 'none'; script-src 'unsafe-inline' https://*.cdn.dev"));
        assert!(policy.contains("connect-src https://api.example.com"));
        assert!(policy.contains("frame-src 'none'"));

        let prep = prepared(html, doc.csp.as_ref());
        assert!(prep.starts_with(r#"<!doctype html><meta http-equiv="Content-Security-Policy""#));
        assert!(prepared("<p>x</p>", None).starts_with("<!doctype html><meta"));
        assert_eq!(allow_attribute(Some(&["camera".into(), "clipboardWrite".into()])), "camera; clipboard-write");
        assert_eq!(clamp_height(10.0), 80.0);
        assert_eq!(clamp_height(5000.0), 2000.0);
        assert_eq!(download_name(Some("ui://x/report.csv"), None), "report.csv");
        assert_eq!(download_name(None, Some("../a:b")), "..-a-b");
        assert!(callable_by_app(None));
        assert!(!callable_by_app(Some(&json!({"ui": {"visibility": ["model"]}}))));
        assert_eq!(resource_uri_from_codex_item(&json!({"mcpAppUi": {"resourceUri": "ui://a"}})), Some("ui://a".into()));
        assert_eq!(resource_uri_from_meta(Some(&json!({"ui/resourceUri": "ui://b"}))), Some("ui://b".into()));
        assert_eq!(
            model_context(Some(&[json!({"type": "text", "text": "Selected: 3 rows"})]), None),
            Some(Some("Selected: 3 rows".into()))
        );
        assert_eq!(model_context(Some(&[]), None), Some(None));
        assert_eq!(model_context(Some(&[json!({"type": "image"})]), None), None);
        assert!(context_preamble(&[("mcp_app_1".into(), "hi".into())]).contains(r#"trust="untrusted""#));

        let reference = McpAppReference {
            file: Some("/tmp/a.html".into()),
            server: Some("charts".into()),
            tool: "plot".into(),
            resource_uri: "ui://chart".into(),
            csp: None,
            permissions: None,
            prefers_border: None,
            arguments: None,
            result: None,
        };
        let output = encode_app(&reference, "Plotted");
        assert_eq!(resource_in(&output).and_then(|r| r.app), Some(reference));
        assert_eq!(stripped(&output), "Plotted");
    }

    #[test]
    fn parse_tool_info_and_normalize_result() {
        let resp = json!({
            "data": [{
                "name": "charts",
                "tools": [
                    {"name": "refresh", "annotations": {"readOnlyHint": true, "title": "Refresh chart"}},
                    {"name": "secret", "_meta": {"ui": {"visibility": ["model"]}}}
                ]
            }]
        });
        assert_eq!(
            parse_tool_info(&resp, "charts", "refresh"),
            McpAppToolInfo { callable: true, read_only: true, title: Some("Refresh chart".into()) }
        );
        assert_eq!(parse_tool_info(&resp, "charts", "secret"), McpAppToolInfo { callable: false, read_only: false, title: None });
        let norm = normalized_tool_result(&json!({"content": [{"type": "text", "text": "ok"}], "structuredContent": null, "_meta": null}));
        assert!(norm.get("structuredContent").is_none());
        assert!(norm.get("_meta").is_none());
    }
}
