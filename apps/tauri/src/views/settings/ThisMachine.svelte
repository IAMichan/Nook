<script lang="ts">
  // Settings › Devices › Machines › "Use this computer from your Mac": the Mac shows and drives the sessions that run in
  // Nook here over one live companion connection (straight at home, the relay on the go), as t3code's clients drive its
  // server. Pairing is the code below, pasted into Nook on the Mac (Settings › Machines › Add a Nook computer); nothing
  // else is needed. Windows Firewall is checked here, because a per-user install never gets a rule for other networks.
  // SSH into WSL (`machine_host.rs`) stays an optional extra for ssh, git and a terminal from the Mac.
  import { companion, type CompanionInfo, type FirewallStatus, type MachineHostStatus } from "../../lib/companion";
  import { tr } from "../../lib/i18n.svelte";
  import ConfirmedButton from "../../components/ui/ConfirmedButton.svelte";
  import CopyIconButton from "../../components/ui/CopyIconButton.svelte";
  import Ico from "../../components/ui/Ico.svelte";
  import Spinner from "../../components/ui/Spinner.svelte";
  import { tip } from "../../components/ui/tip";
  import SettingNote from "./SettingNote.svelte";

  let info = $state<CompanionInfo | null>(null);
  let status = $state<MachineHostStatus | null>(null);
  let checking = $state(false);
  let settingUp = $state(false);
  let error = $state<string | null>(null);
  let firewall = $state<FirewallStatus | null>(null);
  let allowing = $state(false);

  async function checkFirewall() {
    firewall = await companion.firewallStatus().catch(() => null);
  }

  async function allowFirewall() {
    allowing = true;
    error = null;
    try {
      firewall = await companion.firewallAllow();
    } catch (e) {
      error = String(e) === "declined"
        ? tr("Windows vroeg om toestemming en die werd niet gegeven. Er is niets veranderd.", "Windows asked for permission and it was not given. Nothing changed.")
        : String(e);
    } finally {
      allowing = false;
    }
  }

  async function refresh() {
    info = await companion.info().catch(() => null);
  }

  async function check() {
    checking = true;
    status = await companion.machineStatus().catch(() => null);
    checking = false;
  }

  $effect(() => {
    void refresh();
    void check();
    void checkFirewall();
    const un = companion.onChanged(() => void refresh());
    return () => {
      un.then((f) => f()).catch(() => {});
    };
  });

  // While a code is open, the list follows: a Mac that pairs shows up without a refresh.
  $effect(() => {
    if (!info?.machinePairing) return;
    const timer = setInterval(() => void refresh(), 2000);
    return () => clearInterval(timer);
  });

  async function setUp() {
    settingUp = true;
    error = null;
    try {
      status = await companion.machineSetUp();
    } catch (e) {
      error = missingText(String(e));
      void check();
    } finally {
      settingUp = false;
    }
  }

  async function showCode() {
    error = null;
    try {
      info = await companion.beginMachinePairing();
    } catch (e) {
      error = String(e);
    }
  }

  /** What is missing, in words (`machine_host::missing`); anything else (a failed install's own words) as it is. */
  function missingText(code: string): string {
    const distro = status?.distro ?? "Ubuntu";
    switch (code) {
      case "wsl":
        return tr("WSL met Ubuntu staat nog niet op deze pc. Instellen installeert het.", "WSL with Ubuntu is not on this PC yet. Set up installs it.");
      case "linuxUser":
        return tr("Open {distro} één keer en maak je Linux-gebruiker aan.", "Open {distro} once and make your Linux user.", { distro });
      case "sshInWsl":
        return tr("Instellen zet de SSH-server in WSL.", "Set up puts the SSH server in WSL.");
      case "sshServer":
        return tr("Installeer en start eerst een SSH-server, bijvoorbeeld: sudo apt install openssh-server", "Install and start an SSH server first, for instance: sudo apt install openssh-server");
      case "wslInstalling":
        return tr(
          "WSL met Ubuntu wordt geïnstalleerd. Volg het venster, herstart als Windows erom vraagt, open Ubuntu één keer om je Linux-gebruiker te maken en kies dan opnieuw Instellen.",
          "Installing WSL with Ubuntu. Follow the window, restart when Windows asks, open Ubuntu once to make your Linux user, then choose Set up again.",
        );
      case "wslInstallFailed":
        return tr("Windows startte de installatie van WSL niet.", "Windows did not start the WSL installation.");
      default:
        return code;
    }
  }

  const relayOn = $derived(info?.away?.relay.enabled && info.away.relayStatus.state === "connected");
