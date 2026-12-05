//! German, French, and Spanish for the bridge's pull request tools: CI logs, re-running failed checks and changing a
//! pull request (AG-150, `bridge_pr_actions`).

use super::Row;

pub const ROWS: &[Row] = &[
    ("Pull request CI logs", "CI-Logs des Pull Requests", "Journaux CI de la pull request", "Registros de CI de la pull request"),
    ("Re-run failed checks", "Fehlgeschlagene Checks erneut ausführen", "Relancer les checks échoués", "Volver a ejecutar las comprobaciones fallidas"),
    ("Update pull request", "Pull Request ändern", "Modifier la pull request", "Cambiar la pull request"),
    (
        "{agent} wants to re-run failed checks",
        "{agent} möchte fehlgeschlagene Checks erneut ausführen",
        "{agent} veut relancer les checks échoués",
        "{agent} quiere volver a ejecutar las comprobaciones fallidas",
    ),
    ("{agent} wants to change a pull request", "{agent} möchte einen Pull Request ändern", "{agent} veut modifier une pull request", "{agent} quiere cambiar una pull request"),
];
