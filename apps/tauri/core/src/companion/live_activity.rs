//! Live Activities for the companion (`packages/protocol/Sources/CompanionLiveActivity.swift`): one activity per
//! session that works on this computer, on the iPhone's Lock Screen and in the Dynamic Island.
//!
//! - The phone hands the computer two kinds of tokens ([`LiveActivityRegistration`]): its push-to-start token, and the
//!   update token of every activity that exists on it.
//! - The computer decides what each phone should see ([`LiveActivityPlanner`]) and sends `liveactivity` pushes with the
//!   user's own APNs key ([`payload`]): start when a session begins to work, update when its phase changes, end when it
//!   is done or failed. A finished result stays up for 15 minutes; a stale date makes a dead computer show "out of date"
//!   instead of a spinner that never stops.

use std::collections::{HashMap, HashSet};

use chrono::{DateTime, Duration, Utc};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

use super::models::{is_control, SessionDigest};

/// What a session is doing, as the activity shows it.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum LiveActivityPhase {
    Working,
    Waiting,
    Done,
    Failed,
}

impl LiveActivityPhase {
    /// Done and failed end the activity.
    pub fn is_finished(self) -> bool {
        matches!(self, Self::Done | Self::Failed)
    }

    /// From `SessionDigest::attention` (`AgentAttention` raw values) and whether something waits on you.
    pub fn from_attention(attention: &str, waiting: bool) -> Self {
        if waiting {
            return Self::Waiting;
        }
        match attention {
            "working" => Self::Working,
            "approval" | "input" => Self::Waiting,
            "failed" | "limited" => Self::Failed,
            _ => Self::Done,
        }
    }
}

/// The fixed part of an activity (ActivityKit's attributes). The iPhone widget extension names this
/// `NookActivityAttributes`, which a push-to-start carries in `attributes-type`, so the name and fields must stay exact.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct NookActivityAttributes {
    /// `SessionDigest::id`.
    pub session: String,
    /// The session's folder; empty when titles are kept out of pushes.
    pub project: String,
    /// "Claude Code", "Codex".
    pub agent: String,
    /// The title when the activity started; the content's title wins when it has one.
    pub title: String,
}

/// What changes (ActivityKit's content state). Plain numbers and strings only: the JSON must decode as-is on iOS.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct LiveActivityContent {
    pub phase: LiveActivityPhase,
    /// Empty when titles are kept out of pushes.
    pub title: String,
    pub model: String,
    /// When this phase began, in seconds since 1970 (a timer counts from it while working).
    pub since: f64,
}

/// A session as the planner sees it, already cut to what may travel through Apple.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LiveActivitySnapshot {
    pub session: String,
    pub project: String,
    pub title: String,
    pub agent: String,
    pub model: String,
    pub phase: LiveActivityPhase,
}

impl LiveActivitySnapshot {
    /// The session as a Live Activity shows it. `include_title` false keeps the title and folder out (they travel
    /// through Apple when the computer pushes), as `PushSettings::include_title` does for notifications.
    pub fn from_digest(digest: &SessionDigest, include_title: bool) -> Self {
        Self {
            session: digest.id.clone(),
            project: if include_title { digest.folder.clone() } else { String::new() },
            title: if include_title { digest.title.clone() } else { String::new() },
            agent: digest.agent.clone(),
            model: digest.model.clone().unwrap_or_default(),
            phase: LiveActivityPhase::from_attention(&digest.attention, !digest.items.is_empty()),
        }
    }

