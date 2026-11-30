// This computer as a machine for the Mac's sessions, through Nook: Settings › Devices › Machines (`ThisMachine.svelte`).
import type { Table } from "./catalog";

export const table: Table = {
  "WSL with Ubuntu is not on this PC yet. Set up installs it.": {
    de: "WSL mit Ubuntu ist noch nicht auf diesem PC. Einrichten installiert es.",
    fr: "WSL avec Ubuntu n'est pas encore sur ce PC. Configurer l'installe.",
    es: "WSL con Ubuntu aún no está en este PC. Configurar lo instala.",
  },
  "Open {distro} once and make your Linux user.": {
    de: "Öffne {distro} einmal und lege deinen Linux-Benutzer an.",
    fr: "Ouvre {distro} une fois et crée ton utilisateur Linux.",
    es: "Abre {distro} una vez y crea tu usuario de Linux.",
  },
  "Set up puts the SSH server in WSL.": {
    de: "Einrichten installiert den SSH-Server in WSL.",
    fr: "Configurer installe le serveur SSH dans WSL.",
    es: "Configurar instala el servidor SSH en WSL.",
  },
  "Install and start an SSH server first, for instance: sudo apt install openssh-server": {
    de: "Installiere und starte zuerst einen SSH-Server, zum Beispiel: sudo apt install openssh-server",
    fr: "Installe et démarre d'abord un serveur SSH, par exemple : sudo apt install openssh-server",
    es: "Instala e inicia primero un servidor SSH, por ejemplo: sudo apt install openssh-server",
  },
  "Installing WSL with Ubuntu. Follow the window, restart when Windows asks, open Ubuntu once to make your Linux user, then choose Set up again.": {
    de: "WSL mit Ubuntu wird installiert. Folge dem Fenster, starte neu, wenn Windows fragt, öffne Ubuntu einmal, um deinen Linux-Benutzer anzulegen, und wähle dann erneut Einrichten.",
    fr: "Installation de WSL avec Ubuntu. Suis la fenêtre, redémarre quand Windows le demande, ouvre Ubuntu une fois pour créer ton utilisateur Linux, puis choisis à nouveau Configurer.",
    es: "Instalando WSL con Ubuntu. Sigue la ventana, reinicia cuando Windows lo pida, abre Ubuntu una vez para crear tu usuario de Linux y luego elige Configurar otra vez.",
  },
  "Windows did not start the WSL installation.": {
    de: "Windows hat die WSL-Installation nicht gestartet.",
    fr: "Windows n'a pas lancé l'installation de WSL.",
    es: "Windows no inició la instalación de WSL.",
  },
  "Use this computer from your Mac": {
    de: "Diesen Computer vom Mac aus nutzen",
    fr: "Utiliser cet ordinateur depuis ton Mac",
    es: "Usar este ordenador desde tu Mac",
  },
  "Nook on your Mac can run sessions on this computer, without Tailscale, an open port or an ssh config. Everything goes encrypted through Nook: straight at home, and through the relay on the go.": {
    de: "Nook auf deinem Mac kann Sitzungen auf diesem Computer ausführen, ohne Tailscale, offenen Port oder SSH-Konfiguration. Alles läuft verschlüsselt über Nook: zu Hause direkt, unterwegs über das Relay.",
    fr: "Nook sur ton Mac peut lancer des sessions sur cet ordinateur, sans Tailscale, sans port ouvert ni configuration ssh. Tout passe chiffré par Nook : en direct à la maison, et par le relais en déplacement.",
    es: "Nook en tu Mac puede ejecutar sesiones en este ordenador, sin Tailscale, sin puerto abierto ni configuración ssh. Todo va cifrado a través de Nook: directo en casa y por el relay fuera de casa.",
  },
  "Sessions run in {distro}": {
    de: "Sitzungen laufen in {distro}",
    fr: "Les sessions tournent dans {distro}",
    es: "Las sesiones se ejecutan en {distro}",
  },
  "Sessions run on this computer": {
    de: "Sitzungen laufen auf diesem Computer",
    fr: "Les sessions tournent sur cet ordinateur",
    es: "Las sesiones se ejecutan en este ordenador",
  },
  "Setting up… this can take a few minutes.": {
    de: "Wird eingerichtet… das kann ein paar Minuten dauern.",
    fr: "Configuration… cela peut prendre quelques minutes.",
    es: "Configurando… puede tardar unos minutos.",
  },
  "Ready. Your Mac logs in as {user}.": {
    de: "Bereit. Dein Mac meldet sich als {user} an.",
    fr: "Prêt. Ton Mac se connecte en tant que {user}.",
    es: "Listo. Tu Mac inicia sesión como {user}.",
  },
  "Agents: {agents}.": {
    de: "Agents: {agents}.",
    fr: "Agents : {agents}.",
    es: "Agentes: {agents}.",
  },
  "No agent is on this machine yet. Install one in {place}, for instance Claude Code: curl -fsSL https://claude.ai/install.sh | bash, and start it there once to sign in.": {
    de: "Auf diesem Rechner ist noch kein Agent. Installiere einen in {place}, zum Beispiel Claude Code: curl -fsSL https://claude.ai/install.sh | bash, und starte ihn dort einmal, um dich anzumelden.",
    fr: "Aucun agent n'est encore sur cette machine. Installes-en un dans {place}, par exemple Claude Code : curl -fsSL https://claude.ai/install.sh | bash, et lance-le une fois là-bas pour te connecter.",
    es: "Todavía no hay ningún agente en esta máquina. Instala uno en {place}, por ejemplo Claude Code: curl -fsSL https://claude.ai/install.sh | bash, y ábrelo allí una vez para iniciar sesión.",
  },
  "a terminal": {
    de: "einem Terminal",
    fr: "un terminal",
    es: "una terminal",
  },
  "Last connected {when}": {
    de: "Zuletzt verbunden {when}",
    fr: "Dernière connexion {when}",
    es: "Última conexión {when}",
  },
  "Unpair “{name}”?": {
    de: "„{name}“ entkoppeln?",
    fr: "Dissocier « {name} » ?",
    es: "¿Desvincular «{name}»?",
  },
  "That computer can then no longer start sessions here. What runs now stops.": {
    de: "Dieser Computer kann hier dann keine Sitzungen mehr starten. Was jetzt läuft, stoppt.",
    fr: "Cet ordinateur ne pourra alors plus lancer de sessions ici. Ce qui tourne maintenant s'arrête.",
    es: "Ese ordenador ya no podrá iniciar sesiones aquí. Lo que se está ejecutando ahora se detiene.",
  },
  "Paste this code into Nook on your Mac: Settings › Machines › Add a Nook computer. It works for five minutes, once.": {
    de: "Füge diesen Code in Nook auf deinem Mac ein: Einstellungen › Rechner › Nook-Computer hinzufügen. Er gilt fünf Minuten und einmal.",
    fr: "Colle ce code dans Nook sur ton Mac : Réglages › Machines › Ajouter un ordinateur Nook. Il fonctionne cinq minutes, une seule fois.",
    es: "Pega este código en Nook en tu Mac: Ajustes › Máquinas › Añadir un ordenador Nook. Funciona cinco minutos, una sola vez.",
  },
  "Copy the code": {
    de: "Code kopieren",
    fr: "Copier le code",
    es: "Copiar el código",
  },
  "Pair a Mac": {
    de: "Einen Mac koppeln",
    fr: "Associer un Mac",
    es: "Vincular un Mac",
  },
  "Show code": {
    de: "Code zeigen",
    fr: "Afficher le code",
    es: "Mostrar el código",
  },
  "On the go it works once Settings › Companion › Reach this computer away from home is on and connected. At home it goes straight.": {
    de: "Unterwegs klappt es, sobald Einstellungen › Companion › Diesen Computer unterwegs erreichen an und verbunden ist. Zu Hause geht es direkt.",
    fr: "En déplacement, ça marche dès que Réglages › Companion › Joindre cet ordinateur hors de chez toi est activé et connecté. À la maison, ça passe en direct.",
    es: "Fuera de casa funciona en cuanto Ajustes › Companion › Llegar a este ordenador fuera de casa está activado y conectado. En casa va directo.",
  },
};
