<script lang="ts">
  // The "+" at the start of the composer's line (the iPhone's `InboxAttachButton`): pictures, and a file where the
  // conversation takes one. With both it asks which; with one it opens that picker at once. Each picture is made a JPEG
  // small enough to travel (`CompanionImage`), at most two per message. The caller opens its own file picker (`onfile`).
  import { MAX_IMAGES, shrinkToJpeg } from "../../../lib/images";
  import { tr } from "../../../lib/i18n.svelte";
  import Ico from "../../../components/ui/Ico.svelte";
  import Menu from "../../../components/ui/Menu.svelte";
  let { count, onpick, ontoolarge, photos = true, onfile, fileTaken = false }: {
    count: number;
    onpick: (jpegs: string[]) => void;
    ontoolarge: () => void;
    /** Offers pictures. */
    photos?: boolean;
    /** Offers a file: opens the caller's picker. */
    onfile?: () => void;
    /** A file is already attached (one per message). */
    fileTaken?: boolean;
  } = $props();
  let input = $state<HTMLInputElement | null>(null);
  let menu = $state<DOMRect | null>(null);
  const photosFull = $derived(count >= MAX_IMAGES);
  const disabled = $derived((!photos || photosFull) && (!onfile || fileTaken));

  async function picked() {
    const files = [...(input?.files ?? [])].slice(0, MAX_IMAGES - count);
    if (input) input.value = "";
    const made: string[] = [];
    for (const f of files) {
      const jpeg = await shrinkToJpeg(f);
      if (jpeg) made.push(jpeg);
      else ontoolarge();
    }
    if (made.length) onpick(made);
  }

  function tap(e: MouseEvent) {
    e.stopPropagation();
    if (photos && onfile) menu = (e.currentTarget as HTMLElement).getBoundingClientRect();
    else if (onfile) onfile();
    else input?.click();
  }
</script>

<button class="add press" aria-label={onfile ? tr("Foto of bestand toevoegen", "Add a picture or a file") : tr("Foto toevoegen", "Add a picture")} {disabled} onclick={tap}><span class="disc"><Ico name="plus" size={18} stroke={2.4} /></span></button>
{#if photos}<input bind:this={input} type="file" accept="image/*" multiple hidden onchange={picked} />{/if}
{#if menu}
  <Menu anchor={menu} onclose={() => (menu = null)} sections={[[
    { label: tr("Foto", "Photo"), icon: "image", disabled: photosFull, onselect: () => input?.click() },
    { label: tr("Bestand", "File"), icon: "paperclip", disabled: fileTaken, onselect: () => onfile?.() },
  ]]} />
{/if}

<style>
  /* A 44 px touch target with a 32 px disc, in line with the field's first line. */
  .add { width: 44px; height: 44px; flex: none; padding: 0 !important; background: transparent !important; color: var(--text2) !important; display: inline-flex; align-items: center; justify-content: center; }
  .disc { width: 32px; height: 32px; border-radius: 50%; background: var(--smoke); display: inline-flex; align-items: center; justify-content: center; }
</style>