    pub fn attributes(&self) -> NookActivityAttributes {
        NookActivityAttributes {
            session: self.session.clone(),
            project: self.project.clone(),
            agent: self.agent.clone(),
            title: self.title.clone(),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LiveActivityEvent {
    Start,
    Update,
    End,
}

impl LiveActivityEvent {
    pub fn raw(self) -> &'static str {
        match self {
            Self::Start => "start",
            Self::Update => "update",
            Self::End => "end",
        }
    }
}

/// One push to one phone.
#[derive(Debug, Clone, PartialEq)]
pub struct LiveActivityAction {
    pub event: LiveActivityEvent,
    pub session: String,
    /// For `Start` only: a push-to-start creates the activity with these.
    pub attributes: Option<NookActivityAttributes>,
    pub content: LiveActivityContent,
    pub stale_date: Option<DateTime<Utc>>,
    /// For `End`: how long the final state stays on the Lock Screen.
    pub dismissal_date: Option<DateTime<Utc>>,
    /// Priority 10 (a phase change); otherwise 5, which iOS does not count against the activity's budget the same way.
    pub urgent: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum LiveActivityRegistrationKind {
    /// The push-to-start token (iOS 17.2+): the computer may start an activity for a session that begins to work.
    PushToStart,
    /// The update token of the activity for `session`.
    Activity,
    /// The activity for `session` ended or was dismissed on the phone: its token is no use any more.
    Ended,
    /// The switch in the app was turned off: forget every token and send nothing.
    Off,
}

fn default_production() -> bool {
    true
}

/// What the phone tells the computer about Live Activities (`CompanionOp::LiveActivity`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LiveActivityRegistration {
    pub kind: LiveActivityRegistrationKind,
    /// Hex, for `PushToStart` and `Activity`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub token: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub session: Option<String>,
    /// The APNs environment of the token: a development build has sandbox tokens.
    #[serde(default = "default_production")]
    pub production: bool,
}

impl LiveActivityRegistration {
    pub fn ended(session: impl Into<String>) -> Self {
        Self { kind: LiveActivityRegistrationKind::Ended, token: None, session: Some(session.into()), production: true }
    }

    pub fn off() -> Self {
        Self { kind: LiveActivityRegistrationKind::Off, token: None, session: None, production: true }
    }

    /// Whether the computer may store what this says. A token goes into a URL on Apple's host: hex only.
    pub fn is_valid(&self) -> bool {
        match self.kind {
            LiveActivityRegistrationKind::PushToStart => self.token.as_deref().is_some_and(Self::valid_token),
            LiveActivityRegistrationKind::Activity => {
                self.token.as_deref().is_some_and(Self::valid_token) && self.session.as_deref().is_some_and(Self::valid_session)
            }
            LiveActivityRegistrationKind::Ended => self.session.as_deref().is_some_and(Self::valid_session),
            LiveActivityRegistrationKind::Off => true,
        }
    }

    /// Activity tokens are longer than device tokens; any even-length hex within reason.
    pub fn valid_token(text: &str) -> bool {
        text.len() >= 32 && text.len() <= 512 && text.len().is_multiple_of(2) && text.bytes().all(|b| b.is_ascii_hexdigit())
    }

    pub fn valid_session(text: &str) -> bool {
        !text.is_empty() && text.chars().count() <= 200 && !text.chars().any(is_control)
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct TrackedActivity {
    pub attributes: NookActivityAttributes,
    /// What the phone was last told; `None` for an activity the phone started itself and we have not updated yet.
    pub sent: Option<LiveActivityContent>,
    pub sent_at: Option<DateTime<Utc>>,
    /// What it should show now.
    pub desired: LiveActivityContent,
}

/// Decides, per phone, which `liveactivity` pushes to send for the sessions as they are now. Called on every change and
/// on a timer; it sends nothing when nothing needs telling, so calling it often is fine.
#[derive(Debug, Default)]
pub struct LiveActivityPlanner {
    tracked: HashMap<String, TrackedActivity>,
    ended: HashMap<String, DateTime<Utc>>,
}

impl LiveActivityPlanner {
    /// A done or failed session stays on the Lock Screen this long (seconds).
    pub const FINISHED_VISIBLE_SECS: i64 = 15 * 60;
    /// Past this without a word from the computer the activity shows as out of date (seconds).
    pub const STALE_AFTER_SECS: i64 = 10 * 60;
    /// A working session is refreshed this often (priority 5), which moves its stale date on (seconds).
    pub const HEARTBEAT_SECS: i64 = 4 * 60;
    /// A new title or model waits this long after the last push; a phase change waits `MIN_PHASE_INTERVAL_SECS`.
    pub const MIN_UPDATE_INTERVAL_SECS: i64 = 30;
    pub const MIN_PHASE_INTERVAL_SECS: i64 = 5;
    /// After a session's activity ended (or a start failed), no new one for it within this (seconds).
    pub const START_COOLDOWN_SECS: i64 = 60;
    /// iOS allows a handful of activities per app; Nook keeps to this many at once.
    pub const MAX_ACTIVITIES: usize = 5;

    pub fn tracked(&self) -> &HashMap<String, TrackedActivity> {
        &self.tracked
    }

    /// `can_start`: the phone gave a push-to-start token. `tokens`: sessions whose activity the phone gave an update
    /// token for.
    pub fn plan(
        &mut self,
        snapshots: &[LiveActivitySnapshot],
        can_start: bool,
        tokens: &HashSet<String>,
        now: DateTime<Utc>,
    ) -> Vec<LiveActivityAction> {
        let cooldown = Duration::seconds(Self::START_COOLDOWN_SECS);
        self.ended.retain(|_, at| now - *at < cooldown);

        let mut actions = Vec::new();
        let mut current: HashMap<&str, &LiveActivitySnapshot> = HashMap::new();
        for snapshot in snapshots {
            current.entry(snapshot.session.as_str()).or_insert(snapshot);
        }

        // Finished, or gone from the computer's list (archived, removed): the activity ends.
        let mut ids: Vec<String> = self.tracked.keys().cloned().collect();
        ids.sort();
        for id in ids {
            let snapshot = current.get(id.as_str()).copied();
            if !snapshot.is_none_or(|s| s.phase.is_finished()) {
                continue;
            }
            let Some(entry) = self.tracked.remove(&id) else { continue };
            let content = match snapshot {
                Some(s) => Self::content(s, now),
                None => entry.desired,
            };
            self.ended.insert(id.clone(), now);
            if !tokens.contains(&id) {
                continue;
            }
            let dismissal = if snapshot.is_none() { now } else { now + Duration::seconds(Self::FINISHED_VISIBLE_SECS) };
            actions.push(LiveActivityAction {
                event: LiveActivityEvent::End,
                session: id,
                attributes: None,
                content,
                stale_date: None,
                dismissal_date: Some(dismissal),
                urgent: snapshot.is_some(),
            });
        }

        for snapshot in snapshots {
            if snapshot.phase.is_finished() {
                continue;
            }
            // Only the first snapshot for a session id, matching Swift's `current[snapshot.session] == snapshot`.
            if current.get(snapshot.session.as_str()).copied() != Some(snapshot) {
                continue;
            }
            let id = &snapshot.session;
            if let Some(entry) = self.tracked.get_mut(id) {
                let since = if entry.desired.phase == snapshot.phase { entry.desired.since } else { timestamp_f64(now) };
                entry.desired = Self::content_since(snapshot, since);
                if tokens.contains(id) {
                    if let Some(update) = Self::update(entry, now) {
                        actions.push(update);
                    }
                }
            } else if tokens.contains(id) {
                // The phone started this one itself (the app was open): take it over.
                let mut entry =
                    TrackedActivity { attributes: snapshot.attributes(), sent: None, sent_at: None, desired: Self::content(snapshot, now) };
                if let Some(update) = Self::update(&mut entry, now) {
                    actions.push(update);
                }
                self.tracked.insert(id.clone(), entry);
            } else if can_start && self.tracked.len() < Self::MAX_ACTIVITIES && !self.ended.contains_key(id) {
                let content = Self::content(snapshot, now);
                let attributes = snapshot.attributes();
                self.tracked.insert(
                    id.clone(),
                    TrackedActivity {
                        attributes: attributes.clone(),
                        sent: Some(content.clone()),
                        sent_at: Some(now),
                        desired: content.clone(),
                    },
                );
                actions.push(LiveActivityAction {
                    event: LiveActivityEvent::Start,
                    session: id.clone(),
                    attributes: Some(attributes),
                    content,
                    stale_date: Some(now + Duration::seconds(Self::STALE_AFTER_SECS)),
                    dismissal_date: None,
                    urgent: true,
                });
            }
        }
        actions
    }

    /// A push for this session failed for good (a start that did not arrive, a dead token): stop following it for a while.
    pub fn forget(&mut self, session: &str, now: DateTime<Utc>) {
        self.tracked.remove(session);
        self.ended.insert(session.to_string(), now);
    }

    fn update(entry: &mut TrackedActivity, now: DateTime<Utc>) -> Option<LiveActivityAction> {
        let age = entry.sent_at.map(|t| (now - t).num_milliseconds() as f64 / 1000.0).unwrap_or(f64::INFINITY);
        let phase_changed = entry.sent.as_ref().map(|s| s.phase) != Some(entry.desired.phase);
        let changed = entry.sent.as_ref() != Some(&entry.desired);
        let due = (phase_changed && age >= Self::MIN_PHASE_INTERVAL_SECS as f64)
            || (changed && age >= Self::MIN_UPDATE_INTERVAL_SECS as f64)
            || age >= Self::HEARTBEAT_SECS as f64;
        if !due {
            return None;
        }
        entry.sent = Some(entry.desired.clone());
        entry.sent_at = Some(now);
        Some(LiveActivityAction {
            event: LiveActivityEvent::Update,
            session: entry.attributes.session.clone(),
            attributes: None,
            content: entry.desired.clone(),
            stale_date: Some(now + Duration::seconds(Self::STALE_AFTER_SECS)),
            dismissal_date: None,
            urgent: phase_changed,
        })
    }

    pub fn content(snapshot: &LiveActivitySnapshot, since: DateTime<Utc>) -> LiveActivityContent {
        Self::content_since(snapshot, timestamp_f64(since))
    }

    fn content_since(snapshot: &LiveActivitySnapshot, since: f64) -> LiveActivityContent {
        LiveActivityContent { phase: snapshot.phase, title: snapshot.title.clone(), model: snapshot.model.clone(), since }
    }
}

fn timestamp_f64(time: DateTime<Utc>) -> f64 {
    time.timestamp() as f64 + (time.timestamp_subsec_nanos() as f64 / 1_000_000_000.0)
}

/// The APNs push type for Live Activities (`LiveActivityPayload.pushType`).
pub const PUSH_TYPE: &str = "liveactivity";

/// Live Activity pushes go to the app's bundle id with this suffix (`LiveActivityPayload.topic`).
pub fn topic(bundle_id: &str) -> String {
    format!("{bundle_id}.push-type.liveactivity")
}

/// The APNs JSON body (`LiveActivityPayload.make`). `alert` (already in the user's language) is only used for a start,
/// which needs one.
pub fn payload(action: &LiveActivityAction, now: DateTime<Utc>, alert: Option<(&str, &str)>) -> Value {
    let mut aps = serde_json::Map::new();
    aps.insert("timestamp".into(), json!(now.timestamp()));
    aps.insert("event".into(), json!(action.event.raw()));
    aps.insert("content-state".into(), serde_json::to_value(&action.content).unwrap_or_else(|_| json!({})));
    if let Some(stale) = action.stale_date {
        aps.insert("stale-date".into(), json!(stale.timestamp()));
    }
    if let Some(dismissal) = action.dismissal_date {
        aps.insert("dismissal-date".into(), json!(dismissal.timestamp()));
    }
    if action.event == LiveActivityEvent::Start {
        if let Some(attributes) = &action.attributes {
            aps.insert("attributes-type".into(), json!("NookActivityAttributes"));
            aps.insert("attributes".into(), serde_json::to_value(attributes).unwrap_or_else(|_| json!({})));
            if let Some((title, body)) = alert {
                aps.insert("alert".into(), json!({ "title": title, "body": body }));
            }
        }
    }
    json!({ "aps": aps })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::companion::models::{CompanionOp, CompanionRequest, PairedDevice};
    use crate::companion::push;

    fn live_token() -> String {
        "ab".repeat(80)
    }

    fn snapshot(id: &str, phase: LiveActivityPhase, title: &str) -> LiveActivitySnapshot {
        LiveActivitySnapshot {
            session: id.into(),
            project: "nook".into(),
            title: title.into(),
            agent: "Claude Code".into(),
            model: "sonnet".into(),
            phase,
        }
    }

    fn ts(secs: i64) -> DateTime<Utc> {
        DateTime::from_timestamp(secs, 0).unwrap()
    }

    #[test]
    fn registration_codable_and_old_phones() {
        let registration = LiveActivityRegistration {
            kind: LiveActivityRegistrationKind::Activity,
            token: Some(live_token()),
            session: Some("s1".into()),
            production: false,
        };
        let request = CompanionRequest { live: Some(registration), ..CompanionRequest::new(CompanionOp::LiveActivity) };
        let encoded = serde_json::to_string(&request).unwrap();
        let decoded: CompanionRequest = serde_json::from_str(&encoded).unwrap();
        assert_eq!(decoded, request);
        let old: CompanionRequest = serde_json::from_str(r#"{"id":"a","sent":1,"op":"list"}"#).unwrap();
        assert_eq!(old.live, None);
    }

    #[test]
    fn registration_validation() {
        let token = live_token();
        assert!(LiveActivityRegistration {
            kind: LiveActivityRegistrationKind::PushToStart,
            token: Some(token.clone()),
            session: None,
            production: true,
        }
        .is_valid());
        assert!(!LiveActivityRegistration {
            kind: LiveActivityRegistrationKind::PushToStart,
            token: None,
            session: None,
            production: true,
        }
        .is_valid());
        assert!(!LiveActivityRegistration {
            kind: LiveActivityRegistrationKind::PushToStart,
            token: Some(format!("zz{token}")),
            session: None,
            production: true,
        }
        .is_valid());
        assert!(!LiveActivityRegistration {
            kind: LiveActivityRegistrationKind::PushToStart,
            token: Some("abc".into()),
            session: None,
            production: true,
        }
        .is_valid());
        assert!(!LiveActivityRegistration {
            kind: LiveActivityRegistrationKind::PushToStart,
            token: Some("a".repeat(514)),
            session: None,
            production: true,
        }
        .is_valid());
        assert!(LiveActivityRegistration {
            kind: LiveActivityRegistrationKind::Activity,
            token: Some(token.clone()),
            session: Some("s1".into()),
            production: true,
        }
        .is_valid());
        assert!(!LiveActivityRegistration {
            kind: LiveActivityRegistrationKind::Activity,
            token: Some(token.clone()),
            session: None,
            production: true,
        }
        .is_valid());
        assert!(!LiveActivityRegistration {
            kind: LiveActivityRegistrationKind::Activity,
            token: Some(token.clone()),
            session: Some("a\u{0007}b".into()),
            production: true,
        }
        .is_valid());
        assert!(LiveActivityRegistration::ended("s1").is_valid());
        assert!(!LiveActivityRegistration { kind: LiveActivityRegistrationKind::Ended, token: None, session: None, production: true }
            .is_valid());
        assert!(LiveActivityRegistration::off().is_valid());
        assert!(push::endpoint(true, &token).is_some(), "activity tokens are longer than device tokens");
    }

    #[test]
    fn paired_device_keeps_live_activity_tokens() {
        let token = live_token();
        let mut device = PairedDevice {
            id: "d".into(),
            name: "iPhone".into(),
            paired_at: ts(0),
            last_seen: None,
            push_token: None,
            push_production: None,
            push_service: None,
            live_activities: None,
            live_start_token: None,
            live_tokens: None,
            live_production: None,
            scopes: None,
            device_key: None,
            protocol_version: None,
            app_version: None,
            machine: None,
        };
        assert!(!device.wants_live_activities());
        device.apply_live(&LiveActivityRegistration {
            kind: LiveActivityRegistrationKind::PushToStart,
            token: Some(token.to_uppercase()),
            session: None,
            production: false,
        });
        assert_eq!(device.live_start_token.as_deref(), Some(token.as_str()));
        assert_eq!(device.live_production, Some(false));
        assert!(device.wants_live_activities());
        device.apply_live(&LiveActivityRegistration {
            kind: LiveActivityRegistrationKind::Activity,
            token: Some(token.clone()),
            session: Some("s1".into()),
            production: true,
        });
        assert_eq!(device.live_tokens.as_ref().and_then(|m| m.get("s1")).map(String::as_str), Some(token.as_str()));
        device.apply_live(&LiveActivityRegistration::ended("s1"));
        assert_eq!(device.live_tokens.as_ref().map(|m| m.len()), Some(0));
        for i in 0..30 {
            device.apply_live(&LiveActivityRegistration {
                kind: LiveActivityRegistrationKind::Activity,
                token: Some(token.clone()),
                session: Some(format!("s{i}")),
                production: true,
            });
        }
        assert_eq!(device.live_tokens.as_ref().map(|m| m.len()), Some(PairedDevice::MAX_LIVE_TOKENS));
        let round: PairedDevice = serde_json::from_str(&serde_json::to_string(&device).unwrap()).unwrap();
        assert_eq!(round, device);
        let old: PairedDevice = serde_json::from_str(r#"{"id":"a","name":"iPhone","pairedAt":"1970-01-01T00:00:00Z"}"#).unwrap();
        assert_eq!(old.live_activities, None);
        assert_eq!(old.live_tokens, None);
        device.apply_live(&LiveActivityRegistration::off());
        assert_eq!(device.live_activities, Some(false));
        assert_eq!(device.live_start_token, None);
        assert_eq!(device.live_tokens, None);
        assert!(!device.wants_live_activities());
    }

    #[test]
    fn phase_from_attention() {
        assert_eq!(LiveActivityPhase::from_attention("working", false), LiveActivityPhase::Working);
        assert_eq!(LiveActivityPhase::from_attention("working", true), LiveActivityPhase::Waiting);
        assert_eq!(LiveActivityPhase::from_attention("approval", false), LiveActivityPhase::Waiting);
        assert_eq!(LiveActivityPhase::from_attention("input", false), LiveActivityPhase::Waiting);
        assert_eq!(LiveActivityPhase::from_attention("failed", false), LiveActivityPhase::Failed);
        assert_eq!(LiveActivityPhase::from_attention("limited", false), LiveActivityPhase::Failed);
        assert_eq!(LiveActivityPhase::from_attention("ready", false), LiveActivityPhase::Done);
        assert_eq!(LiveActivityPhase::from_attention("finished", false), LiveActivityPhase::Done);
        assert_eq!(LiveActivityPhase::from_attention("idle", false), LiveActivityPhase::Done);
    }

    #[test]
    fn snapshot_keeps_titles_out_when_asked() {
        let digest = SessionDigest {
            id: "1".into(),
            title: "Secret project".into(),
            agent: "Codex".into(),
            attention: "working".into(),
            folder: "acme".into(),
            model: Some("gpt-5".into()),
            ..Default::default()
        };
        let open = LiveActivitySnapshot::from_digest(&digest, true);
        assert_eq!(open.title, "Secret project");
        assert_eq!(open.project, "acme");
        assert_eq!(open.model, "gpt-5");
        assert_eq!(open.phase, LiveActivityPhase::Working);
        let kept = LiveActivitySnapshot::from_digest(&digest, false);
        assert_eq!(kept.title, "");
        assert_eq!(kept.project, "");
        assert_eq!(kept.agent, "Codex");
    }

    #[test]
    fn planner_starts_updates_and_ends_one_activity_per_session() {
        let mut planner = LiveActivityPlanner::default();
        let t0 = ts(1_000_000);
        let empty: HashSet<String> = HashSet::new();
        let has_a: HashSet<String> = ["a".to_string()].into_iter().collect();

        // A session begins to work: one start, with a stale date. A finished one gets nothing.
        let actions = planner.plan(
            &[snapshot("a", LiveActivityPhase::Working, "Fix login"), snapshot("b", LiveActivityPhase::Done, "Fix login")],
            true,
            &empty,
            t0,
        );
        assert_eq!(actions.iter().map(|a| a.event).collect::<Vec<_>>(), vec![LiveActivityEvent::Start]);
        assert_eq!(actions[0].session, "a");
        assert_eq!(actions[0].attributes.as_ref().map(|a| a.title.as_str()), Some("Fix login"));
        assert_eq!(actions[0].stale_date, Some(t0 + Duration::seconds(LiveActivityPlanner::STALE_AFTER_SECS)));
        assert!(actions[0].urgent);

        // Nothing changed: nothing is sent, also once the phone handed over the activity's token.
        assert_eq!(
            planner.plan(&[snapshot("a", LiveActivityPhase::Working, "Fix login")], true, &has_a, t0 + Duration::seconds(10)),
            vec![]
        );

        // It waits on you: an urgent update with the new phase, its own start time.
        let t1 = t0 + Duration::seconds(20);
        let actions = planner.plan(&[snapshot("a", LiveActivityPhase::Waiting, "Fix login")], true, &has_a, t1);
        assert_eq!(actions.iter().map(|a| a.event).collect::<Vec<_>>(), vec![LiveActivityEvent::Update]);
        assert_eq!(actions[0].content.phase, LiveActivityPhase::Waiting);
        assert_eq!(actions[0].content.since, timestamp_f64(t1));
        assert!(actions[0].urgent);

        // Done: it ends and stays up for 15 minutes.
        let t2 = t1 + Duration::seconds(60);
        let actions = planner.plan(&[snapshot("a", LiveActivityPhase::Done, "Fix login")], true, &has_a, t2);
        assert_eq!(actions.iter().map(|a| a.event).collect::<Vec<_>>(), vec![LiveActivityEvent::End]);
        assert_eq!(actions[0].content.phase, LiveActivityPhase::Done);
        assert_eq!(actions[0].dismissal_date, Some(t2 + Duration::seconds(LiveActivityPlanner::FINISHED_VISIBLE_SECS)));
        assert!(planner.tracked().is_empty());
    }

    #[test]
    fn planner_rate_limits_and_keeps_the_activity_fresh() {
        let mut planner = LiveActivityPlanner::default();
        let t0 = ts(1_000_000);
        let has_a: HashSet<String> = ["a".to_string()].into_iter().collect();
        planner.plan(&[snapshot("a", LiveActivityPhase::Working, "Fix login")], true, &has_a, t0);

        // A phase change within seconds of the last push waits a moment, then goes out with priority 10.
        let titled = "Fix login form";
        assert_eq!(planner.plan(&[snapshot("a", LiveActivityPhase::Waiting, titled)], true, &has_a, t0 + Duration::seconds(2)), vec![]);
        let actions = planner.plan(&[snapshot("a", LiveActivityPhase::Waiting, titled)], true, &has_a, t0 + Duration::seconds(6));
        assert_eq!(actions.iter().map(|a| a.event).collect::<Vec<_>>(), vec![LiveActivityEvent::Update]);
        assert_eq!(actions[0].content.title, titled);
        assert!(actions[0].urgent);

        // Only a new title: it waits half a minute after the last push, then goes out with priority 5.
        assert_eq!(planner.plan(&[snapshot("a", LiveActivityPhase::Waiting, "Login")], true, &has_a, t0 + Duration::seconds(10)), vec![]);
        let actions = planner.plan(&[snapshot("a", LiveActivityPhase::Waiting, "Login")], true, &has_a, t0 + Duration::seconds(36));
        assert_eq!(actions.iter().map(|a| a.event).collect::<Vec<_>>(), vec![LiveActivityEvent::Update]);
        assert!(!actions[0].urgent);

        // Back to working, then quiet: a priority-5 heartbeat moves the stale date on.
        planner.plan(&[snapshot("a", LiveActivityPhase::Working, "Login")], true, &has_a, t0 + Duration::seconds(50));
        assert_eq!(planner.plan(&[snapshot("a", LiveActivityPhase::Working, "Login")], true, &has_a, t0 + Duration::seconds(100)), vec![]);
        let beat = t0 + Duration::seconds(50 + LiveActivityPlanner::HEARTBEAT_SECS);
        let actions = planner.plan(&[snapshot("a", LiveActivityPhase::Working, "Login")], true, &has_a, beat);
        assert_eq!(actions.iter().map(|a| a.event).collect::<Vec<_>>(), vec![LiveActivityEvent::Update]);
        assert!(!actions[0].urgent);
        assert_eq!(actions[0].stale_date, Some(beat + Duration::seconds(LiveActivityPlanner::STALE_AFTER_SECS)));
    }

    #[test]
    fn planner_without_tokens_and_limits() {
        let t0 = ts(1_000_000);
        let empty: HashSet<String> = HashSet::new();
        let has_a: HashSet<String> = ["a".to_string()].into_iter().collect();

        // No push-to-start token: nothing starts from the computer.
        let mut planner = LiveActivityPlanner::default();
        assert_eq!(planner.plan(&[snapshot("a", LiveActivityPhase::Working, "Fix login")], false, &empty, t0), vec![]);

        // An activity the phone started itself is taken over as soon as its token is known.
        let actions = planner.plan(&[snapshot("a", LiveActivityPhase::Working, "Fix login")], false, &has_a, t0);
        assert_eq!(actions.iter().map(|a| a.event).collect::<Vec<_>>(), vec![LiveActivityEvent::Update]);

        // At most a handful at once.
        planner = LiveActivityPlanner::default();
        let many: Vec<_> = (0..8).map(|i| snapshot(&format!("s{i}"), LiveActivityPhase::Working, "Fix login")).collect();
        assert_eq!(planner.plan(&many, true, &empty, t0).len(), LiveActivityPlanner::MAX_ACTIVITIES);

        // A session gone from the list ends at once; a session that ended does not start again within the cooldown.
        planner = LiveActivityPlanner::default();
        planner.plan(&[snapshot("a", LiveActivityPhase::Working, "Fix login")], true, &has_a, t0);
        let gone = planner.plan(&[], true, &has_a, t0 + Duration::seconds(10));
        assert_eq!(gone.iter().map(|a| a.event).collect::<Vec<_>>(), vec![LiveActivityEvent::End]);
        assert_eq!(gone[0].dismissal_date, Some(t0 + Duration::seconds(10)));
        assert_eq!(
            planner.plan(&[snapshot("a", LiveActivityPhase::Working, "Fix login")], true, &empty, t0 + Duration::seconds(20)),
            vec![]
        );
        assert_eq!(
            planner
                .plan(&[snapshot("a", LiveActivityPhase::Working, "Fix login")], true, &empty, t0 + Duration::seconds(80))
                .iter()
                .map(|a| a.event)
                .collect::<Vec<_>>(),
            vec![LiveActivityEvent::Start]
        );

        // A start that did not arrive: forgotten, and tried again after the cooldown.
        planner.forget("a", t0 + Duration::seconds(90));
        assert!(planner.tracked().is_empty());
        assert_eq!(
            planner.plan(&[snapshot("a", LiveActivityPhase::Working, "Fix login")], true, &empty, t0 + Duration::seconds(100)),
            vec![]
        );
    }

    #[test]
    fn live_activity_payload_matches_apns() {
        let now = ts(1_700_000_000);
        let content = LiveActivityContent {
            phase: LiveActivityPhase::Working,
            title: "Fix login".into(),
            model: "sonnet".into(),
            since: 1_699_999_000.0,
        };
        let attributes =
            NookActivityAttributes { session: "s1".into(), project: "nook".into(), agent: "Claude Code".into(), title: "Fix login".into() };
        let start = LiveActivityAction {
            event: LiveActivityEvent::Start,
            session: "s1".into(),
            attributes: Some(attributes),
            content: content.clone(),
            stale_date: Some(now + Duration::seconds(600)),
            dismissal_date: None,
            urgent: true,
        };
        let body = payload(&start, now, Some(("Claude Code", "Is working on your computer.")));
        let aps = &body["aps"];
        assert_eq!(aps["event"], "start");
        assert_eq!(aps["timestamp"], 1_700_000_000);
        assert_eq!(aps["stale-date"], 1_700_000_600);
        assert_eq!(aps["attributes-type"], "NookActivityAttributes");
        assert_eq!(aps["attributes"]["session"], "s1");
        assert_eq!(aps["alert"]["title"], "Claude Code");
        let decoded: LiveActivityContent = serde_json::from_value(aps["content-state"].clone()).unwrap();
        assert_eq!(decoded, content);
        assert!(body.to_string().len() < 4_096);

        let end = LiveActivityAction {
            event: LiveActivityEvent::End,
            session: "s1".into(),
            attributes: None,
            content,
            stale_date: None,
            dismissal_date: Some(now + Duration::seconds(900)),
            urgent: true,
        };
        let end_body = payload(&end, now, None);
        let end_aps = &end_body["aps"];
        assert_eq!(end_aps["event"], "end");
        assert_eq!(end_aps["dismissal-date"], 1_700_000_900);
        assert!(end_aps.get("attributes").is_none());
        assert!(end_aps.get("alert").is_none());
        assert_eq!(topic("nl.imdigital.nook.companion"), "nl.imdigital.nook.companion.push-type.liveactivity");
        assert_eq!(PUSH_TYPE, "liveactivity");
    }
}
