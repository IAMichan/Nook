//! What a chat's app says about the chat itself besides its messages (`ChatProfile` on the Mac), shown in the chat's
//! info: a group's description and admins, how long messages last; a person's number, address, username. Every field is
//! `None` while the app does not say it. Also the groups you share with a person (`ChatCommonGroups`).

use serde::{Deserialize, Serialize};
use serde_json::Value;

use super::inbox::InboxThread;
use super::membership::ME;
use super::ChatKind;

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct ChatProfile {
    /// A group's description or topic; a person's bio, status or "about" line.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub about: Option<String>,
    /// Who set the description, by name (`ME` for you).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub about_by: Option<String>,
    /// When the description was set (RFC 3339 timestamp).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub about_since: Option<String>,
    /// When the group was made (RFC 3339 timestamp).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub created: Option<String>,
    /// Who created the group, by name (`ME` for you).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub created_by: Option<String>,
    /// The group's admins by name, [`ME`] for you.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub admins: Option<Vec<String>>,
    /// Only admins may write in the group.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub admins_only: Option<bool>,
    /// Only admins may edit the group's name, description and picture.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub locked: Option<bool>,
    /// Messages disappear after this many seconds.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub disappear_after: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub username: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub phone: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub email: Option<String>,
    /// A person's job title.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    /// How many people are in it, when the app counts them without listing them all.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub member_count: Option<u64>,
    /// The name a person gave themselves in the app (WhatsApp's push name, display name).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub own_name: Option<String>,
    /// A business: its verified name, category, address and website.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub business: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub category: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub address: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub website: Option<String>,
    /// Where they are and their own time zone, as their app says.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub location: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub time_zone: Option<String>,
    /// You blocked them in the app.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub blocked: Option<bool>,
    /// The other person is a bot.
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub bot: bool,
    /// Verified by the app (a blue check, a verified business).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub verified: Option<bool>,
    /// A web address that opens the chat or invites to it.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub link: Option<String>,
}

/// Trimmed non-empty string (`ChatProfile.text`).
pub fn clean_text(value: Option<&str>) -> Option<String> {
    let trimmed = value?.trim();
    (!trimmed.is_empty()).then(|| trimmed.to_string())
}

fn text(value: Option<&Value>) -> Option<String> {
    clean_text(value?.as_str())
}

fn first_text(obj: &Value, keys: &[&str]) -> Option<String> {
    keys.iter().find_map(|k| text(obj.get(*k)))
}

fn timestamp(value: Option<&Value>) -> Option<String> {
    let v = value?;
    if let Some(s) = v.as_str() {
        let s = s.trim();
        if s.is_empty() || s.starts_with("0001-01-01") {
            return None;
        }
        if let Ok(dt) = chrono::DateTime::parse_from_rfc3339(s) {
            return (dt.timestamp() > 0).then(|| dt.with_timezone(&chrono::Utc).to_rfc3339());
        }
        return None;
    }
    let raw = v.as_i64().or_else(|| v.as_f64().map(|f| f as i64))?;
    if raw <= 0 {
        return None;
    }
    let secs = if raw > 1_000_000_000_000 { raw / 1000 } else { raw };
    chrono::DateTime::from_timestamp(secs, 0).map(|dt| dt.to_rfc3339())
}

impl ChatProfile {
    pub fn is_empty(&self) -> bool {
        *self == Self::default()
    }

    /// This read over what was known (`ChatProfile.merged(over:)`): what `self` says wins, what it leaves out stays.
    pub fn merged(self, over: Option<&Self>) -> Self {
        let Some(old) = over else { return self };
        Self {
            about: self.about.or_else(|| old.about.clone()),
            about_by: self.about_by.or_else(|| old.about_by.clone()),
            about_since: self.about_since.or_else(|| old.about_since.clone()),
            created: self.created.or_else(|| old.created.clone()),
            created_by: self.created_by.or_else(|| old.created_by.clone()),
            admins: self.admins.or_else(|| old.admins.clone()),
            admins_only: self.admins_only.or(old.admins_only),
            locked: self.locked.or(old.locked),
            disappear_after: self.disappear_after.or(old.disappear_after),
            username: self.username.or_else(|| old.username.clone()),
            phone: self.phone.or_else(|| old.phone.clone()),
            email: self.email.or_else(|| old.email.clone()),
            title: self.title.or_else(|| old.title.clone()),
            member_count: self.member_count.or(old.member_count),
            own_name: self.own_name.or_else(|| old.own_name.clone()),
            business: self.business.or_else(|| old.business.clone()),
            category: self.category.or_else(|| old.category.clone()),
            address: self.address.or_else(|| old.address.clone()),
            website: self.website.or_else(|| old.website.clone()),
            location: self.location.or_else(|| old.location.clone()),
            time_zone: self.time_zone.or_else(|| old.time_zone.clone()),
            blocked: self.blocked.or(old.blocked),
            bot: self.bot || old.bot,
            verified: self.verified.or(old.verified),
            link: self.link.or_else(|| old.link.clone()),
        }
    }

