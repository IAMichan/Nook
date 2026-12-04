// MCP apps (`ui://` resources) in a sandboxed frame (`McpUI` + `McpApp` + `McpAppHost` on the Mac, BR-42).
// Parses encoded `nook-mcp-app` / `nook-mcp-ui` fences from tool outputs, prepares CSP-locked HTML documents,
// and implements the JSON-RPC 2.0 host protocol spoken with the sandboxed iframe.
import type { McpAppCsp, McpAppReference, McpUiResource } from "./api";

export const MCP_UI_FENCE = "```nook-mcp-ui\n";
export const MCP_APP_FENCE = "```nook-mcp-app\n";
export const MCP_APP_PROTOCOL_VERSION = "2026-01-26";
export const MCP_APP_MIME_TYPE = "text/html;profile=mcp-app";
export const MCP_APP_DEFAULT_HEIGHT = 280;
export const MCP_APP_MIN_HEIGHT = 80;
export const MCP_APP_MAX_HEIGHT = 2000;
export const MCP_APP_MAX_MESSAGE_BYTES = 256 * 1024;
export const MCP_APP_MAX_MODEL_CONTEXT_BYTES = 16 * 1024;
export const MCP_APP_MAX_PENDING_REQUESTS = 16;
export const MCP_APP_MAX_DOWNLOAD_BYTES = 25 * 1024 * 1024;

export type McpAppDisplayMode = "inline" | "fullscreen";

// MARK: Fence parsing & stripping (`McpUI` on the Mac)

/// Encodes a hosted MCP app reference alongside its plain text result (mirroring Rust `encode_app`).
export function encodeMcpApp(reference: McpAppReference, resultText = ""): string {
  const block = `${MCP_APP_FENCE}${JSON.stringify(reference)}\n\`\`\``;
  return resultText ? `${resultText}\n\n${block}` : block;
}

/// Extracts the first MCP UI or MCP app block carried in a tool call's output, if any.
export function parseMcpUiResource(output: string | null | undefined): McpUiResource | null {
  if (!output) return null;
  const appIdx = output.indexOf(MCP_APP_FENCE);
  if (appIdx >= 0) {
    const start = appIdx + MCP_APP_FENCE.length;
    const end = output.indexOf("\n```", start);
    if (end >= 0) {
      try {
        const parsed = JSON.parse(output.slice(start, end)) as McpAppReference;
        if (parsed && typeof parsed.resourceUri === "string" && typeof parsed.tool === "string") {
          return { uri: parsed.resourceUri, html: null, link: null, app: parsed };
        }
      } catch {
        // Ignore malformed fence.
      }
    }
  }
  const uiIdx = output.indexOf(MCP_UI_FENCE);
  if (uiIdx >= 0) {
    const start = uiIdx + MCP_UI_FENCE.length;
    const end = output.indexOf("\n```", start);
    if (end >= 0) {
      try {
        const parsed = JSON.parse(output.slice(start, end)) as Record<string, unknown>;
        if (parsed && typeof parsed.uri === "string" && parsed.uri.startsWith("ui://")) {
          const html = typeof parsed.html === "string" ? parsed.html : null;
          let link: string | null = null;
          if (typeof parsed.url === "string") {
            try {
              const u = new URL(parsed.url);
              if (u.protocol === "http:" || u.protocol === "https:") link = u.toString();
            } catch {
              // Invalid URL.
            }
          }
          if (html !== null || link !== null) {
            return { uri: parsed.uri, html, link, app: null };
          }
        }
      } catch {
        // Ignore malformed fence.
      }
    }
  }
  return null;
}

/// The tool output without the encoded `nook-mcp-app` / `nook-mcp-ui` fences (what shows in the raw output block).
export function stripMcpUi(output: string): string {
  let text = output;
  for (const marker of [MCP_APP_FENCE, MCP_UI_FENCE]) {
    while (true) {
      const start = text.indexOf(marker);
      if (start < 0) break;
      const body = start + marker.length;
      const end = text.indexOf("\n```", body);
      if (end < 0) break;
      text = text.slice(0, start) + text.slice(end + 4);
    }
  }
  return text.trim();
}