</script>

<div class="section-head">
  <h3>{tr("Gebruik deze computer vanaf je Mac", "Use this computer from your Mac")}</h3>
</div>
<p class="section-info">
  {tr(
    "Nook op je Mac toont de sessies van deze computer en stuurt ze, net als je telefoon. Koppel één keer met de code hieronder; daarna verbindt hij vanzelf: rechtstreeks thuis, via de relay onderweg.",
    "Nook on your Mac shows the sessions on this computer and drives them, like your phone does. Pair once with the code below; from then on it connects by itself: straight at home, through the relay on the go.",
  )}
</p>
<div class="group">
  {#each info?.machines ?? [] as m (m.id)}
    <div class="row machine">
      <span class="mark" aria-hidden="true"><Ico name="laptop" size={16} /></span>
      <span class="meta">
        <span class="name">{m.name}</span>
        <span class="detail">
          {m.lastSeen
            ? tr("Laatst verbonden {when}", "Last connected {when}", { when: new Date(m.lastSeen).toLocaleString() })
            : tr("Gekoppeld", "Paired")}
        </span>
      </span>
      <span class="actions" use:tip={tr("Ontkoppelen", "Unpair")}>
        <ConfirmedButton
          class="icon-danger"
          confirmTitle={tr("Ontkoppelen", "Unpair")}
          question={tr("“{name}” ontkoppelen?", "Unpair “{name}”?", { name: m.name })}
          detail={tr(
            "Die computer kan de sessies hier dan niet meer zien of sturen. Wat er nu draait blijft draaien.",
            "That computer can then no longer see or drive the sessions here. What runs now keeps running.",
          )}
          onconfirm={async () => { info = await companion.removeDevice(m.id); }}
        >
          <Ico name="trash-2" size={14} />
        </ConfirmedButton>
      </span>
    </div>
  {/each}

  {#if info?.machinePairing}
    <div class="row stacked">
      <span class="faint">
        {tr(
          "Plak deze code in Nook op je Mac: Instellingen › Machines › Nook-computer toevoegen. Hij werkt vijf minuten en één keer.",
          "Paste this code into Nook on your Mac: Settings › Machines › Add a Nook computer. It works for five minutes, once.",
        )}
      </span>
      <span class="code-row">
        <input class="code" readonly value={info.machinePairing.url} onfocus={(e) => e.currentTarget.select()} />
        <CopyIconButton text={info.machinePairing.url} title={tr("Kopieer de code", "Copy the code")} />
      </span>
    </div>
  {:else}
    <div class="row">
      <span>{tr("Koppel een Mac", "Pair a Mac")}</span>
      <button class="primary" onclick={showCode}>{tr("Toon code", "Show code")}</button>
    </div>
  {/if}

  {#if firewall?.supported}
    <div class="row machine">
      <span class="mark" aria-hidden="true"><Ico name="shield" size={16} /></span>
      <span class="meta">
        <span class="name">{tr("Windows Firewall", "Windows Firewall")}</span>
        {#if firewall.allowed}
          <span class="detail ok">{tr("Nook mag verbindingen ontvangen, op elk netwerk.", "Nook may receive connections, on every network.")}</span>
        {:else}
          <span class="detail">
            {firewall.blocked
              ? tr("Windows blokkeert Nook. Je Mac komt er thuis niet rechtstreeks bij, alleen via de relay.", "Windows blocks Nook. Your Mac cannot reach it straight at home, only through the relay.")
              : tr("Nook mag nog geen verbindingen ontvangen. Je Mac komt er thuis niet rechtstreeks bij, alleen via de relay.", "Nook may not receive connections yet. Your Mac cannot reach it straight at home, only through the relay.")}
          </span>
        {/if}
      </span>
      <span class="actions">
        {#if allowing}
          <Spinner size={14} />
        {:else if !firewall.allowed}
          <button class="primary" onclick={allowFirewall}>{tr("Toestaan", "Allow")}</button>
        {/if}
      </span>
    </div>
  {/if}

  {#if !relayOn}
    <div class="row stacked">
      <SettingNote
        text={tr(
          "Onderweg werkt het zodra Instellingen › Companion › Bereik deze computer buiten de deur aan staat en verbonden is. Thuis gaat het rechtstreeks.",
          "On the go it works once Settings › Companion › Reach this computer away from home is on and connected. At home it goes straight.",
        )}
      />
    </div>
  {/if}
  {#if error}
    <div class="row stacked"><SettingNote tone="error" text={error} /></div>
  {/if}
</div>

{#if status?.supported}
  <div class="section-head">
    <h3>{tr("SSH vanaf je Mac (optioneel)", "SSH from your Mac (optional)")}</h3>
  </div>
  <p class="section-info">
    {tr(
      "Niet nodig voor sessies. Wil je vanaf je Mac ook ssh, git of een terminal op deze computer gebruiken, stel dan hier SSH in en koppel daarna opnieuw.",
      "Not needed for sessions. To also use ssh, git or a terminal on this computer from your Mac, set up SSH here and pair again afterwards.",
    )}
  </p>
  <div class="group">
    <div class="row machine">
      <span class="mark" aria-hidden="true"><Ico name="server" size={16} /></span>
      <span class="meta">
        <span class="name">
          {status.distro
            ? tr("SSH in {distro}", "SSH in {distro}", { distro: status.distro })
            : tr("SSH op deze computer", "SSH on this computer")}
        </span>
        {#if checking || settingUp}
          <span class="detail">{settingUp ? tr("Instellen… dit kan een paar minuten duren.", "Setting up… this can take a few minutes.") : tr("Controleren…", "Checking…")}</span>
        {:else if status.ready}
          <span class="detail ok">{tr("Klaar. Je Mac logt in als {user}.", "Ready. Your Mac logs in as {user}.", { user: status.user ?? "" })}</span>
        {:else if status.message}
          <span class="detail">{missingText(status.message)}</span>
        {/if}
      </span>
      <span class="actions">
        {#if settingUp}
          <Spinner size={14} />
        {:else if !status.ready}
          <button class="ghost" disabled={checking} onclick={setUp}>{tr("Instellen", "Set up")}</button>
        {:else}
          <button class="ghost" disabled={checking} onclick={check}>{tr("Controleer", "Check")}</button>
        {/if}
      </span>
    </div>
  </div>
{/if}

<style>
  .machine { flex-wrap: nowrap; }
  .machine .mark { display: grid; place-items: center; width: 22px; flex: none; color: var(--text2); }
  .machine .meta { flex: 1 1 auto; min-width: 0; display: flex; flex-direction: column; gap: var(--space-2); }
  .machine .name { font: var(--text-emphasis); color: var(--paper); overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
  .machine .detail { font: var(--text-detail); color: var(--text2); }
  .machine .detail.ok { color: var(--mint); }
  .actions { display: inline-flex; align-items: center; gap: var(--space-4); flex: none; }
  .actions :global(.icon-danger) { display: grid; place-items: center; width: 26px; height: 26px; padding: 0; border: 0; border-radius: var(--radius-control); background: transparent; color: var(--text2); }
  .actions :global(.icon-danger:hover) { background: var(--smoke); color: var(--coral); }
  .code-row { display: flex; gap: var(--space-6); }
  .code { flex: 1; min-width: 0; font: var(--text-code); }
</style>
