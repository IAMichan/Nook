import Foundation

/// The tokens of the trackers that are not a code host: a Linear API key, and Jira's site with your email and an API
/// token. In the Keychain through `SecretStore`, never in a file; only the Jira site (not a secret) is a default.
/// Sent only to that service, over https.
enum IssueTrackerCredentials {
    private static let linearAccount = "issues.linear.key"
    /// "email:token", the pair Jira Cloud's Basic auth takes.
    private static let jiraAccount = "issues.jira.token"
    private static let jiraSiteKey = "issues.jira.site"

    struct Jira: Equatable, Sendable {
        var site: String
        var email: String
        var token: String
    }

    static var linearKey: String? { CloudHelp.secret(linearAccount) }

    static var jira: Jira? {
        guard let site = UserDefaults.standard.string(forKey: jiraSiteKey), !site.isEmpty,
              let pair = CloudHelp.secret(jiraAccount), let colon = pair.firstIndex(of: ":") else { return nil }
        let email = String(pair[..<colon]), token = String(pair[pair.index(after: colon)...])
        guard !email.isEmpty, !token.isEmpty else { return nil }
        return Jira(site: site, email: email, token: token)
    }

    static func isConfigured(_ source: IssueSource) -> Bool {
        switch source {
        case .linear: return linearKey != nil
        case .jira: return jira != nil
        case .github, .gitlab, .gitea: return false
        }
    }

    @discardableResult
    static func saveLinear(_ key: String) -> Bool {
        let clean = ConnectorField.clean(key)
        return !clean.isEmpty && Keychain.write(clean, account: linearAccount) == errSecSuccess
    }

    @discardableResult
    static func saveJira(site: String, email: String, token: String) -> Bool {
        guard let site = JiraIssues.normalizeSite(site) else { return false }
        let mail = email.trimmingCharacters(in: .whitespacesAndNewlines), clean = ConnectorField.clean(token)
        guard mail.contains("@"), !clean.isEmpty, Keychain.write(mail + ":" + clean, account: jiraAccount) == errSecSuccess else { return false }
        UserDefaults.standard.set(site, forKey: jiraSiteKey)
        return true
    }

    static func remove(_ source: IssueSource) {
        switch source {
        case .linear: Keychain.write("", account: linearAccount)
        case .jira:
            Keychain.write("", account: jiraAccount)
            UserDefaults.standard.removeObject(forKey: jiraSiteKey)
        case .github, .gitlab, .gitea: break
        }
    }
}

/// One place Nook reads issues from: a GitHub account, a GitLab or Gitea host with its token, Linear, or a Jira site.
struct IssueReadTarget: Identifiable, Sendable {
    /// "github:github.werk", "gitlab:gitlab.com", "linear", "jira:acme.atlassian.net".
    let id: String
    let source: IssueSource
    /// How Settings and the page name it: the account's name, or the host.
    let name: String
    let host: String
    let http: ForgeHTTP
}

/// What one target answered: its issues, or why it could not be read.
struct IssueRead: Equatable, Sendable {
    var targetID: String
    var source: IssueSource
    var name: String
    var issues: [TrackedIssue] = []
    var error: String?
}

