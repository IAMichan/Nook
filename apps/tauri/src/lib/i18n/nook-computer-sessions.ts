// German, French, and Spanish translations for using this computer from a Mac without WSL (sessions over the live
// companion connection) and the Windows Firewall check in Settings › Devices › Machines.
import type { Table } from "./catalog";

export const table: Table = {
  "Windows asked for permission and it was not given. Nothing changed.": {
    de: "Windows hat um Erlaubnis gebeten, und sie wurde nicht erteilt. Nichts wurde geändert.",
    fr: "Windows a demandé l’autorisation et elle n’a pas été accordée. Rien n’a changé.",
    es: "Windows pidió permiso y no se concedió. No ha cambiado nada.",
  },
  "Nook on your Mac shows the sessions on this computer and drives them, like your phone does. Pair once with the code below; from then on it connects by itself: straight at home, through the relay on the go.": {
    de: "Nook auf deinem Mac zeigt die Sitzungen auf diesem Computer und steuert sie, wie dein Telefon. Kopple einmal mit dem Code unten; danach verbindet er sich von selbst: zu Hause direkt, unterwegs über das Relay.",
    fr: "Nook sur ton Mac affiche les sessions de cet ordinateur et les pilote, comme ton téléphone. Associe-le une fois avec le code ci-dessous ; ensuite il se connecte tout seul : directement à la maison, via le relais en déplacement.",
    es: "Nook en tu Mac muestra las sesiones de este ordenador y las controla, como tu teléfono. Vincúlalo una vez con el código de abajo; después se conecta solo: directamente en casa y por el relé fuera de casa.",
  },
  "That computer can then no longer see or drive the sessions here. What runs now keeps running.": {
    de: "Dieser Computer kann die Sitzungen hier dann nicht mehr sehen oder steuern. Was jetzt läuft, läuft weiter.",
    fr: "Cet ordinateur ne pourra alors plus voir ni piloter les sessions d’ici. Ce qui tourne maintenant continue.",
    es: "Ese ordenador ya no podrá ver ni controlar las sesiones de aquí. Lo que se está ejecutando sigue en marcha.",
  },
  "Windows Firewall": {
    de: "Windows-Firewall",
    fr: "Pare-feu Windows",
    es: "Firewall de Windows",
  },
  "Nook may receive connections, on every network.": {
    de: "Nook darf Verbindungen empfangen, in jedem Netzwerk.",
    fr: "Nook peut recevoir des connexions, sur tous les réseaux.",
    es: "Nook puede recibir conexiones, en cualquier red.",
  },
  "Windows blocks Nook. Your Mac cannot reach it straight at home, only through the relay.": {
    de: "Windows blockiert Nook. Dein Mac erreicht ihn zu Hause nicht direkt, nur über das Relay.",
    fr: "Windows bloque Nook. Ton Mac ne peut pas le joindre directement à la maison, seulement via le relais.",
    es: "Windows bloquea Nook. Tu Mac no puede llegar directamente en casa, solo por el relé.",
  },
  "Nook may not receive connections yet. Your Mac cannot reach it straight at home, only through the relay.": {
    de: "Nook darf noch keine Verbindungen empfangen. Dein Mac erreicht ihn zu Hause nicht direkt, nur über das Relay.",
    fr: "Nook ne peut pas encore recevoir de connexions. Ton Mac ne peut pas le joindre directement à la maison, seulement via le relais.",
    es: "Nook aún no puede recibir conexiones. Tu Mac no puede llegar directamente en casa, solo por el relé.",
  },
  "SSH from your Mac (optional)": {
    de: "SSH von deinem Mac (optional)",
    fr: "SSH depuis ton Mac (facultatif)",
    es: "SSH desde tu Mac (opcional)",
  },
  "Not needed for sessions. To also use ssh, git or a terminal on this computer from your Mac, set up SSH here and pair again afterwards.": {
    de: "Für Sitzungen nicht nötig. Um von deinem Mac aus auch ssh, git oder ein Terminal auf diesem Computer zu nutzen, richte hier SSH ein und kopple danach erneut.",
    fr: "Pas nécessaire pour les sessions. Pour utiliser aussi ssh, git ou un terminal sur cet ordinateur depuis ton Mac, configure SSH ici puis associe-le à nouveau.",
    es: "No hace falta para las sesiones. Para usar también ssh, git o un terminal en este ordenador desde tu Mac, configura SSH aquí y vuelve a vincularlo después.",
  },
  "SSH in {distro}": {
    de: "SSH in {distro}",
    fr: "SSH dans {distro}",
    es: "SSH en {distro}",
  },
  "SSH on this computer": {
    de: "SSH auf diesem Computer",
    fr: "SSH sur cet ordinateur",
    es: "SSH en este ordenador",
  },
};
