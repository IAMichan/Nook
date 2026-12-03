//! Inline video playback errors in chat cards (CH-56).

use super::Row;

pub const ROWS: &[Row] = &[
    (
        "Nook only plays files it fetched itself.",
        "Nook spielt nur Dateien ab, die es selbst abgerufen hat.",
        "Nook ne lit que les fichiers qu’il a lui-même récupérés.",
        "Nook solo reproduce archivos que descargó por sí mismo.",
    ),
    (
        "The file could not be read.",
        "Die Datei konnte nicht gelesen werden.",
        "Le fichier n’a pas pu être lu.",
        "No se pudo leer el archivo.",
    ),
    (
        "This video cannot be played here; open it in your player.",
        "Dieses Video kann hier nicht abgespielt werden; öffne es in deinem Player.",
        "Cette vidéo ne peut pas être lue ici ; ouvrez-la dans votre lecteur.",
        "Este vídeo no se puede reproducir aquí; ábrelo en tu reproductor.",
    ),
    (
        "This video is too large to play here.",
        "Dieses Video ist zu groß, um es hier abzuspielen.",
        "Cette vidéo est trop volumineuse pour être lue ici.",
        "Este vídeo es demasiado grande para reproducirlo aquí.",
    ),
];
