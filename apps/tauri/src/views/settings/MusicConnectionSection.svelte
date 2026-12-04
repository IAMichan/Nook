<script lang="ts">
  // Settings › Services › Music (`MusicConnectionSection` on the Mac, UI-83):
  // Spotify connection row + step-by-step PKCE setup sheet, Keep listening history toggle, and confirmed Clear history.
  import { listen } from "@tauri-apps/api/event";
  import { openUrl } from "@tauri-apps/plugin-opener";
  import { services, type ServicePrefs, type SpotifyConnectStatus } from "../../lib/services";
  import { ask } from "../../lib/confirm.svelte";
  import { tr } from "../../lib/i18n.svelte";
  import ServiceIcon from "../connectors/ServiceIcon.svelte";
  import Sheet from "../../components/ui/Sheet.svelte";
  import Ico from "../../components/ui/Ico.svelte";

  const SPOTIFY_DASHBOARD_URL = "https://developer.spotify.com/dashboard";
  const DEFAULT_REDIRECT_URI = "http://127.0.0.1:43821/spotify/callback";

  let {
    prefs,
    onSaveMusicHistory,
    onSpotifyChange,
  }: {
    prefs: ServicePrefs;
    onSaveMusicHistory: (on: boolean) => void | Promise<void>;
    onSpotifyChange?: (connected: boolean) => void;
  } = $props();

  let status = $state<SpotifyConnectStatus | null>(null);
  let sheetOpen = $state(false);
  let clientId = $state("");
  let callbackCode = $state("");
  let waiting = $state(false);
  let busy = $state(false);
  let error = $state<string | null>(null);
  let copied = $state(false);
  let cleared = $state(false);
  let clearing = $state(false);

  const connected = $derived(!!status?.connected);
  const redirectUri = $derived(status?.redirectUri || DEFAULT_REDIRECT_URI);
  const accountLabel = $derived(status?.displayName || status?.userId || null);

  async function refreshStatus() {
    try {
      const s = await services.spotifyStatus();
      status = s;
      if (s.clientId && !clientId) clientId = s.clientId;
      if (s.connected) {
        waiting = false;
        callbackCode = "";
        error = null;
      }
      onSpotifyChange?.(s.connected);
    } catch {
      status = {
        connected: false,
        clientId: "",
        redirectUri: DEFAULT_REDIRECT_URI,
        authorizeUrl: null,
        userId: null,
        displayName: null,
      };
      onSpotifyChange?.(false);
    }
  }

  $effect(() => {
    refreshStatus();
    const un = listen("music-spotify-connected", () => {
      waiting = false;
      refreshStatus();
    });
    return () => {
      un.then((f) => f());
    };
  });

  function openSheet() {
    error = null;
    sheetOpen = true;
    refreshStatus();
  }

  async function copyRedirect() {
    try {
      await navigator.clipboard.writeText(redirectUri);
      copied = true;
      setTimeout(() => (copied = false), 1800);
    } catch {
      // Clipboard API unavailable in preview mode.
    }
  }

  async function startSignIn() {
    if (!clientId.trim()) return;
    busy = true;
    error = null;
    try {
      const res = await services.spotifyConnect({ clientId: clientId.trim(), redirectUri });
      status = res;
      waiting = !res.connected;
      onSpotifyChange?.(res.connected);
    } catch (e) {
      error = String(e);
      waiting = false;
    } finally {
      busy = false;
    }
  }

  async function finishWithCode() {
    if (!callbackCode.trim()) return;
    busy = true;
    error = null;
    try {
      const res = await services.spotifyConnect({
        clientId: clientId.trim() || null,
        redirectUri,
        callbackCode: callbackCode.trim(),
      });
      status = res;
      callbackCode = "";
      waiting = false;
      onSpotifyChange?.(res.connected);
    } catch (e) {
      error = String(e);
    } finally {
      busy = false;
    }
  }

  async function signOut() {
    const ok = await ask({
      question: tr("Uitloggen bij Spotify?", "Sign out of Spotify?"),
      detail: tr(
        "Nook vergeet je Spotify-aanmelding op deze computer. Je kunt altijd opnieuw inloggen.",
        "Nook forgets your Spotify sign-in on this computer. You can sign in again any time.",
      ),
      confirmTitle: tr("Uitloggen", "Sign out"),
    });
    if (!ok) return;
    busy = true;
    error = null;
    try {
      status = await services.spotifyDisconnect();
      waiting = false;
      callbackCode = "";
      onSpotifyChange?.(false);
    } catch (e) {
      error = String(e);
    } finally {
      busy = false;
    }
  }

  async function clearHistory() {
    const ok = await ask({
      question: tr("Je luistergeschiedenis wissen?", "Clear your listening history?"),
      detail: tr(
        "Je recente nummers, recente zoekopdrachten en luisterstatistieken worden gewist.",
        "Your recent tracks, recent searches and listening stats will be erased.",
      ),
      confirmTitle: tr("Geschiedenis wissen", "Clear history"),
    });
    if (!ok) return;
    clearing = true;
    try {
      await services.clearMusicHistory();
      cleared = true;
      setTimeout(() => (cleared = false), 2200);
    } finally {
      clearing = false;
    }
  }
