// German, French, and Spanish translations for AG-149 (`ProjectScriptTrust`, `ProjectScriptApprovals`,
// `ProjectScriptApprovalStrip`, `ProjectScriptTrustSection`, and adding project scripts).
// Wording matches apps/macos/Core/I18n+ScriptTrust.swift.
import type { Table } from "./catalog";

export const table: Table = {
  "{project} wants to run a setup command": {
    de: "{project} möchte einen Setup-Befehl ausführen",
    fr: "{project} veut exécuter une commande de configuration",
    es: "{project} quiere ejecutar un comando de configuración",
  },
  "{project} wants to run {count} setup commands": {
    de: "{project} möchte {count} Setup-Befehle ausführen",
    fr: "{project} veut exécuter {count} commandes de configuration",
    es: "{project} quiere ejecutar {count} comandos de configuración",
  },
  "{project} wants to run a cleanup command": {
    de: "{project} möchte einen Aufräumbefehl ausführen",
    fr: "{project} veut exécuter une commande de nettoyage",
    es: "{project} quiere ejecutar un comando de limpieza",
  },
  "{project} wants to run {count} cleanup commands": {
    de: "{project} möchte {count} Aufräumbefehle ausführen",
    fr: "{project} veut exécuter {count} commandes de nettoyage",
    es: "{project} quiere ejecutar {count} comandos de limpieza",
  },
  "From the project's nook.json. Run only commands you trust.": {
    de: "Aus der nook.json des Projekts. Führe nur Befehle aus, denen du vertraust.",
    fr: "Depuis le nook.json du projet. N'exécutez que des commandes de confiance.",
    es: "Del nook.json del proyecto. Ejecuta solo comandos en los que confíes.",
  },
  "Always allow for this project": {
    de: "Für dieses Projekt immer erlauben",
    fr: "Toujours autoriser pour ce projet",
    es: "Permitir siempre en este proyecto",
  },
  "Allowed nook.json commands": {
    de: "Erlaubte nook.json-Befehle",
    fr: "Commandes nook.json autorisées",
    es: "Comandos de nook.json permitidos",
  },
  "Commands from this project's nook.json that run by themselves (setup of a new worktree, cleanup after settling). Any other command, or one that changed, asks first. Commands you add yourself are allowed.": {
    de: "Befehle aus der nook.json dieses Projekts, die von selbst laufen (Setup eines neuen Worktrees, Aufräumen nach dem Abschließen). Jeder andere Befehl, oder einer, der sich geändert hat, fragt zuerst. Befehle, die du selbst hinzufügst, sind erlaubt.",
    fr: "Commandes du nook.json de ce projet qui s'exécutent d'elles-mêmes (configuration d'un nouveau worktree, nettoyage après clôture). Toute autre commande, ou une commande modifiée, demande d'abord. Les commandes que vous ajoutez vous-même sont autorisées.",
    es: "Comandos del nook.json de este proyecto que se ejecutan solos (configuración de un nuevo worktree, limpieza al cerrar). Cualquier otro comando, o uno que haya cambiado, pregunta primero. Los comandos que añades tú mismo están permitidos.",
  },
  "No commands allowed yet": {
    de: "Noch keine Befehle erlaubt",
    fr: "Aucune commande autorisée pour l'instant",
    es: "Aún no hay comandos permitidos",
  },
  "Allowed {date}": {
    de: "Erlaubt {date}",
    fr: "Autorisée {date}",
    es: "Permitido {date}",
  },
  "Revoke": {
    de: "Widerrufen",
    fr: "Révoquer",
    es: "Revocar",
  },
  "Revoke all": {
    de: "Alle widerrufen",
    fr: "Tout révoquer",
    es: "Revocar todo",
  },
  "All allowed commands": {
    de: "Alle erlaubten Befehle",
    fr: "Toutes les commandes autorisées",
    es: "Todos los comandos permitidos",
  },
  "Add script…": {
    de: "Skript hinzufügen…",
    fr: "Ajouter un script…",
    es: "Añadir script…",
  },
  "Add project script": {
    de: "Projektskript hinzufügen",
    fr: "Ajouter un script de projet",
    es: "Añadir script del proyecto",
  },
  "Run on new worktree": {
    de: "Bei neuem Worktree ausführen",
    fr: "Exécuter sur un nouveau worktree",
    es: "Ejecutar en un nuevo worktree",
  },
  "Run when settled": {
    de: "Beim Abschließen ausführen",
    fr: "Exécuter à la clôture",
    es: "Ejecutar al cerrar",
  },
  "Save script": {
    de: "Skript speichern",
    fr: "Enregistrer le script",
    es: "Guardar script",
  },
};
