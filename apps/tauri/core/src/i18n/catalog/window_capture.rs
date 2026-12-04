//! German, French, and Spanish translations for front-window capture (`SV-70`).

use super::Row;

pub const ROWS: &[Row] = &[
    ("Capture the front window", "Vorderstes Fenster aufnehmen", "Capturer la fenêtre au premier plan", "Capturar la ventana del frente"),
    (
        "There is no window in front to capture.",
        "Es ist kein Fenster vorne, das aufgenommen werden kann.",
        "Aucune fenêtre au premier plan à capturer.",
        "No hay ninguna ventana al frente para capturar.",
    ),
    ("Could not capture {app}.", "{app} konnte nicht aufgenommen werden.", "Impossible de capturer {app}.", "No se pudo capturar {app}."),
];
