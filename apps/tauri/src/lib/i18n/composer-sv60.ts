// German, French, and Spanish translations for composer autocomplete settings (SV-60).
// Wording matches apps/macos/Core/I18n+Autocomplete.swift.
import type { Table } from "./catalog";

export const table: Table = {
  "While you write to an agent, to Nook or in a chat, the rest of the sentence shows as gray text after the caret. This works on its own: also with autocomplete off in other apps. The agent's last answer or the chat's last message goes along, so the suggestion fits the conversation.": {
    de: "Während du einem Agenten, Nook oder in einem Chat schreibst, steht der Rest des Satzes als graue Schrift hinter dem Cursor. Das funktioniert für sich: auch wenn die Vervollständigung in anderen Apps aus ist. Die letzte Antwort des Agenten oder die letzte Nachricht im Chat geht mit, damit der Vorschlag zum Gespräch passt.",
    fr: "Pendant que tu écris à un agent, à Nook ou dans une discussion, la suite de la phrase apparaît en gris après le curseur. Cela fonctionne à part : même avec la saisie prédictive désactivée dans les autres apps. La dernière réponse de l'agent ou le dernier message de la discussion est pris en compte, pour que la suggestion colle à la conversation.",
    es: "Mientras escribes a un agente, a Nook o en un chat, el resto de la frase aparece en gris tras el cursor. Funciona por su cuenta: también con el autocompletado apagado en otras apps. La última respuesta del agente o el último mensaje del chat se tiene en cuenta, para que la sugerencia encaje con la conversación.",
  },
  "Suggest how your message goes on": {
    de: "Vorschlagen, wie deine Nachricht weitergeht",
    fr: "Suggérer la suite de ton message",
    es: "Sugerir cómo sigue tu mensaje",
  },
  "Tab takes the next word, Shift+Tab the whole suggestion, Escape sends it away. Typing what it says keeps the rest.": {
    de: "Tab übernimmt das nächste Wort, Umschalt+Tab den ganzen Vorschlag, Escape schickt ihn weg. Wer weitertippt, was dasteht, behält den Rest.",
    fr: "Tab prend le mot suivant, Maj+Tab toute la suggestion, Échap la fait disparaître. Taper ce qui est proposé garde le reste.",
    es: "Tab toma la siguiente palabra, Mayús+Tab toda la sugerencia, Escape la descarta. Escribir lo que dice conserva el resto.",
  },
  "Model for composers": {
    de: "Modell für Eingabefelder",
    fr: "Modèle pour les champs de saisie",
    es: "Modelo para los campos de mensaje",
  },
  "Same as autocomplete ({model})": {
    de: "Wie die Vervollständigung ({model})",
    fr: "Comme la saisie prédictive ({model})",
    es: "Igual que el autocompletado ({model})",
  },
  "The brain from Settings › Brain ({brain})": {
    de: "Das Gehirn aus Einstellungen › Gehirn ({brain})",
    fr: "Le cerveau de Réglages › Cerveau ({brain})",
    es: "El cerebro de Ajustes › Cerebro ({brain})",
  },
  "On this computer": {
    de: "Auf diesem Computer",
    fr: "Sur cet ordinateur",
    es: "En este ordenador",
  },
  "no key yet": {
    de: "noch kein Schlüssel",
    fr: "pas encore de clé",
    es: "aún sin clave",
  },
  "on this computer": {
    de: "auf diesem Computer",
    fr: "sur cet ordinateur",
    es: "en este ordenador",
  },
  "{provider} needs an API key. Add it under Settings › Brain or Sessions › Text generation.": {
    de: "{provider} braucht einen API-Schlüssel. Füge ihn unter Einstellungen › Gehirn oder Sitzungen › Texterstellung hinzu.",
    fr: "{provider} a besoin d'une clé d'API. Ajoute-la dans Réglages › Cerveau ou Sessions › Génération de texte.",
    es: "{provider} necesita una clave de API. Añádela en Ajustes › Cerebro o Sesiones › Generación de texto.",
  },
  "What you type in a composer or chat and the last answer of the agent or chat go to {provider} for each suggestion, once you pause typing.": {
    de: "Was du in einem Eingabefeld oder Chat tippst und die letzte Antwort des Agenten oder Chats gehen bei jedem Vorschlag an {provider}, sobald du kurz innehältst.",
    fr: "Ce que tu tapes dans un champ de saisie ou une discussion et la dernière réponse de l'agent ou de la discussion sont envoyés à {provider} pour chaque suggestion, dès que tu fais une pause.",
    es: "Lo que escribes en un campo de mensaje o un chat y la última respuesta del agente o del chat van a {provider} con cada sugerencia, en cuanto haces una pausa.",
  },
  "No local model on this computer yet. Install one in Ollama or LM Studio (under Settings › Brain), or choose a model API.": {
    de: "Noch kein lokales Modell auf diesem Computer. Installiere eines in Ollama oder LM Studio (unter Einstellungen › Gehirn) oder wähle eine Modell-API.",
    fr: "Aucun modèle local sur cet ordinateur pour l'instant. Installes-en un dans Ollama ou LM Studio (dans Réglages › Cerveau), ou choisis une API de modèle.",
    es: "Aún no hay ningún modelo local en este ordenador. Instala uno en Ollama o LM Studio (en Ajustes › Cerebro) o elige una API de modelo.",
  },
  "the brain": {
    de: "das Gehirn",
    fr: "le cerveau",
    es: "el cerebro",
  },
  "Model API": {
    de: "Modell-API",
    fr: "API de modèle",
    es: "API de modelo",
  },
  "Model name": {
    de: "Modellname",
    fr: "Nom du modèle",
    es: "Nombre del modelo",
  },
  "Loaded model": {
    de: "Geladenes Modell",
    fr: "Modèle chargé",
    es: "Modelo cargado",
  },
};
