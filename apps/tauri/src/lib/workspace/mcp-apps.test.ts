// Tests for MCP Apps (`ui://` resources, CSP, HTML preparation, and JSON-RPC 2.0 host protocol, BR-42).
// Mirrors `testMcpAppDocumentAndPolicy` and `testMcpAppHostProtocol` in apps/macos/Tests/NookTests/AgentWorkTests.swift.
import { describe, expect, it, vi } from "vitest";
import {
  MCP_APP_MAX_MESSAGE_BYTES,
  MCP_APP_PROTOCOL_VERSION,
  McpAppHost,
  McpAppRefusal,
  allowAttribute,
  clampHeight,
  contentSecurityPolicy,
  downloadName,
  encodeMcpApp,
  modelContext,
  normalizedToolResult,
  parseDownloads,
  parseMcpUiResource,
  preparedMcpAppHtml,
  stripMcpUi,
  type McpAppHostActions,
} from "./mcp-apps";

describe("mcp-apps document and policy", () => {
  it("builds strict CSP, injects meta + shims, and clamps values", () => {
    const html = "<!doctype html><html><body>App</body></html>";
    const csp = {
      connectDomains: ["https://api.example.com", "javascript:alert(1)"],
      resourceDomains: ["https://*.cdn.dev"],
    };

    const policy = contentSecurityPolicy(csp);
    expect(policy.startsWith("default-src 'none'; script-src 'unsafe-inline' https://*.cdn.dev")).toBe(true);
    expect(policy).toContain("connect-src https://api.example.com");
    expect(policy).not.toContain("javascript:");
    expect(policy).toContain("frame-src 'none'");

    const prepared = preparedMcpAppHtml(html, csp);
    expect(prepared.startsWith('<!doctype html><meta http-equiv="Content-Security-Policy"')).toBe(true);
    expect(prepared).toContain("Document.prototype");
    expect(prepared).toContain("ui/notifications/host-context-changed");
    expect(preparedMcpAppHtml("<p>x</p>", null).startsWith("<!doctype html><meta")).toBe(true);

    expect(allowAttribute(["camera", "clipboardWrite"])).toBe("camera; clipboard-write");
    expect(allowAttribute(null)).toBe("");

    expect(clampHeight(10)).toBe(80);
    expect(clampHeight(5000)).toBe(2000);
    expect(clampHeight(420.4)).toBe(420);

    expect(downloadName("ui://x/report.csv", null)).toBe("report.csv");
    expect(downloadName(null, "../a:b")).toBe("..-a-b");
    expect(downloadName(null, null)).toBe("download");
  });

  it("validates modelContext and encodes/parses/strips MCP app fences", () => {
    expect(modelContext([{ type: "text", text: "Selected: 3 rows" }], null)).toEqual({
      valid: true,
      text: "Selected: 3 rows",
    });
    expect(modelContext([], null)).toEqual({ valid: true, text: null });
    expect(modelContext([{ type: "image" }], null)).toEqual({ valid: false });
    expect(modelContext([{ type: "text", text: "x".repeat(20_000) }], null)).toEqual({ valid: false });

    const reference = {
      file: "/tmp/a.html",
      server: "charts",
      tool: "plot",
      resourceUri: "ui://chart",
    };
    const output = encodeMcpApp(reference, "Plotted");
    const parsed = parseMcpUiResource(output);
    expect(parsed?.uri).toBe("ui://chart");
    expect(parsed?.app).toEqual(reference);
    expect(stripMcpUi(output)).toBe("Plotted");

    const rawUi = 'Done\n\n```nook-mcp-ui\n{"uri":"ui://inline","html":"<p>hi</p>"}\n```';
    const parsedUi = parseMcpUiResource(rawUi);
    expect(parsedUi).toEqual({ uri: "ui://inline", html: "<p>hi</p>", link: null, app: null });
    expect(stripMcpUi(rawUi)).toBe("Done");

    const linkUi = '```nook-mcp-ui\n{"uri":"ui://ext","url":"https://example.com/app"}\n```';
    expect(parseMcpUiResource(linkUi)).toEqual({
      uri: "ui://ext",
      html: null,
      link: "https://example.com/app",
      app: null,
    });
    expect(parseMcpUiResource('```nook-mcp-ui\n{"uri":"ui://bad","url":"file:///etc/passwd"}\n```')).toBeNull();
  });

  it("normalizes tool results by dropping nulls and ensuring content array", () => {
    expect(normalizedToolResult({ content: [{ type: "text", text: "ok" }], structuredContent: null, _meta: null })).toEqual({
      content: [{ type: "text", text: "ok" }],
    });
    expect(normalizedToolResult({ isError: true })).toEqual({ isError: true, content: [] });
  });
});

