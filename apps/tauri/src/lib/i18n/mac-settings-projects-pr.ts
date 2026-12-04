// Settings › Projects & pull requests (UI-29): per-project worktree cleanup, browser sign-ins, and watched organizations.
import type { Table } from "./catalog";

export const table: Table = {
  "Worktree cleanup": {
    de: "Worktree-Bereinigung",
    fr: "Nettoyage des worktrees",
    es: "Limpieza de worktrees",
  },
  "Browser sign-ins": {
    de: "Browser-Anmeldungen",
    fr: "Connexions du navigateur",
    es: "Inicios de sesión del navegador",
  },
  "Whether the browsers of this project stay signed in after Nook quits, in storage of their own. Its agents can use these sign-ins. Choosing anything but Keep deletes them. Applies to browsers opened from now on.": {
    de: "Ob die Browser dieses Projekts nach dem Beenden von Nook angemeldet bleiben, in eigenem Speicher. Die Agenten des Projekts können diese Anmeldungen nutzen. Alles außer Behalten löscht sie. Gilt für ab jetzt geöffnete Browser.",
    fr: "Si les navigateurs de ce projet restent connectés après la fermeture de Nook, dans un stockage dédié. Les agents du projet peuvent utiliser ces connexions. Tout choix autre que Conserver les supprime. S’applique aux navigateurs ouverts à partir de maintenant.",
    es: "Si los navegadores de este proyecto siguen con la sesión iniciada al cerrar Nook, en un almacenamiento propio. Los agentes del proyecto pueden usar estas sesiones. Cualquier opción salvo Conservar las elimina. Se aplica a los navegadores que abras a partir de ahora.",
  },
  Keep: {
    de: "Behalten",
    fr: "Conserver",
    es: "Conservar",
  },
  "Show my organizations": {
    de: "Meine Organisationen anzeigen",
    fr: "Afficher mes organisations",
    es: "Mostrar mis organizaciones",
  },
  "Open pull requests in every organization your GitHub account belongs to, without typing them here.": {
    de: "Offene Pull Requests in jeder Organisation, zu der dein GitHub-Konto gehört, ohne sie hier einzutippen.",
    fr: "Les pull requests ouvertes de chaque organisation dont votre compte GitHub est membre, sans les saisir ici.",
    es: "Las pull requests abiertas de cada organización a la que pertenece tu cuenta de GitHub, sin escribirlas aquí.",
  },
};
