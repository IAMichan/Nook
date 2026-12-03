<script module lang="ts">
  // Only one MCP app may be fullscreen at a time (matching `McpAppSession.fullscreenSession` on the Mac).
  let activeFullscreenId: string | null = null;
</script>

<script lang="ts">
  // MCP apps (`ui://` resources) in a sandboxed frame (`McpAppViews` on the Mac, BR-42).
  // The page runs inside `<iframe sandbox="allow-scripts allow-forms">` (opaque origin, no popups, no access to Nook)
  // under its own Content-Security-Policy, speaking JSON-RPC 2.0 over `postMessage` to `McpAppHost`.
  // Fullscreen expands the exact same live iframe element without reloading it, so the app preserves its state.
  import { openUrl } from "@tauri-apps/plugin-opener";
  import Ico from "../../../components/ui/Ico.svelte";
  import { ask } from "../../../lib/confirm.svelte";
  import { tr, locale } from "../../../lib/i18n.svelte";
  import { workspaceApi, type McpAppReference, type McpUiResource, type RunEvent } from "../../../lib/workspace/api";
  import {
    MCP_APP_DEFAULT_HEIGHT,
    MCP_APP_MAX_DOWNLOAD_BYTES,
    MCP_APP_MAX_HEIGHT,
    McpAppHost,
    McpAppRefusal,
    allowAttribute,
    base64ToBytes,
    bytesToBase64,
    clampHeight,
    mcpAppStyleVariables,
    preparedMcpAppHtml,
    stripMcpUi,
    type McpAppDisplayMode,
    type McpAppDownload,
  } from "../../../lib/workspace/mcp-apps";

  let {
    runId,
    resource,
    event,
    hasPendingApproval = false,
  }: {
    runId: string;
    resource: McpUiResource;
    event: RunEvent;
    hasPendingApproval?: boolean;
  } = $props();

  const reference = $derived<McpAppReference>(
    resource.app ?? {
      file: null,
      server: null,
      tool: event.tool ?? "app",
      resourceUri: resource.uri,
      csp: null,
      permissions: null,
      prefersBorder: null,
      arguments: event.detail ?? null,
      result: event.output ? stripMcpUi(event.output) : null,
    },
  );

  const allowAttr = $derived(allowAttribute(reference.permissions));
  const titleLabel = $derived(reference.server ? `${reference.server} · ${reference.tool}` : tr("App", "App"));
  const fullscreenTitle = $derived(reference.server ?? reference.tool);
  const showBorder = $derived(reference.prefersBorder !== false);

  let html = $state<string | null>(null);
  let mode = $state<McpAppDisplayMode>("inline");
  let height = $state<number>(MCP_APP_DEFAULT_HEIGHT);
  let closed = $state(false);
  let left = $state(false);
  let reloadKey = $state(0);

  let frameWrapEl = $state<HTMLDivElement | null>(null);
  let iframeEl = $state<HTMLIFrameElement | null>(null);
  let loadCount = 0;
  let host: McpAppHost | null = null;

  // Load the saved HTML file for Codex-captured apps, or prepare inline HTML carried in `nook-mcp-ui`.
  $effect(() => {
    const file = resource.app?.file ?? null;
    const inlineHtml = resource.html ?? null;
    const currentRun = runId;
    let stale = false;
    if (file) {
      workspaceApi
        .mcpAppHtml(currentRun, file)
        .then((content) => {
          if (!stale) html = content;
        })
        .catch(() => {
          if (!stale) html = null;
        });
    } else if (inlineHtml !== null) {
      html = preparedMcpAppHtml(inlineHtml, null);
    } else {
      html = null;
    }
    return () => {
      stale = true;
    };
  });

  // The agent waits for user approval: step aside from fullscreen immediately.
  $effect(() => {
    if (hasPendingApproval && mode === "fullscreen") {
      exitFullscreen();
    }
  });

  function enterFullscreen(): boolean {
    if (mode !== "inline" || html === null || closed || left) return false;
    if (hasPendingApproval) return false;
    if (activeFullscreenId !== null && activeFullscreenId !== event.id) return false;
    activeFullscreenId = event.id;
    mode = "fullscreen";
    queueMicrotask(() => host?.updateHostContext());
    return true;
  }

  function exitFullscreen(): void {
    if (mode !== "fullscreen") return;
    mode = "inline";
    if (activeFullscreenId === event.id) activeFullscreenId = null;
    queueMicrotask(() => host?.updateHostContext());
  }

  function reload(): void {
    exitFullscreen();
    host?.dispose();
    host = null;
    closed = false;
    left = false;
    loadCount = 0;
    reloadKey += 1;
  }

  function buildHostContext(): Record<string, unknown> {
    const rect = iframeEl?.getBoundingClientRect() ?? frameWrapEl?.getBoundingClientRect();
    const width = Math.max(1, Math.round(rect?.width ?? 600));
    const currentHeight = Math.max(1, Math.round(rect?.height ?? height));
    const dimensions =
      mode === "inline"
        ? { width, maxHeight: MCP_APP_MAX_HEIGHT }
        : { width, height: currentHeight };
    const { theme, variables } = mcpAppStyleVariables();
    const tz =
      typeof Intl !== "undefined" ? Intl.DateTimeFormat().resolvedOptions().timeZone || "UTC" : "UTC";
    return {
      theme,
      styles: { variables },
      displayMode: mode,
      availableDisplayModes: ["inline", "fullscreen"],
      containerDimensions: dimensions,
      platform: "desktop",
      locale: locale(),
      timeZone: tz,
      userAgent: "nook/1.0",
      deviceCapabilities: { touch: false, hover: true },
      toolInfo: { tool: { name: reference.tool } },
    };
  }

  async function confirmAction(question: string, detail: string): Promise<boolean> {
    return ask({
      question,
      detail,
      confirmTitle: tr("Sta toe", "Allow"),
      destructive: false,
    });
  }

  async function handleCallTool(name: string, args: Record<string, unknown>): Promise<Record<string, unknown>> {
    const server = reference.server;
    if (!server) {
      throw new McpAppRefusal(
        tr(
          "Deze agent laat apps geen tools of bronnen van de server gebruiken.",
          "This agent does not let apps use the server's tools or resources.",
        ),
      );
    }
    const info = await workspaceApi.mcpAppToolInfo(runId, server, name);
    if (!info.callable) {
      throw new McpAppRefusal(
        tr("De app mag de tool {name} niet aanroepen.", "The app may not call the tool {name}.", { name }),
      );
    }
    if (!info.readOnly) {
      const detail = JSON.stringify(args ?? {}).slice(0, 2000);
      const ok = await confirmAction(
        tr("Mag {server} „{tool}” uitvoeren?", "Allow {server} to run “{tool}”?", {
          server,
          tool: info.title ?? name,
        }),
        detail,
      );
      if (!ok) {
        throw new McpAppRefusal(tr("Je hebt dit niet toegestaan.", "You did not allow this."));
      }
    }
    return workspaceApi.mcpAppCallTool(runId, server, name, args);
  }

  async function handleReadResource(uri: string): Promise<Record<string, unknown>> {
    const server = reference.server;
    if (!server) {
      throw new McpAppRefusal(
        tr(
          "Deze agent laat apps geen tools of bronnen van de server gebruiken.",
          "This agent does not let apps use the server's tools or resources.",
        ),
      );
    }
    return workspaceApi.mcpAppReadResource(runId, server, uri);
  }

  async function handleDownloadFiles(files: McpAppDownload[]): Promise<void> {
    const names = files.map((f) => f.name).join("\n");
    const ok = await confirmAction(
      tr("De app {tool} wil deze bestanden bewaren:", "The {tool} app wants to save these files:", {
        tool: reference.tool,
      }),
      names,
    );
    if (!ok) {
      throw new McpAppRefusal(tr("Je hebt dit niet toegestaan.", "You did not allow this."));
    }
    const encoder = new TextEncoder();
    for (const file of files) {
      let bytes: Uint8Array | null = null;
      if (file.kind === "embedded") {
        bytes = file.data;
      } else {
        const read = await handleReadResource(file.uri);
        const contents = Array.isArray(read.contents) ? read.contents : [];
        const first =
          contents[0] && typeof contents[0] === "object" && !Array.isArray(contents[0])
            ? (contents[0] as Record<string, unknown>)
            : null;
        if (first && typeof first.text === "string") {
          bytes = encoder.encode(first.text);
        } else if (first && typeof first.blob === "string") {
          bytes = base64ToBytes(first.blob);
        }
        if (!bytes) {
          throw new McpAppRefusal(tr("Het bestand had geen inhoud.", "The file had no content."));
        }
      }
      if (bytes.byteLength > MCP_APP_MAX_DOWNLOAD_BYTES) {
        throw new McpAppRefusal(tr("Het bestand is groter dan 25 MB.", "The file is larger than 25 MB."));
      }
      const saved = await workspaceApi.mcpAppSaveFile(file.name, bytesToBase64(bytes));
      if (!saved) {
        throw new McpAppRefusal(tr("Je hebt dit niet toegestaan.", "You did not allow this."));
      }
    }
  }

  // Create and wire the JSON-RPC 2.0 host whenever the iframe is active (recreated on reload).
  $effect(() => {
    const currentHtml = html;
    const _reload = reloadKey;
    if (currentHtml === null || closed || left) return;

    loadCount = 0;
    const contextKey = event.id.slice(0, 8).toLowerCase();
    const instance = new McpAppHost(reference, "1.0", {
      post: (msg) => {
        iframeEl?.contentWindow?.postMessage(msg, "*");
      },
      hostContext: () => buildHostContext(),
      callTool: handleCallTool,
      readResource: handleReadResource,
      openLink: async (url) => {
        const ok = await confirmAction(
          tr("Deze link openen in je browser?", "Open this link in your browser?"),
          url,
        );
        if (!ok) {
          throw new McpAppRefusal(tr("Je hebt dit niet toegestaan.", "You did not allow this."));
        }
        await openUrl(url);
      },
      sendMessage: async (text) => {
        const ok = await confirmAction(
          tr(
            "De app {tool} wil dit als jouw bericht naar de agent sturen:",
            "The {tool} app wants to send this to the agent as your message:",
            { tool: reference.tool },
          ),
          text,
        );
        if (!ok) {
          throw new McpAppRefusal(tr("Je hebt dit niet toegestaan.", "You did not allow this."));
        }
        await workspaceApi.mcpAppSendMessage(runId, text);
      },
      updateModelContext: async (text) => {
        await workspaceApi.mcpAppSetContext(runId, contextKey, text);
      },
      requestDisplayMode: async (requested) => {
        if (requested === "fullscreen") {
          return enterFullscreen() ? "fullscreen" : mode;
        }
        exitFullscreen();
        return "inline";
      },
      downloadFiles: handleDownloadFiles,
      onSizeChanged: (_width, nextHeight) => {
        if (mode === "inline" && nextHeight !== null) {
          height = clampHeight(nextHeight);
        }
      },
      onRequestTeardown: () => {
        if (mode === "fullscreen") {
          exitFullscreen();
          return;
        }
        instance.teardown(() => {
          closed = true;
        });
      },
    });
    host = instance;

    const onMessage = (e: MessageEvent) => {
      if (!iframeEl || e.source !== iframeEl.contentWindow) return;
      instance.receive(e.data);
    };
    window.addEventListener("message", onMessage);

    return () => {
      window.removeEventListener("message", onMessage);
      instance.dispose();
      if (host === instance) host = null;
      if (activeFullscreenId === event.id) activeFullscreenId = null;
    };
  });

  // Notify the app when its container is resized.
  $effect(() => {
    const target = frameWrapEl;
    if (!target || typeof ResizeObserver === "undefined") return;
    const ro = new ResizeObserver(() => {
      host?.updateHostContext();
    });
    ro.observe(target);
    return () => ro.disconnect();
  });

  function onIframeLoad(): void {
    loadCount += 1;
    if (loadCount > 1) {
      exitFullscreen();
      host?.dispose();
      host = null;
      left = true;
    }
  }

  function onWindowKeydown(e: KeyboardEvent): void {
    if (e.key === "Escape" && mode === "fullscreen") {
      e.preventDefault();
      exitFullscreen();
    }
  }