    /// What the helper's chat says (`ChatServiceData.profile`): its description, creation info and how long messages
    /// last; a group's admins and rules; in a private chat the other person's number, address, username, job title,
    /// business details and whether they are a bot.
    pub fn helper(chat: &Value, people: &[Value], is_group: bool) -> Option<Self> {
        let mut profile = ChatProfile {
            about: first_text(chat, &["description", "topic", "about"]),
            about_by: first_text(chat, &["aboutBy", "topicSetBy"]),
            about_since: timestamp(chat.get("aboutSince").or_else(|| chat.get("topicSetAt"))),
            created: timestamp(chat.get("created").or_else(|| chat.get("createdAt")).or_else(|| chat.get("createdDateTime"))),
            created_by: first_text(chat, &["createdBy", "creator"]),
            admins_only: chat.get("adminsOnly").and_then(Value::as_bool),
            locked: chat.get("locked").and_then(Value::as_bool),
            member_count: chat.get("memberCount").and_then(Value::as_u64).filter(|&n| n > 0),
            link: first_text(chat, &["link", "inviteLink", "webUrl"]),
            ..Default::default()
        };
        let seconds = chat.get("disappearAfter").and_then(|v| v.as_u64().or_else(|| v.as_f64().map(|f| f.max(0.0) as u64))).unwrap_or(0);
        if seconds > 0 {
            profile.disappear_after = Some(seconds);
        }
        let is_self = |p: &Value| p.get("isSelf").and_then(Value::as_bool) == Some(true);
        if is_group {
            let admins: Vec<String> = people
                .iter()
                .filter(|p| p.get("isAdmin").and_then(Value::as_bool) == Some(true))
                .filter_map(|p| if is_self(p) { Some(ME.to_string()) } else { text(p.get("fullName")) })
                .collect();
            if !admins.is_empty() {
                profile.admins = Some(admins);
            }
        } else if let Some(other) = people.iter().find(|p| !is_self(p)) {
            for identifier in other.get("identifiers").and_then(Value::as_array).into_iter().flatten().filter_map(Value::as_str) {
                if let Some(phone) = identifier.strip_prefix("tel:") {
                    profile.phone.get_or_insert_with(|| phone.to_string());
                } else if let Some(email) = identifier.strip_prefix("mailto:") {
                    profile.email.get_or_insert_with(|| email.to_string());
                } else if let Some((_, name)) = identifier.split_once(':') {
                    // "instagram:anna.b", "x:anna": the username they go by on the network.
                    if !name.is_empty() && !name.chars().all(|c| c.is_ascii_digit()) && profile.username.is_none() {
                        profile.username = Some(format!("@{name}"));
                    }
                }
            }
            if profile.about.is_none() {
                profile.about = first_text(other, &["about", "bio", "status"]);
            }
            profile.title = first_text(other, &["jobTitle", "title"]);
            profile.own_name = first_text(other, &["ownName", "pushName"]);
            profile.business = first_text(other, &["business", "company", "verifiedName"]);
            profile.category = first_text(other, &["category"]);
            profile.address = first_text(other, &["address"]);
            profile.website = first_text(other, &["website"]);
            profile.location = first_text(other, &["location"]);
            profile.time_zone = first_text(other, &["timeZone", "timezone"]);
            profile.blocked = other.get("isBlocked").or_else(|| other.get("blocked")).and_then(Value::as_bool);
            profile.verified = other.get("isVerified").or_else(|| other.get("verified")).and_then(Value::as_bool);
            profile.bot = other.get("isBot").and_then(Value::as_bool) == Some(true);
            if profile.link.is_none() {
                profile.link = first_text(other, &["link", "url"]);
            }
        }
        (!profile.is_empty()).then_some(profile)
    }
}

fn fold(text: &str) -> String {
    text.trim().to_lowercase()
}

