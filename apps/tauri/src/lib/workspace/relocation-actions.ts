// Shared UI actions for moving a session to another project and "Locate folder…" (`AppModel+Relocation.swift`, AG-145).
import { open as openDialog } from "@tauri-apps/plugin-dialog";
import { tr } from "../i18n.svelte";
import { toast } from "../toast.svelte";
import { projectName, workspaceApi, type WorkspaceRun } from "./api";
import { workspace } from "./store.svelte";
import { missingRoot, parentFolder, trimPath } from "./relocation";

/** Moves a local session under another project in the list (keeping its working folder). */
export async function moveSessionToProject(runId: string, project: string): Promise<boolean> {
  try {
    const moved = await workspaceApi.moveSession(runId, project);
    await workspace.refresh();
    return moved;
  } catch (e) {
    toast.error(tr("Kon de sessie niet verplaatsen", "Could not move the session"), e);
    return false;
  }
}

/**
 * Asks where a session's missing folder moved to, then points every idle session and saved
 * project setting under the old root at the chosen folder.
 */
export async function locateFolderForRun(run: WorkspaceRun): Promise<number | null> {
  const old = missingRoot(run);
  if (!old) return null;
  let picked: string | string[] | null;
  try {
    picked = await openDialog({
      directory: true,
      multiple: false,
      defaultPath: parentFolder(old),
      title: tr("Map zoeken…", "Locate folder…"),
    });
  } catch (e) {
    toast.error(tr("Kon de map niet koppelen", "Could not locate the folder"), e);
    return null;
  }
  const chosen = typeof picked === "string" ? trimPath(picked) : "";
  if (!chosen) return null;
  try {
    const moved = await workspaceApi.relinkProject(old, chosen);
    await workspace.refresh();
    const label = projectName(chosen);
    toast.success(
      tr("Sessies gebruiken nu {name}", "Sessions now use {name}", { name: label }),
      moved > 1 ? tr("{n} sessies zijn meeverhuisd", "{n} sessions moved along", { n: moved }) : undefined,
    );
    return moved;
  } catch (e) {
    toast.error(tr("Kon de map niet koppelen", "Could not locate the folder"), e);
    return null;
  }
}