</script>

<div class="row">
  <button
    type="button"
    class="plain music-row-btn"
    onclick={openSheet}
    title={tr("Klik om Spotify te beheren", "Click to manage Spotify")}
  >
    <ServiceIcon domain="spotify.com" title="Spotify" />
    <span class="text">
      <span>
        Spotify
        {#if connected && accountLabel}
          <span class="faint small"> · {accountLabel}</span>
        {/if}
      </span>
      <span class="faint small">
        {tr("Zoek, speel af en zet nummers in je wachtrij vanuit de Muziek-tab.", "Search, play and add tracks to your queue from the Music tab.")}
      </span>
    </span>
  </button>
  <span class="music-actions">
    <span class="pill" class:connected>
      {connected ? tr("Verbonden", "Connected") : tr("Niet gekoppeld", "Not linked")}
    </span>
    {#if connected}
      <button type="button" class="ghost danger small" disabled={busy} onclick={signOut}>
        {tr("Uitloggen", "Sign out")}
      </button>
    {:else}
      <button type="button" class="small" onclick={openSheet}>
        {tr("Inloggen", "Sign in")}
      </button>
    {/if}
  </span>
</div>

<label class="row">
  <span>
    {tr("Luistergeschiedenis bewaren", "Keep listening history")}
    <br />
    <small>
      {tr(
        "Onthoudt wat je luistert zodat Nook je recente nummers en luisterstatistieken kan tonen.",
        "Remembers what you listen to so Nook can show your recent tracks and listening stats.",
      )}
    </small>
  </span>
  <input
    type="checkbox"
    role="switch"
    checked={prefs.musicHistory ?? true}
    onchange={(e) => onSaveMusicHistory(e.currentTarget.checked)}
  />
</label>

<div class="row">
  <span>{tr("Luistergeschiedenis", "Listening history")}</span>
  <span class="music-actions">
    {#if cleared}
      <span class="faint small">{tr("Gewist", "Cleared")}</span>
    {/if}
    <button type="button" class="small" disabled={clearing} onclick={clearHistory}>
      {tr("Geschiedenis wissen", "Clear history")}
    </button>
  </span>
</div>

{#if sheetOpen}
  <Sheet onclose={() => (sheetOpen = false)} label="Spotify">
    <div class="spotify-sheet">
      <div class="sheet-head">
        <ServiceIcon domain="spotify.com" title="Spotify" size={36} />
        <div class="text">
          <strong>Spotify</strong>
          <span class="faint small">
            {tr("Zoek, speel af en zet nummers in je wachtrij vanuit de Muziek-tab.", "Search, play and add tracks to your queue from the Music tab.")}
          </span>
        </div>
      </div>

      {#if connected}
        <div class="connected-box">
          <div class="connected-line">
            <Ico name="check" size={14} />
            <strong>
              {accountLabel
                ? tr("Verbonden als {name}", "Connected as {name}", { name: accountLabel })
                : tr("Verbonden met Spotify", "Connected to Spotify")}
            </strong>
          </div>
          <p class="faint small">
            {tr(
              "Je kunt nu zoeken, afspelen en nummers aan je Spotify-wachtrij toevoegen vanuit de Muziek-tab.",
              "You can now search, play and add tracks to your Spotify queue from the Music tab.",
            )}
          </p>
        </div>
      {:else}
        <ol class="steps">
          <li>
            <div class="step-title">{tr("1. Maak een Spotify-app", "1. Create a Spotify app")}</div>
            <p class="faint small">
              {tr(
                "Open het Spotify Developer Dashboard, maak een app aan en voeg onderstaande Redirect URI toe.",
                "Open the Spotify Developer Dashboard, create an app, and add the Redirect URI below.",
              )}
            </p>
            <div class="step-controls">
              <button type="button" class="small" onclick={() => openUrl(SPOTIFY_DASHBOARD_URL)}>
                <Ico name="external-link" size={12} />
                {tr("Spotify Dashboard openen", "Open Spotify Dashboard")}
              </button>
            </div>
            <div class="redirect-row">
              <code>{redirectUri}</code>
              <button type="button" class="small" onclick={copyRedirect}>
                <Ico name={copied ? "check" : "copy"} size={12} />
                {copied ? tr("Gekopieerd", "Copied") : tr("Kopieer", "Copy")}
              </button>
            </div>
          </li>

          <li>
            <div class="step-title">{tr("2. Plak je Client ID", "2. Paste your Client ID")}</div>
            <input
              type="text"
              class="mono-input"
              placeholder={tr("Spotify Client ID", "Spotify Client ID")}
              aria-label={tr("Spotify Client ID", "Spotify Client ID")}
              bind:value={clientId}
            />
          </li>

          <li>
            <div class="step-title">{tr("3. Log in bij Spotify", "3. Sign in to Spotify")}</div>
            {#if waiting}
              <p class="faint small">
                {tr(
                  "Rond het inloggen af in je browser. Opent de terugkoppeling niet vanzelf, plak dan hieronder de callback-URL of code.",
                  "Finish signing in in your browser. If the redirect does not complete automatically, paste the callback URL or code below.",
                )}
              </p>
              <div class="callback-row">
                <input
                  type="text"
                  class="mono-input"
                  placeholder={tr("Callback-URL of code plakken", "Paste callback URL or code")}
                  aria-label={tr("Callback-URL of code plakken", "Paste callback URL or code")}
                  bind:value={callbackCode}
                  onkeydown={(e) => {
                    if (e.key === "Enter" && callbackCode.trim()) finishWithCode();
                  }}
                />
                <button type="button" class="small" disabled={busy || !callbackCode.trim()} onclick={finishWithCode}>
                  {tr("Voltooien", "Finish")}
                </button>
              </div>
              <button type="button" class="ghost small" onclick={() => (waiting = false)}>
                {tr("Annuleren", "Cancel")}
              </button>
            {:else}
              <button
                type="button"
                class="primary small"
                disabled={busy || !clientId.trim()}
                onclick={startSignIn}
              >
                {tr("Inloggen met Spotify", "Sign in with Spotify")}
              </button>
            {/if}
          </li>
        </ol>
      {/if}

      {#if error}
        <p class="err-note">{error}</p>
      {/if}

      <div class="sheet-foot">
        {#if connected}
          <button type="button" class="ghost danger small" disabled={busy} onclick={signOut}>
            {tr("Uitloggen", "Sign out")}
          </button>
        {:else}
          <span></span>
        {/if}
        <button type="button" class="small" onclick={() => (sheetOpen = false)}>
          {tr("Klaar", "Done")}
        </button>
      </div>
    </div>
  </Sheet>
{/if}

<style>
  .music-row-btn {
    display: flex;
    align-items: center;
    gap: var(--space-10);
    min-width: 0;
    flex: 1;
    text-align: left;
    background: none;
    border: 0;
    padding: 0;
    color: inherit;
    cursor: pointer;
  }
  .text {
    display: flex;
    flex-direction: column;
    gap: var(--space-2);
    min-width: 0;
  }
  .music-actions {
    display: flex;
    align-items: center;
    gap: var(--space-8);
    flex: none;
  }
  .pill {
    font: var(--text-label);
    color: var(--text2);
    background: var(--surface2);
    border: 1px solid var(--border);
    border-radius: 999px;
    padding: var(--space-2) var(--space-8);
  }
  .pill.connected {
    color: var(--mint);
    border-color: var(--mint);
  }
  .spotify-sheet {
    display: flex;
    flex-direction: column;
    gap: var(--space-16);
    min-width: min(460px, 82vw);
    max-width: 520px;
  }
  .sheet-head {
    display: flex;
    align-items: center;
    gap: var(--space-12);
  }
  .connected-box {
    display: flex;
    flex-direction: column;
    gap: var(--space-6);
    padding: var(--space-12);
    border-radius: var(--radius-md);
    border: 1px solid var(--border);
    background: var(--surface2);
  }
  .connected-line {
    display: flex;
    align-items: center;
    gap: var(--space-8);
    color: var(--mint);
  }
  .connected-box p {
    margin: 0;
  }
  .steps {
    list-style: none;
    margin: 0;
    padding: 0;
    display: flex;
    flex-direction: column;
    gap: var(--space-14);
  }
  .steps li {
    display: flex;
    flex-direction: column;
    gap: var(--space-8);
    padding: var(--space-12);
    border-radius: var(--radius-md);
    border: 1px solid var(--border);
    background: var(--surface2);
  }
  .steps p {
    margin: 0;
  }
  .step-title {
    font: var(--text-emphasis);
    color: var(--paper);
  }
  .step-controls,
  .redirect-row,
  .callback-row {
    display: flex;
    align-items: center;
    gap: var(--space-8);
  }
  .redirect-row code {
    flex: 1;
    min-width: 0;
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
    font-family: var(--mono);
    font: var(--text-detail);
    color: var(--text1);
    background: var(--surface);
    border: 1px solid var(--border);
    border-radius: var(--radius-sm);
    padding: var(--space-4) var(--space-8);
  }
  .mono-input {
    width: 100%;
    font-family: var(--mono);
  }
  .callback-row .mono-input {
    flex: 1;
    min-width: 0;
  }
  .err-note {
    margin: 0;
    color: var(--coral);
    font: var(--text-detail);
  }
  .sheet-foot {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: var(--space-10);
    padding-top: var(--space-8);
    border-top: 1px solid var(--border);
  }
</style>