/// The groups of `app` whose people include `name`, newest first (`ChatCommonGroups.groups`).
pub fn common_groups<'a>(name: &str, app: &str, threads: impl IntoIterator<Item = &'a InboxThread>) -> Vec<&'a InboxThread> {
    let wanted = fold(name);
    if wanted.is_empty() {
        return vec![];
    }
    let mut shared: Vec<&InboxThread> = threads
        .into_iter()
        .filter(|t| t.app == app && (t.is_group() || t.kind == Some(ChatKind::Group)))
        .filter(|t| t.members.as_ref().is_some_and(|members| members.iter().any(|m| fold(m) == wanted)))
        .collect();
    shared.sort_by_key(|t| std::cmp::Reverse(t.activity.or_else(|| t.messages.last().map(|m| m.date))));
    shared
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn a_group_says_its_description_admins_created_and_timer() {
        let people = vec![
            json!({"fullName": "Anna", "isAdmin": true}),
            json!({"fullName": "Me", "isAdmin": true, "isSelf": true}),
            json!({"fullName": "Bo"}),
        ];
        let chat = json!({
            "description": "  Club news ",
            "aboutBy": "Anna",
            "aboutSince": "2024-03-10T12:00:00Z",
            "created": "2024-01-05T09:00:00Z",
            "createdBy": "Anna",
            "adminsOnly": true,
            "locked": true,
            "memberCount": 12,
            "inviteLink": "https://chat.example/abc",
            "disappearAfter": 604800
        });
        let profile = ChatProfile::helper(&chat, &people, true).unwrap();
        assert_eq!(profile.about.as_deref(), Some("Club news"));
        assert_eq!(profile.about_by.as_deref(), Some("Anna"));
        assert!(profile.about_since.as_deref().unwrap().starts_with("2024-03-10"));
        assert!(profile.created.as_deref().unwrap().starts_with("2024-01-05"));
        assert_eq!(profile.created_by.as_deref(), Some("Anna"));
        assert_eq!(profile.admins, Some(vec!["Anna".to_string(), ME.to_string()]));
        assert_eq!(profile.admins_only, Some(true));
        assert_eq!(profile.locked, Some(true));
        assert_eq!(profile.member_count, Some(12));
        assert_eq!(profile.link.as_deref(), Some("https://chat.example/abc"));
        assert_eq!(profile.disappear_after, Some(604800));
    }

    #[test]
    fn a_person_says_number_address_username_business_and_bot() {
        let people = vec![
            json!({"isSelf": true, "identifiers": ["tel:+3100"]}),
            json!({
                "identifiers": ["tel:+31612345678", "mailto:a@b.nl", "instagram:anna.b", "x:12345"],
                "bio": "Design & coffee",
                "jobTitle": "Lead Designer",
                "business": "Studio Noord",
                "category": "Design",
                "address": "Damrak 1, Amsterdam",
                "website": "https://studionoord.nl",
                "location": "Amsterdam",
                "timeZone": "Europe/Amsterdam",
                "isVerified": true,
                "isBlocked": false,
                "isBot": true
            }),
        ];
        let profile = ChatProfile::helper(&json!({}), &people, false).unwrap();
        assert_eq!(profile.about.as_deref(), Some("Design & coffee"));
        assert_eq!(profile.phone.as_deref(), Some("+31612345678"));
        assert_eq!(profile.email.as_deref(), Some("a@b.nl"));
        assert_eq!(profile.username.as_deref(), Some("@anna.b"));
        assert_eq!(profile.title.as_deref(), Some("Lead Designer"));
        assert_eq!(profile.business.as_deref(), Some("Studio Noord"));
        assert_eq!(profile.category.as_deref(), Some("Design"));
        assert_eq!(profile.address.as_deref(), Some("Damrak 1, Amsterdam"));
        assert_eq!(profile.website.as_deref(), Some("https://studionoord.nl"));
        assert_eq!(profile.location.as_deref(), Some("Amsterdam"));
        assert_eq!(profile.time_zone.as_deref(), Some("Europe/Amsterdam"));
        assert_eq!(profile.verified, Some(true));
        assert_eq!(profile.blocked, Some(false));
        assert!(profile.bot);
        assert!(ChatProfile::helper(&json!({}), &[], false).is_none());
    }

    #[test]
    fn merged_keeps_older_fields_that_newer_read_omitted() {
        let old = ChatProfile {
            about: Some("Old bio".into()),
            phone: Some("+31612345678".into()),
            business: Some("Bakkerij".into()),
            address: Some("Kerkstraat 1".into()),
            ..Default::default()
        };
        let newer = ChatProfile { about: Some("New bio".into()), website: Some("https://bakkerij.nl".into()), ..Default::default() };
        let merged = newer.merged(Some(&old));
        assert_eq!(merged.about.as_deref(), Some("New bio"));
        assert_eq!(merged.phone.as_deref(), Some("+31612345678"));
        assert_eq!(merged.business.as_deref(), Some("Bakkerij"));
        assert_eq!(merged.address.as_deref(), Some("Kerkstraat 1"));
        assert_eq!(merged.website.as_deref(), Some("https://bakkerij.nl"));
    }

    #[test]
    fn common_groups_are_the_groups_of_the_app_with_that_person() {
        let mut group = InboxThread::new("a", "telegram", "Club");
        group.kind = Some(ChatKind::Group);
        group.members = Some(vec!["Anna".into(), "Bo".into()]);
        let mut other_app = InboxThread::new("b", "signal", "Club");
        other_app.kind = Some(ChatKind::Group);
        other_app.members = Some(vec!["Anna".into()]);
        let mut private = InboxThread::new("c", "telegram", "Anna");
        private.kind = Some(ChatKind::Person);
        private.members = Some(vec!["Anna".into()]);
        let all = [group, other_app, private];
        let found = common_groups(" anna ", "telegram", all.iter());
        assert_eq!(found.iter().map(|t| t.id.as_str()).collect::<Vec<_>>(), ["a"]);
        assert!(common_groups("", "telegram", all.iter()).is_empty());
    }
}