// MARK: CSP, HTML preparation & helpers (`McpApp` on the Mac)

function isAllowedOrigin(raw: string): boolean {
  const s = raw.trim();
  if (!s) return false;
  for (let i = 0; i < s.length; i++) {
    const code = s.charCodeAt(i);
    if (code <= 32 || s[i] === ";" || s[i] === "'" || s[i] === '"') return false;
  }
  if (!/^(https|http|wss|ws):\/\//i.test(s)) return false;
  const host = s.split("://", 2)[1]?.split("/", 1)[0] ?? "";
  return host.length > 0 && !host.startsWith(".") && host !== "*";
}

function cleanDomains(list: string[] | null | undefined): string[] {
  if (!list) return [];
  const out: string[] = [];
  for (const item of list) {
    const s = item.trim();
    if (isAllowedOrigin(s) && !out.includes(s)) out.push(s);
  }
  return out;
}

function sourceList(domains: string[]): string {
  return domains.length ? domains.join(" ") : "'none'";
}

/// Content-Security-Policy header value for a hosted MCP app (`McpApp.contentSecurityPolicy` on the Mac).
export function contentSecurityPolicy(csp: McpAppCsp | null | undefined): string {
  const resources = cleanDomains(csp?.resourceDomains);
  const resourcePart = resources.length ? ` ${resources.join(" ")}` : "";
  const media = resources.length ? `${resources.join(" ")} data: blob:` : "'self' data: blob:";
  const rules = [
    "default-src 'none'",
    `script-src 'unsafe-inline'${resourcePart}`,
    `style-src 'unsafe-inline'${resourcePart}`,
    `img-src data: blob:${resourcePart}`,
    `font-src data:${resourcePart}`,
    `media-src ${media}`,
    `connect-src ${sourceList(cleanDomains(csp?.connectDomains))}`,
    `frame-src ${sourceList(cleanDomains(csp?.frameDomains))}`,
    "object-src 'none'",
    `base-uri ${sourceList(cleanDomains(csp?.baseUriDomains))}`,
    "form-action 'none'",
  ];
  return rules.join("; ");
}

const COOKIE_SHIM = `<script>(()=>{try{Object.defineProperty(Document.prototype,"cookie",{configurable:true,get:()=>"",set:()=>{}});}catch{}})();</script>`;

const THEME_BOOTSTRAP = `<script>(()=>{const root=document.documentElement;const apply=(c)=>{if(!c)return;if(c.theme)root.dataset.theme=c.theme;const vars=c.styles&&c.styles.variables;if(vars&&typeof vars==="object"){for(const[k,v]of Object.entries(vars)){if(typeof k==="string"&&k.startsWith("--")&&typeof v==="string")root.style.setProperty(k,v);}}};window.addEventListener("message",(e)=>{const m=e.data;if(!m||m.jsonrpc!=="2.0")return;if(m.result&&m.result.hostContext)apply(m.result.hostContext);if(m.method==="ui/notifications/host-context-changed"&&m.params)apply(m.params);});})();</script>`;

function escapeHtmlAttribute(value: string): string {
  return value.replace(/&/g, "&amp;").replace(/"/g, "&quot;").replace(/</g, "&lt;").replace(/>/g, "&gt;");
}

/// Injects the CSP meta tag, cookie shim, and theme bootstrap into raw MCP app HTML.
export function preparedMcpAppHtml(html: string, csp: McpAppCsp | null | undefined): string {
  const meta = `<meta http-equiv="Content-Security-Policy" content="${escapeHtmlAttribute(contentSecurityPolicy(csp))}">${COOKIE_SHIM}${THEME_BOOTSTRAP}`;
  const headMatch = /<head\b[^>]*>/i.exec(html);
  if (headMatch) {
    const idx = headMatch.index + headMatch[0].length;
    return html.slice(0, idx) + meta + html.slice(idx);
  }
  const doctypeMatch = /^\s*<!doctype[^>]*>/i.exec(html);
  if (doctypeMatch) {
    const idx = doctypeMatch.index + doctypeMatch[0].length;
    return html.slice(0, idx) + meta + html.slice(idx);
  }
  return `<!doctype html>${meta}${html}`;
}

const PERMISSION_MAP: Record<string, string> = {
  camera: "camera",
  microphone: "microphone",
  geolocation: "geolocation",
  clipboardWrite: "clipboard-write",
};

/// `allow` attribute on the sandboxed iframe from the resource's declared permissions.
export function allowAttribute(permissions: string[] | null | undefined): string {
  if (!permissions || !permissions.length) return "";
  return permissions
    .map((p) => PERMISSION_MAP[p])
    .filter((v): v is string => !!v)
    .join("; ");
}

export function clampHeight(height: number): number {
  if (!Number.isFinite(height)) return MCP_APP_DEFAULT_HEIGHT;
  return Math.round(Math.min(Math.max(height, MCP_APP_MIN_HEIGHT), MCP_APP_MAX_HEIGHT));
}

export function downloadName(uri: string | null | undefined, name: string | null | undefined): string {
  let raw = (name ?? "").trim();
  if (!raw && uri) {
    const parts = uri.split(/[/?#]/).filter(Boolean);
    raw = parts[parts.length - 1] ?? "";
  }
  if (!raw) raw = "download";
  let safe = "";
  for (const ch of raw) {
    if (safe.length >= 200) break;
    const code = ch.charCodeAt(0);
    if ('\\/:*?"<>|'.includes(ch) || code < 32) safe += "-";
    else safe += ch;
  }
  return safe || "download";
}

function utf8ByteLength(text: string): number {
  return new TextEncoder().encode(text).length;
}

/// Validates and flattens `ui/update-model-context` parameters.
/// Returns `{ valid: false }` on malformed input or >16 KB; `{ valid: true, text: string | null }` otherwise.
export function modelContext(
  content: unknown,
  structured: unknown,
): { valid: true; text: string | null } | { valid: false } {
  if (content !== undefined && content !== null && !Array.isArray(content)) return { valid: false };
  if (structured !== undefined && structured !== null && (typeof structured !== "object" || Array.isArray(structured))) {
    return { valid: false };
  }
  const parts: string[] = [];
  if (Array.isArray(content)) {
    for (const block of content) {
      if (!block || typeof block !== "object" || Array.isArray(block)) return { valid: false };
      const b = block as Record<string, unknown>;
      if (b.type !== "text" || typeof b.text !== "string") return { valid: false };
      const trimmed = b.text.trim();
      if (trimmed) parts.push(trimmed);
    }
  }
  if (structured && typeof structured === "object" && !Array.isArray(structured)) {
    const obj = structured as Record<string, unknown>;
    if (Object.keys(obj).length > 0) {
      parts.push(JSON.stringify(obj));
    }
  }
  const combined = parts.join("\n").trim();
  if (!combined) return { valid: true, text: null };
  if (utf8ByteLength(combined) > MCP_APP_MAX_MODEL_CONTEXT_BYTES) return { valid: false };
  return { valid: true, text: combined };
}

/// Normalizes a tool result object, stripping null values that Codex emits.
export function normalizedToolResult(raw: Record<string, unknown>): Record<string, unknown> {
  const out: Record<string, unknown> = {};
  for (const [k, v] of Object.entries(raw)) {
    if (v !== null && v !== undefined) out[k] = v;
  }
  if (!Array.isArray(out.content)) out.content = [];
  return out;
}

/// Canonical JSON string with sorted object keys for deterministic hostContext diffing.
export function canonicalJson(value: unknown): string {
  if (value === null || typeof value !== "object") return JSON.stringify(value);
  if (Array.isArray(value)) return `[${value.map((item) => canonicalJson(item)).join(",")}]`;
  const obj = value as Record<string, unknown>;
  const keys = Object.keys(obj).sort();
  return `{${keys.map((k) => `${JSON.stringify(k)}:${canonicalJson(obj[k])}`).join(",")}}`;
}

export function bytesToBase64(bytes: Uint8Array): string {
  let binary = "";
  const chunkSize = 0x8000;
  for (let i = 0; i < bytes.length; i += chunkSize) {
    binary += String.fromCharCode(...bytes.subarray(i, i + chunkSize));
  }
  return btoa(binary);
}

export function base64ToBytes(base64: string): Uint8Array | null {
  try {
    const binary = atob(base64);
    const bytes = new Uint8Array(binary.length);
    for (let i = 0; i < binary.length; i++) bytes[i] = binary.charCodeAt(i);
    return bytes;
  } catch {
    return null;
  }
}

export const MCP_APP_FALLBACK_STYLE_VARS: Record<string, string> = {
  "--color-background-primary": "#0F0F13",
  "--color-background-secondary": "#17171C",
  "--color-background-tertiary": "#1F1F26",
  "--color-background-inverse": "#F4F3F7",
  "--color-text-primary": "#F4F3F7",
  "--color-text-secondary": "#9C9AA8",
  "--color-text-tertiary": "#6F6D7C",
  "--color-text-inverse": "#0F0F13",
  "--color-text-danger": "#FF8A8A",
  "--color-text-success": "#5FE3B0",
  "--color-text-warning": "#FFB84D",
  "--color-border-primary": "#2C2C36",
  "--color-border-secondary": "#2C2C36",
  "--color-border-danger": "#FF6B6B",
  "--color-ring-primary": "#8B7CF6",
  "--font-sans": "system-ui, -apple-system, BlinkMacSystemFont, sans-serif",
  "--font-mono": "ui-monospace, SFMono-Regular, Menlo, Consolas, monospace",
  "--border-radius-md": "8px",
};

/// Reads Nook's live CSS theme tokens to pass into an MCP app's `hostContext.styles.variables`.
export function mcpAppStyleVariables(): { theme: "dark" | "light"; variables: Record<string, string> } {
  if (typeof document === "undefined" || typeof getComputedStyle === "undefined") {
    return { theme: "dark", variables: { ...MCP_APP_FALLBACK_STYLE_VARS } };
  }
  const root = document.documentElement;
  const style = getComputedStyle(root);
  const pick = (token: string, fallback: string) => style.getPropertyValue(token).trim() || fallback;
  const theme = root.dataset.theme === "light" ? "light" : "dark";
  return {
    theme,
    variables: {
      "--color-background-primary": pick("--bg", MCP_APP_FALLBACK_STYLE_VARS["--color-background-primary"]),
      "--color-background-secondary": pick("--well", MCP_APP_FALLBACK_STYLE_VARS["--color-background-secondary"]),
      "--color-background-tertiary": pick("--surface", MCP_APP_FALLBACK_STYLE_VARS["--color-background-tertiary"]),
      "--color-background-inverse": pick("--paper", MCP_APP_FALLBACK_STYLE_VARS["--color-background-inverse"]),
      "--color-text-primary": pick("--paper", MCP_APP_FALLBACK_STYLE_VARS["--color-text-primary"]),
      "--color-text-secondary": pick("--text2", MCP_APP_FALLBACK_STYLE_VARS["--color-text-secondary"]),
      "--color-text-tertiary": pick("--text3", MCP_APP_FALLBACK_STYLE_VARS["--color-text-tertiary"]),
      "--color-text-inverse": pick("--bg", MCP_APP_FALLBACK_STYLE_VARS["--color-text-inverse"]),
      "--color-text-danger": pick("--coral", MCP_APP_FALLBACK_STYLE_VARS["--color-text-danger"]),
      "--color-text-success": pick("--mint", MCP_APP_FALLBACK_STYLE_VARS["--color-text-success"]),
      "--color-text-warning": pick("--amber", MCP_APP_FALLBACK_STYLE_VARS["--color-text-warning"]),
      "--color-border-primary": pick("--line2", MCP_APP_FALLBACK_STYLE_VARS["--color-border-primary"]),
      "--color-border-secondary": pick("--line2", MCP_APP_FALLBACK_STYLE_VARS["--color-border-secondary"]),
      "--color-border-danger": pick("--coral", MCP_APP_FALLBACK_STYLE_VARS["--color-border-danger"]),
      "--color-ring-primary": pick("--iris", MCP_APP_FALLBACK_STYLE_VARS["--color-ring-primary"]),
      "--font-sans": pick("--font-sans", MCP_APP_FALLBACK_STYLE_VARS["--font-sans"]),
      "--font-mono": pick("--font-mono", MCP_APP_FALLBACK_STYLE_VARS["--font-mono"]),
      "--border-radius-md": pick("--radius-control", MCP_APP_FALLBACK_STYLE_VARS["--border-radius-md"]),
    },
  };
}

// MARK: Host JSON-RPC 2.0 protocol (`McpAppHost` on the Mac)

export type McpAppDownload =
  | { kind: "embedded"; name: string; mimeType: string; data: Uint8Array }
  | { kind: "link"; name: string; uri: string };

/// Refusal error (user declined or policy blocked) — converted to `{ isError: true }` for `ui/download-file`
/// or JSON-RPC `-32000` with its message for other requests.
export class McpAppRefusal extends Error {
  constructor(message: string) {
    super(message);
    this.name = "McpAppRefusal";
  }
}

export function parseDownloads(contents: unknown): McpAppDownload[] | null {
  if (!Array.isArray(contents) || contents.length === 0) return null;
  const files: McpAppDownload[] = [];
  const encoder = new TextEncoder();
  for (const entry of contents) {
    if (!entry || typeof entry !== "object" || Array.isArray(entry)) return null;
    const obj = entry as Record<string, unknown>;
    if (obj.type === "resource" && obj.resource && typeof obj.resource === "object" && !Array.isArray(obj.resource)) {
      const res = obj.resource as Record<string, unknown>;
      let data: Uint8Array | null = null;
      if (typeof res.text === "string") {
        data = encoder.encode(res.text);
      } else if (typeof res.blob === "string") {
        data = base64ToBytes(res.blob);
      }
      if (!data) return null;
      files.push({
        kind: "embedded",
        name: downloadName(typeof res.uri === "string" ? res.uri : null, typeof res.name === "string" ? res.name : null),
        mimeType: typeof res.mimeType === "string" ? res.mimeType : "application/octet-stream",
        data,
      });
    } else if (obj.type === "resource_link" && typeof obj.uri === "string") {
      files.push({
        kind: "link",
        name: downloadName(obj.uri, typeof obj.name === "string" ? obj.name : null),
        uri: obj.uri,
      });
    } else {
      return null;
    }
  }
  return files;
}

export interface McpAppHostActions {
  post: (message: Record<string, unknown>) => void;
  hostContext: () => Record<string, unknown>;
  callTool: (name: string, args: Record<string, unknown>) => Promise<Record<string, unknown>>;
  readResource: (uri: string) => Promise<Record<string, unknown>>;
  openLink: (url: string) => Promise<void>;
  sendMessage: (text: string) => Promise<void>;
  updateModelContext: (text: string | null) => Promise<void>;
  requestDisplayMode: (mode: McpAppDisplayMode) => Promise<McpAppDisplayMode>;
  downloadFiles: (files: McpAppDownload[]) => Promise<void>;
  onSizeChanged: (width: number | null, height: number | null) => void;
  onRequestTeardown: () => void;
}

export class McpAppHost {
  readonly reference: McpAppReference;
  readonly hostVersion: string;
  private readonly actions: McpAppHostActions;
  private initialized = false;
  private disposed = false;
  private toolCallSent = false;
  private pending = 0;
  private sentContext: Record<string, unknown> | null = null;
  private appDisplayModes: string[] | null = null;
  private teardownDone: (() => void) | null = null;
  private teardownTimer: ReturnType<typeof setTimeout> | null = null;

  constructor(reference: McpAppReference, hostVersion: string, actions: McpAppHostActions) {
    this.reference = reference;
    this.hostVersion = hostVersion;
    this.actions = actions;
  }

  get isInitialized(): boolean {
    return this.initialized;
  }

  dispose(): void {
    this.disposed = true;
    if (this.teardownTimer !== null) {
      clearTimeout(this.teardownTimer);
      this.teardownTimer = null;
    }
    this.teardownDone = null;
  }

  /// Processes one message posted by the iframe (caller must verify `event.source === iframe.contentWindow`).
  receive(data: unknown): void {
    if (this.disposed || !data || typeof data !== "object" || Array.isArray(data)) return;
    const message = data as Record<string, unknown>;
    if (message.jsonrpc !== "2.0") return;

    const id = this.extractId(message.id);
    let encodedBytes = Number.POSITIVE_INFINITY;
    try {
      encodedBytes = utf8ByteLength(JSON.stringify(message));
    } catch {
      encodedBytes = Number.POSITIVE_INFINITY;
    }
    if (encodedBytes > MCP_APP_MAX_MESSAGE_BYTES) {
      if (id !== null && typeof message.method === "string") {
        this.fail(id, -32600, "Message too large.");
      }
      return;
    }

    if (typeof message.method !== "string") {
      if (id !== null && String(id) === "nook-teardown" && this.teardownDone) {
        const done = this.teardownDone;
        this.teardownDone = null;
        done();
      }
      return;
    }

    const params =
      message.params && typeof message.params === "object" && !Array.isArray(message.params)
        ? (message.params as Record<string, unknown>)
        : {};
    if (id !== null) {
      this.handleRequest(id, message.method, params);
    } else {
      this.handleNotification(message.method, params);
    }
  }

  /// Asks the page to wrap up (`ui/resource-teardown`), resolving when it replies or after 2 seconds.
  teardown(done: () => void, timeoutMs = 2000): void {
    if (this.disposed || !this.initialized) {
      this.dispose();
      done();
      return;
    }
    let finished = false;
    const finish = () => {
      if (finished) return;
      finished = true;
      this.dispose();
      done();
    };
    this.teardownDone = finish;
    this.actions.post({
      jsonrpc: "2.0",
      id: "nook-teardown",
      method: "ui/resource-teardown",
      params: {},
    });
    this.teardownTimer = setTimeout(finish, timeoutMs);
  }

  /// Sends only the changed fields of `hostContext` to the app.
  updateHostContext(): void {
    if (!this.initialized || !this.sentContext || this.disposed) return;
    const next = this.actions.hostContext();
    const changes: Record<string, unknown> = {};
    for (const [key, value] of Object.entries(next)) {
      const prev = this.sentContext[key];
      if (canonicalJson(value) !== canonicalJson(prev)) {
        changes[key] = value;
      }
    }
    this.sentContext = next;
    if (Object.keys(changes).length > 0) {
      this.notify("ui/notifications/host-context-changed", changes);
    }
  }

  private handleRequest(id: string | number, method: string, params: Record<string, unknown>): void {
    switch (method) {
      case "ui/initialize": {
        const appCaps = params.appCapabilities;
        if (appCaps && typeof appCaps === "object" && !Array.isArray(appCaps)) {
          const modes = (appCaps as Record<string, unknown>).availableDisplayModes;
          if (Array.isArray(modes)) {
            this.appDisplayModes = modes.filter((m): m is string => typeof m === "string");
          }
        }
        const context = this.actions.hostContext();
        this.sentContext = context;
        const sandbox: Record<string, unknown> = {};
        if (this.reference.csp) {
          const cspObj: Record<string, unknown> = {};
          if (this.reference.csp.connectDomains) cspObj.connectDomains = this.reference.csp.connectDomains;
          if (this.reference.csp.resourceDomains) cspObj.resourceDomains = this.reference.csp.resourceDomains;
          if (this.reference.csp.frameDomains) cspObj.frameDomains = this.reference.csp.frameDomains;
          if (this.reference.csp.baseUriDomains) cspObj.baseUriDomains = this.reference.csp.baseUriDomains;
          sandbox.csp = cspObj;
        }
        if (this.reference.permissions) {
          const perms: Record<string, Record<string, never>> = {};
          for (const p of this.reference.permissions) perms[p] = {};
          sandbox.permissions = perms;
        }
        const capabilities: Record<string, unknown> = {
          openLinks: {},
          serverResources: {},
          logging: {},
          message: { text: {} },
          updateModelContext: { text: {}, structuredContent: {} },
          downloadFile: {},
          sandbox,
        };
        if (this.reference.server) capabilities.serverTools = {};
        this.respond(id, {
          protocolVersion: MCP_APP_PROTOCOL_VERSION,
          hostInfo: { name: "nook", version: this.hostVersion },
          hostCapabilities: capabilities,
          hostContext: context,
        });
        return;
      }

      case "ping": {
        this.respond(id, {});
        return;
      }

      case "tools/call": {
        const name = typeof params.name === "string" ? params.name.trim() : "";
        const rawArgs = params.arguments === undefined ? {} : params.arguments;
        if (!name || !rawArgs || typeof rawArgs !== "object" || Array.isArray(rawArgs)) {
          this.fail(id, -32602, "tools/call needs a tool name and object arguments.");
          return;
        }
        this.answer(id, async () => {
          const res = await this.actions.callTool(name, rawArgs as Record<string, unknown>);
          return normalizedToolResult(res);
        });
        return;
      }

      case "resources/read": {
        const uri = typeof params.uri === "string" ? params.uri.trim() : "";
        if (!uri) {
          this.fail(id, -32602, "resources/read needs a uri.");
          return;
        }
        this.answer(id, () => this.actions.readResource(uri));
        return;
      }

      case "ui/open-link": {
        const rawUrl = typeof params.url === "string" ? params.url : "";
        let parsed: URL | null = null;
        try {
          const u = new URL(rawUrl);
          if (u.protocol === "http:" || u.protocol === "https:") parsed = u;
        } catch {
          parsed = null;
        }
        if (!parsed) {
          this.fail(id, -32602, "Only http(s) links can be opened.");
          return;
        }
        const finalUrl = parsed.toString();
        this.answer(id, async () => {
          await this.actions.openLink(finalUrl);
          return {};
        });
        return;
      }

      case "ui/message": {
        const blocks = Array.isArray(params.content) ? params.content : params.content !== undefined ? [params.content] : [];
        const texts: (string | null)[] = blocks.map((b) => {
          if (!b || typeof b !== "object" || Array.isArray(b)) return null;
          const obj = b as Record<string, unknown>;
          return obj.type === "text" && typeof obj.text === "string" ? obj.text : null;
        });
        if (params.role !== "user" || texts.length === 0 || texts.some((t) => t === null)) {
          this.fail(id, -32602, "Only text messages from the user role are supported.");
          return;
        }
        const text = (texts as string[]).join("\n").trim();
        if (!text) {
          this.fail(id, -32602, "ui/message needs non-empty text.");
          return;
        }
        this.answer(id, async () => {
          await this.actions.sendMessage(text);
          return {};
        });
        return;
      }

      case "ui/request-display-mode": {
        const context = this.actions.hostContext();
        const current = typeof context.displayMode === "string" ? context.displayMode : "inline";
        const available = Array.isArray(context.availableDisplayModes)
          ? (context.availableDisplayModes.filter((m): m is string => typeof m === "string"))
          : ["inline"];
        const raw = typeof params.mode === "string" ? params.mode : "";
        if (
          (raw !== "inline" && raw !== "fullscreen") ||
          !available.includes(raw) ||
          (this.appDisplayModes !== null && !this.appDisplayModes.includes(raw)) ||
          raw === current
        ) {
          this.respond(id, { mode: current });
          return;
        }
        const requested = raw as McpAppDisplayMode;
        this.answer(id, async () => {
          const actual = await this.actions.requestDisplayMode(requested);
          return { mode: actual };
        });
        return;
      }

      case "ui/update-model-context": {
        const parsed = modelContext(params.content, params.structuredContent);
        if (!parsed.valid) {
          this.fail(
            id,
            -32602,
            "Model context needs text content blocks or an object of structured content (at most 16 KB).",
          );
          return;
        }
        this.answer(id, async () => {
          await this.actions.updateModelContext(parsed.text);
          return {};
        });
        return;
      }

      case "ui/download-file": {
        const files = parseDownloads(params.contents);
        if (!files) {
          this.fail(id, -32602, "ui/download-file needs embedded resources or resource links.");
          return;
        }
        this.answer(id, async () => {
          try {
            await this.actions.downloadFiles(files);
            return {};
          } catch (err) {
            if (err instanceof McpAppRefusal) {
              return { isError: true };
            }
            throw err;
          }
        });
        return;
      }

      default:
        this.fail(id, -32601, `Method not found: ${method}`);
    }
  }

  private handleNotification(method: string, params: Record<string, unknown>): void {
    switch (method) {
      case "ui/notifications/initialized":
        if (this.initialized) return;
        this.initialized = true;
        this.sendToolCall();
        this.updateHostContext();
        return;
      case "ui/notifications/size-changed": {
        const width = typeof params.width === "number" && Number.isFinite(params.width) ? params.width : null;
        const height = typeof params.height === "number" && Number.isFinite(params.height) ? params.height : null;
        if (width !== null || height !== null) {
          this.actions.onSizeChanged(width, height);
        }
        return;
      }
      case "ui/notifications/request-teardown":
        this.actions.onRequestTeardown();
        return;
      default:
        return;
    }
  }

  private sendToolCall(): void {
    if (!this.initialized || this.toolCallSent) return;
    this.toolCallSent = true;
    let argsObj: Record<string, unknown> = {};
    if (this.reference.arguments) {
      try {
        const parsed = JSON.parse(this.reference.arguments);
        if (parsed && typeof parsed === "object" && !Array.isArray(parsed)) {
          argsObj = parsed as Record<string, unknown>;
        }
      } catch {
        // Leave empty arguments object.
      }
    }
    this.notify("ui/notifications/tool-input", { arguments: argsObj });

    if (this.reference.result) {
      let parsedResult: unknown = undefined;
      let isJson = false;
      try {
        parsedResult = JSON.parse(this.reference.result);
        isJson = true;
      } catch {
        isJson = false;
      }
      if (isJson && parsedResult && typeof parsedResult === "object" && !Array.isArray(parsedResult)) {
        this.notify("ui/notifications/tool-result", normalizedToolResult(parsedResult as Record<string, unknown>));
      } else if (!isJson && this.reference.result.length > 0) {
        this.notify("ui/notifications/tool-result", {
          content: [{ type: "text", text: this.reference.result }],
        });
      }
    }
  }

  private answer(id: string | number, run: () => Promise<Record<string, unknown>>): void {
    if (this.pending >= MCP_APP_MAX_PENDING_REQUESTS) {
      this.fail(id, -32000, "Too many requests in flight.");
      return;
    }
    this.pending += 1;
    run()
      .then((value) => {
        this.pending -= 1;
        this.respond(id, value);
      })
      .catch((err) => {
        this.pending -= 1;
        const raw = err instanceof Error ? err.message : typeof err === "string" ? err : String(err ?? "");
        const message = raw.trim();
        this.fail(id, -32000, message || "Request failed.");
      });
  }

  private extractId(value: unknown): string | number | null {
    if (typeof value === "string") return value;
    if (typeof value === "number" && Number.isFinite(value)) return value;
    return null;
  }

  private post(message: Record<string, unknown>): void {
    if (!this.disposed) this.actions.post(message);
  }

  private notify(method: string, params: Record<string, unknown>): void {
    this.post({ jsonrpc: "2.0", method, params });
  }

  private respond(id: string | number, result: Record<string, unknown>): void {
    this.post({ jsonrpc: "2.0", id, result });
  }

  private fail(id: string | number, code: number, message: string): void {
    this.post({ jsonrpc: "2.0", id, error: { code, message } });
  }
}
