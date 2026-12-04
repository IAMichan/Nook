<script lang="ts">
  // Soft rotating rainbow halo around the window Nook will attach on Alt-drag (`WindowHalo` on the Mac, SV-71).
  // Lives in its own click-through, non-activating overlay window; only animates while visible and stands still
  // under `prefers-reduced-motion: reduce`.
  import { listen } from "@tauri-apps/api/event";
  import { onMount } from "svelte";

  let active = $state(false);

  onMount(() => {
    document.body.classList.add("bar");
    const un = listen<{ active: boolean }>("window-halo", (e) => {
      active = Boolean(e.payload?.active);
    });
    return () => {
      un.then((f) => f());
    };
  });
</script>

<div class="halo" class:active aria-hidden="true">
  <div class="ring"></div>
</div>

<style>
  .halo {
    position: fixed;
    inset: 0;
    border-radius: var(--radius-panel);
    background: color-mix(in srgb, var(--paper) 6%, transparent);
    pointer-events: none;
    overflow: hidden;
  }

  /* 4px rounded-rect stroke cut out via mask-composite so only the ring border is painted over the faint wash. */
  .ring {
    position: absolute;
    inset: 0;
    border-radius: var(--radius-panel);
    padding: var(--space-4);
    box-sizing: border-box;
    overflow: hidden;
    -webkit-mask: linear-gradient(var(--paper) 0 0) content-box, linear-gradient(var(--paper) 0 0);
    -webkit-mask-composite: xor;
    mask: linear-gradient(var(--paper) 0 0) content-box, linear-gradient(var(--paper) 0 0);
    mask-composite: exclude;
  }

  .ring::before {
    content: "";
    position: absolute;
    left: 50%;
    top: 50%;
    width: 200vmax;
    height: 200vmax;
    transform: translate(-50%, -50%) rotate(0deg);
    background: conic-gradient(
      from 0deg,
      var(--coral),
      var(--amber),
      var(--mint),
      var(--blue),
      var(--violet),
      var(--syntax-tag),
      var(--coral)
    );
  }

  .halo.active .ring::before {
    animation: halo-spin 3s linear infinite;
  }

  @keyframes halo-spin {
    from {
      transform: translate(-50%, -50%) rotate(0deg);
    }
    to {
      transform: translate(-50%, -50%) rotate(360deg);
    }
  }

  @media (prefers-reduced-motion: reduce) {
    .halo.active .ring::before {
      animation: none;
    }
  }
</style>