describe("McpAppHost JSON-RPC 2.0 protocol", () => {
  const flush = () => new Promise((resolve) => setTimeout(resolve, 0));

  function makeHost(overrides: Partial<McpAppHostActions> = {}) {
    const posted: Record<string, unknown>[] = [];
    const sent: string[] = [];
    let contextUpdate: { seen: boolean; text: string | null } = { seen: false, text: null };
    let displayMode: "inline" | "fullscreen" = "inline";
    let lastSize: { width: number | null; height: number | null } | null = null;
    let teardownRequested = 0;

    const actions: McpAppHostActions = {
      post: (m) => posted.push(m),
      hostContext: () => ({
        theme: "dark",
        displayMode,
        availableDisplayModes: ["inline", "fullscreen"],
      }),
      callTool: async (name) => ({ content: [{ type: "text", text: name }], _meta: null }),
      readResource: async () => ({ contents: [] }),
      openLink: async () => {},
      sendMessage: async (text) => {
        sent.push(text);
      },
      updateModelContext: async (text) => {
        contextUpdate = { seen: true, text };
      },
      requestDisplayMode: async (mode) => {
        displayMode = mode;
        return mode;
      },
      downloadFiles: async () => {},
      onSizeChanged: (width, height) => {
        lastSize = { width, height };
      },
      onRequestTeardown: () => {
        teardownRequested += 1;
      },
      ...overrides,
    };

    const host = new McpAppHost(
      {
        file: null,
        server: "charts",
        tool: "plot",
        resourceUri: "ui://chart",
        arguments: '{"x":1}',
        result: '{"content":[{"type":"text","text":"ok"}],"structuredContent":null}',
      },
      "1.0",
      actions,
    );

    return {
      host,
      posted,
      sent,
      getContextUpdate: () => contextUpdate,
      setDisplayMode: (m: "inline" | "fullscreen") => {
        displayMode = m;
      },
      getLastSize: () => lastSize,
      getTeardownRequested: () => teardownRequested,
    };
  }

  it("handles initialize, tool-input/result, tool calls, links, messages, context, display mode, errors, and downloads", async () => {
    const { host, posted, sent, getContextUpdate, getLastSize, getTeardownRequested } = makeHost();

    host.receive({ jsonrpc: "2.0", id: 1, method: "ui/initialize", params: { protocolVersion: "2026-01-26" } });
    const initResult = posted[posted.length - 1]?.result as Record<string, unknown>;
    expect(initResult.protocolVersion).toBe(MCP_APP_PROTOCOL_VERSION);
    expect((initResult.hostInfo as Record<string, unknown>).name).toBe("nook");
    expect((initResult.hostCapabilities as Record<string, unknown>).serverTools).toBeDefined();

    host.receive({ jsonrpc: "2.0", method: "ui/notifications/initialized" });
    const notifMethods = posted.filter((m) => typeof m.method === "string").map((m) => m.method);
    expect(notifMethods).toEqual(["ui/notifications/tool-input", "ui/notifications/tool-result"]);
    const toolResultParams = posted[posted.length - 1]?.params as Record<string, unknown>;
    expect(toolResultParams.structuredContent).toBeUndefined();

    host.receive({ jsonrpc: "2.0", id: 2, method: "tools/call", params: { name: "refresh", arguments: {} } });
    await flush();
    expect((posted[posted.length - 1]?.result as Record<string, unknown>)?._meta).toBeUndefined();

    host.receive({
      jsonrpc: "2.0",
      id: 3,
      method: "ui/message",
      params: { role: "user", content: [{ type: "text", text: "Explain this" }] },
    });
    await flush();
    expect(sent).toEqual(["Explain this"]);

    host.receive({ jsonrpc: "2.0", id: 4, method: "ui/open-link", params: { url: "file:///etc/passwd" } });
    expect((posted[posted.length - 1]?.error as Record<string, unknown>)?.code).toBe(-32602);

    host.receive({
      jsonrpc: "2.0",
      id: 5,
      method: "ui/update-model-context",
      params: { content: [{ type: "text", text: "row 3" }] },
    });
    await flush();
    expect(getContextUpdate()).toEqual({ seen: true, text: "row 3" });

    host.receive({ jsonrpc: "2.0", id: 6, method: "ui/request-display-mode", params: { mode: "fullscreen" } });
    await flush();
    expect((posted[posted.length - 1]?.result as Record<string, unknown>)?.mode).toBe("fullscreen");

    host.receive({ jsonrpc: "2.0", id: 7, method: "nope" });
    expect((posted[posted.length - 1]?.error as Record<string, unknown>)?.code).toBe(-32601);

    host.receive({
      jsonrpc: "2.0",
      id: 8,
      method: "ping",
      params: { pad: "x".repeat(MCP_APP_MAX_MESSAGE_BYTES) },
    });
    expect((posted[posted.length - 1]?.error as Record<string, unknown>)?.code).toBe(-32600);

    host.receive({ jsonrpc: "2.0", method: "ui/notifications/size-changed", params: { width: 500, height: 340 } });
    expect(getLastSize()).toEqual({ width: 500, height: 340 });

    host.receive({ jsonrpc: "2.0", method: "ui/notifications/request-teardown" });
    expect(getTeardownRequested()).toBe(1);

    const parsedDownloads = parseDownloads([{ type: "resource", resource: { uri: "ui://r/a.txt", text: "hi" } }]);
    expect(parsedDownloads).toHaveLength(1);
    expect(parsedDownloads?.[0]).toEqual({
      kind: "embedded",
      name: "a.txt",
      mimeType: "application/octet-stream",
      data: new TextEncoder().encode("hi"),
    });
    expect(parseDownloads([{ type: "image" }])).toBeNull();
  });

  it("maps download refusal to { isError: true }, diffs hostContext, and runs teardown with reply/timeout", async () => {
    const { host, posted, setDisplayMode } = makeHost({
      downloadFiles: async () => {
        throw new McpAppRefusal("You did not allow this.");
      },
    });

    host.receive({ jsonrpc: "2.0", id: 1, method: "ui/initialize", params: {} });
    host.receive({ jsonrpc: "2.0", method: "ui/notifications/initialized" });

    // Host context diff only sends changed keys.
    setDisplayMode("fullscreen");
    host.updateHostContext();
    const diffMsg = posted[posted.length - 1];
    expect(diffMsg?.method).toBe("ui/notifications/host-context-changed");
    expect(diffMsg?.params).toEqual({ displayMode: "fullscreen" });

    // Refused download resolves with { isError: true } rather than JSON-RPC error.
    host.receive({
      jsonrpc: "2.0",
      id: 10,
      method: "ui/download-file",
      params: { contents: [{ type: "resource", resource: { uri: "ui://r/a.txt", text: "hi" } }] },
    });
    await flush();
    expect(posted[posted.length - 1]?.result).toEqual({ isError: true });

    // Teardown completes when the app replies to nook-teardown.
    const onDone = vi.fn();
    host.teardown(onDone, 2000);
    expect(posted[posted.length - 1]?.method).toBe("ui/resource-teardown");
    expect(posted[posted.length - 1]?.id).toBe("nook-teardown");
    expect(onDone).not.toHaveBeenCalled();

    host.receive({ jsonrpc: "2.0", id: "nook-teardown", result: {} });
    expect(onDone).toHaveBeenCalledTimes(1);
  });
});
