import type { Table } from "./catalog";

// Session relocation (AG-145): move a session to another project and "Locate folder…" for a moved folder.
// Mirrors `I18n+SessionTidy.swift` on macOS.
export const table: Table = {
  "Move to project": {
    de: "In Projekt verschieben",
    fr: "Déplacer vers le projet",
    es: "Mover al proyecto",
  },
  "Move to project: {name}": {
    de: "In Projekt verschieben: {name}",
    fr: "Déplacer vers le projet : {name}",
    es: "Mover al proyecto: {name}",
  },
  "Locate folder…": {
    de: "Ordner suchen…",
    fr: "Localiser le dossier…",
    es: "Buscar carpeta…",
  },
  "Sessions now use {name}": {
    de: "Sitzungen verwenden jetzt {name}",
    fr: "Les sessions utilisent maintenant {name}",
    es: "Las sesiones usan ahora {name}",
  },
  "{n} sessions moved along": {
    de: "{n} Sitzungen sind mitgezogen",
    fr: "{n} sessions ont suivi",
    es: "{n} sesiones se movieron también",
  },
  "Could not locate the folder": {
    de: "Der Ordner konnte nicht zugeordnet werden",
    fr: "Impossible de localiser le dossier",
    es: "No se pudo localizar la carpeta",
  },
  "Could not move the session": {
    de: "Die Sitzung konnte nicht verschoben werden",
    fr: "Impossible de déplacer la session",
    es: "No se pudo mover la sesión",
  },
};
