//! Translations for `nook.json` script trust and approval messages on the Rust side (AG-149).

use super::Row;

pub const ROWS: &[Row] = &[
    (
        "A command from nook.json waits for your approval",
        "Ein Befehl aus nook.json wartet auf deine Zustimmung",
        "Une commande de nook.json attend votre accord",
        "Un comando de nook.json espera tu aprobación",
    ),
    (
        "Setup script skipped: {name}",
        "Setup-Skript übersprungen: {name}",
        "Script de configuration ignoré : {name}",
        "Script de configuración omitido: {name}",
    ),
    ("No folder was given.", "Kein Ordner angegeben.", "Aucun dossier indiqué.", "No se indicó ninguna carpeta."),
    (
        "nook.json is not a valid JSON object.",
        "nook.json ist kein gültiges JSON-Objekt.",
        "nook.json n'est pas un objet JSON valide.",
        "nook.json no es un objeto JSON válido.",
    ),
    (
        "Couldn't save the script.",
        "Das Skript konnte nicht gespeichert werden.",
        "Impossible d'enregistrer le script.",
        "No se pudo guardar el script.",
    ),
];