</script>

<svelte:window onkeydown={onWindowKeydown} />

<div class="mcp-app">
  <div class="head">
    <span class="app-ico"><Ico name="square-dashed" size={12} stroke={2} /></span>
    <span class="title">{titleLabel}</span>
    <span class="uri mono" title={resource.uri}>{resource.uri}</span>
    <span class="spacer"></span>
    {#if html !== null && !closed && !left && mode === "inline"}
      <button
        type="button"
        class="icon-btn"
        title={tr("Schermvullend", "Fullscreen")}
        aria-label={tr("Schermvullend", "Fullscreen")}
        onclick={() => enterFullscreen()}
      >
        <Ico name="maximize-2" size={13} stroke={1.8} />
      </button>
    {/if}
  </div>

  {#if resource.link}
    <div class="action-row">
      <button type="button" class="small-btn" onclick={() => openUrl(resource.link!)}>
        {tr("Open de app", "Open the app")}
      </button>
    </div>
  {:else if closed || left}
    <div class="state-row">
      <span class="state-text">
        {left
          ? tr("De app verliet zijn pagina en is gestopt.", "The app left its page and was stopped.")
          : tr("De app {tool} is gesloten.", "The {tool} app was closed.", { tool: reference.tool })}
      </span>
      <button type="button" class="small-btn" onclick={reload}>
        {tr("Toon app", "Show app")}
      </button>
    </div>
  {:else if html !== null}
    <!-- Keep inline height while fullscreen so the timeline does not jump. -->
    {#if mode === "fullscreen"}
      <div class="fs-placeholder" class:bordered={showBorder} style:height="{height}px">
        <Ico name="maximize-2" size={13} stroke={1.8} />
        <span>{tr("De app staat schermvullend open.", "The app is open fullscreen.")}</span>
        <button type="button" class="small-btn" onclick={exitFullscreen}>
          {tr("Terug naar de tijdlijn", "Back to the timeline")}
        </button>
      </div>
    {/if}

    <!-- Live iframe surface: CSS switches between inline box and fullscreen overlay without remounting the iframe. -->
    <div
      class="surface"
      class:fullscreen={mode === "fullscreen"}
      class:bordered={mode === "inline" && showBorder}
      style:height={mode === "inline" ? `${height}px` : undefined}
      bind:this={frameWrapEl}
    >
      {#if mode === "fullscreen"}
        <div class="fs-bar">
          <span class="fs-title">{fullscreenTitle}</span>
          <span class="spacer"></span>
          <button
            type="button"
            class="icon-btn"
            title={tr("Terug naar de tijdlijn", "Back to the timeline")}
            aria-label={tr("Terug naar de tijdlijn", "Back to the timeline")}
            onclick={exitFullscreen}
          >
            <Ico name="minimize-2" size={14} stroke={1.8} />
          </button>
        </div>
      {/if}
      {#key reloadKey}
        <iframe
          bind:this={iframeEl}
          title={titleLabel}
          sandbox="allow-scripts allow-forms"
          allow={allowAttr || undefined}
          srcdoc={html}
          referrerpolicy="no-referrer"
          onload={onIframeLoad}
        ></iframe>
      {/key}
    </div>
  {/if}
</div>

<style>
  .mcp-app {
    display: flex;
    flex-direction: column;
    gap: var(--space-6);
    margin-left: 24px;
    padding: var(--space-2) 0;
  }
  .head {
    display: flex;
    align-items: center;
    gap: var(--space-6);
    min-height: 20px;
    color: var(--text2);
  }
  .app-ico {
    display: inline-flex;
    flex: none;
    color: var(--text3);
  }
  .title {
    font: var(--text-label);
    flex: none;
    max-width: 55%;
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }
  .uri {
    font: var(--text-detail);
    color: var(--text3);
    min-width: 0;
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }
  .spacer {
    flex: 1 1 auto;
    min-width: var(--space-4);
  }
  .icon-btn {
    display: inline-flex;
    align-items: center;
    justify-content: center;
    width: 22px;
    height: 22px;
    padding: 0;
    border: none;
    border-radius: var(--radius-chip);
    background: transparent;
    color: var(--text2);
    cursor: pointer;
  }
  .icon-btn:hover {
    background: var(--row-hover);
    color: var(--paper);
  }
  .action-row,
  .state-row {
    display: flex;
    align-items: center;
    gap: var(--space-10);
    flex-wrap: wrap;
  }
  .state-text {
    font: var(--text-detail);
    color: var(--text3);
  }
  .small-btn {
    padding: var(--space-2) var(--space-8);
    border: 1px solid var(--line2);
    border-radius: var(--radius-chip);
    background: var(--well);
    color: var(--text2);
    font: var(--text-detail);
    cursor: pointer;
  }
  .small-btn:hover {
    background: var(--row-hover);
    color: var(--paper);
  }
  .fs-placeholder {
    display: flex;
    align-items: center;
    justify-content: center;
    gap: var(--space-10);
    width: 100%;
    border-radius: var(--radius-control);
    background: var(--well);
    color: var(--text3);
    font: var(--text-detail);
  }
  .fs-placeholder.bordered {
    border: 1px solid var(--line2);
  }
  .surface {
    width: 100%;
    border-radius: var(--radius-control);
    overflow: hidden;
    background: transparent;
    display: flex;
    flex-direction: column;
  }
  .surface.bordered {
    border: 1px solid var(--line2);
  }
  .surface.fullscreen {
    position: fixed;
    inset: 0;
    z-index: 900;
    width: auto;
    height: auto;
    border-radius: 0;
    border: none;
    background: var(--bg);
  }
  .fs-bar {
    display: flex;
    align-items: center;
    gap: var(--space-8);
    height: 40px;
    flex: none;
    padding: 0 var(--space-14);
    border-bottom: 1px solid var(--line2);
    background: var(--well);
    color: var(--text2);
  }
  .fs-title {
    font: var(--text-body);
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }
  iframe {
    display: block;
    width: 100%;
    height: 100%;
    flex: 1 1 auto;
    border: 0;
    background: transparent;
  }
</style>