/// The networking for the parsers in IssueParsing.swift, with the accounts and tokens the app already has: GitHub's
/// accounts, the GitLab and Gitea hosts of Settings › Pull requests, and the tracker tokens above.
enum IssueSources {
    @MainActor
    static var targets: [IssueReadTarget] {
        var result: [IssueReadTarget] = []
        if ConnectorToggle.isOn("github") {
            for account in AccountRegistry.shared.accounts(for: "github") {
                guard let token = CloudHelp.secret(account.key("token")) else { continue }
                result.append(IssueReadTarget(id: "github:" + account.id, source: .github, name: GitHubConnector.accountName(account),
                                              host: "github.com",
                                              http: ForgeHTTP(name: "GitHub", base: "https://api.github.com",
                                                              headers: ["Authorization": "Bearer \(token)",
                                                                        "Accept": "application/vnd.github+json",
                                                                        "X-GitHub-Api-Version": "2022-11-28"])))
            }
        }
        for host in GitLabCredentials.hosts {
            guard let token = GitLabCredentials.token(host: host) else { continue }
            result.append(IssueReadTarget(id: "gitlab:" + host, source: .gitlab, name: host == "gitlab.com" ? "GitLab" : host, host: host,
                                          http: ForgeHTTP(name: "GitLab", base: "https://\(host)/api/v4", headers: ["PRIVATE-TOKEN": token])))
        }
        // Gitea, Forgejo and Codeberg speak the same API; the other code hosts of Settings › Pull requests have no search
        // for your issues across repositories (see docs/INTEGRATIONS.md).
        for host in ForgeCredentials.hosts where CodeHostKind(host: host) == .gitea {
            guard let token = ForgeCredentials.token(host: host) else { continue }
            result.append(IssueReadTarget(id: "gitea:" + host, source: .gitea, name: host, host: host,
                                          http: ForgeHTTP(name: host, base: "https://\(host)/api/v1", headers: ["Authorization": "token \(token)"])))
        }
        if let key = IssueTrackerCredentials.linearKey {
            result.append(IssueReadTarget(id: "linear", source: .linear, name: "Linear", host: "linear.app",
                                          http: ForgeHTTP(name: "Linear", base: "https://api.linear.app", headers: ["Authorization": key])))
        }
        if let jira = IssueTrackerCredentials.jira {
            let basic = Data((jira.email + ":" + jira.token).utf8).base64EncodedString()
            result.append(IssueReadTarget(id: "jira:" + jira.site, source: .jira, name: jira.site, host: jira.site,
                                          http: ForgeHTTP(name: "Jira", base: "https://\(jira.site)",
                                                          headers: ["Authorization": "Basic \(basic)", "Accept": "application/json"])))
        }
        return result
    }

    /// Every target at once, in the order they are set up; one that fails does not hide the others.
    static func readAll(_ targets: [IssueReadTarget]) async -> [IssueRead] {
        await withTaskGroup(of: (Int, IssueRead).self) { group in
            for (index, target) in targets.enumerated() {
                group.addTask { (index, await read(target)) }
            }
            var result: [(Int, IssueRead)] = []
            for await entry in group { result.append(entry) }
            return result.sorted { $0.0 < $1.0 }.map(\.1)
        }
    }

    /// One target's issues, every search it offers together. A search that fails is left out; only when all fail is the
    /// target's error set (and its issues from before kept by the store).
    static func read(_ target: IssueReadTarget) async -> IssueRead {
        var read = IssueRead(targetID: target.id, source: target.source, name: target.name)
        var found: [TrackedIssue] = []
        var failures: [String] = []
        var successes = 0
        func attempt(_ work: () async throws -> [TrackedIssue]?) async {
            do {
                if let issues = try await work() {
                    found += issues
                    successes += 1
                } else {
                    failures.append("\(target.name) sent an answer Nook could not read.")
                }
            } catch {
                failures.append(error.localizedDescription)
            }
        }
        let http = target.http
        switch target.source {
        case .github:
            for involvement in IssueSource.github.involvements {
                await attempt { GitHubIssues.parseSearch(try await http.data(GitHubIssues.path(involvement)), involvement: involvement) }
            }
        case .gitlab:
            for involvement in IssueSource.gitlab.involvements {
                await attempt { GitLabIssues.parse(try await http.data(GitLabIssues.path(involvement)), involvement: involvement, host: target.host) }
            }
        case .gitea:
            for involvement in IssueSource.gitea.involvements {
                await attempt { GiteaIssues.parse(try await http.data(GiteaIssues.path(involvement)), involvement: involvement, host: target.host) }
            }
        case .linear:
            await attempt { LinearIssues.parse(try await http.data("/graphql", method: "POST", body: LinearIssues.body)) }
        case .jira:
            for involvement in IssueSource.jira.involvements {
                guard let jql = JiraIssues.jql(involvement) else { continue }
                await attempt {
                    JiraIssues.parse(try await http.data(JiraIssues.path, method: "POST", body: JiraIssues.body(jql)),
                                     involvement: involvement, site: target.host)
                }
            }
        }
        read.issues = TrackedIssue.merged(found)
        if successes == 0 { read.error = failures.first ?? "\(target.name) could not be read." }
        return read
    }
}
