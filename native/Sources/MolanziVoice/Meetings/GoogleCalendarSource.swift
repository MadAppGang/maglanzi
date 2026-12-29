import CryptoKit
import Foundation
import Security

/// Google sign-in for a native app: authorization code with PKCE, no client secret.
public enum GoogleOAuth {
    public static let scopes = ["openid", "email", "https://www.googleapis.com/auth/calendar.readonly"]
    static let authorizeEndpoint = URL(string: "https://accounts.google.com/o/oauth2/v2/auth")!
    static let tokenEndpoint = URL(string: "https://oauth2.googleapis.com/token")!
    static let revokeEndpoint = URL(string: "https://oauth2.googleapis.com/revoke")!

    /// The redirect scheme Google gives an Apple client: the client ID, reversed.
    public static func callbackScheme(clientID: String) -> String {
        "com.googleusercontent.apps." + clientID.replacingOccurrences(of: ".apps.googleusercontent.com", with: "")
    }

    public static func redirectURI(clientID: String) -> String { callbackScheme(clientID: clientID) + ":/oauth2redirect" }

    /// A random verifier of 43 URL-safe characters.
    public static func makeVerifier() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return base64URL(Data(bytes))
    }

    public static func challenge(for verifier: String) -> String { base64URL(Data(SHA256.hash(data: Data(verifier.utf8)))) }

    public static func authorizationURL(clientID: String, verifier: String, state: String, loginHint: String? = nil) -> URL {
        var parts = URLComponents(url: authorizeEndpoint, resolvingAgainstBaseURL: false)!
        parts.queryItems = [
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "redirect_uri", value: redirectURI(clientID: clientID)),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "scope", value: scopes.joined(separator: " ")),
            URLQueryItem(name: "code_challenge", value: challenge(for: verifier)),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "access_type", value: "offline"),
            URLQueryItem(name: "prompt", value: "consent select_account")
        ] + (loginHint.map { [URLQueryItem(name: "login_hint", value: $0)] } ?? [])
        return parts.url!
    }

    /// The code in the redirect, or why there is none.
    public static func code(from callback: URL, state: String) throws -> String {
        let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let value = { (name: String) in items.first { $0.name == name }?.value }
        if let error = value("error") {
            throw GoogleCalendarError.signIn(error == "access_denied" ? "Google sign-in was cancelled." : "Google refused the sign-in (\(error)).")
        }
        guard value("state") == state else { throw GoogleCalendarError.signIn("Google's answer did not match this sign-in.") }
        guard let code = value("code"), !code.isEmpty else { throw GoogleCalendarError.signIn("Google sent no sign-in code.") }
        return code
    }

    public static func codeExchange(clientID: String, code: String, verifier: String) -> URLRequest {
        form(tokenEndpoint, ["client_id": clientID, "code": code, "code_verifier": verifier,
                             "grant_type": "authorization_code", "redirect_uri": redirectURI(clientID: clientID)])
    }

    public static func refresh(clientID: String, refreshToken: String) -> URLRequest {
        form(tokenEndpoint, ["client_id": clientID, "refresh_token": refreshToken, "grant_type": "refresh_token"])
    }

    public static func revoke(token: String) -> URLRequest { form(revokeEndpoint, ["token": token]) }

    public struct Tokens: Equatable, Sendable {
        public var accessToken: String
        public var expires: Date
        public var refreshToken: String?
        public var email: String?
    }

    /// Reads a token answer; Google's `invalid_grant` means the account must sign in again.
    public static func tokens(from data: Data, status: Int, now: Date = Date()) throws -> Tokens {
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard status == 200, let access = json["access_token"] as? String else {
            let error = json["error"] as? String ?? "HTTP \(status)"
            if error == "invalid_grant" { throw GoogleCalendarError.signInExpired }
            throw GoogleCalendarError.signIn("Google did not issue a token (\(error)).")
        }
        let lifetime = (json["expires_in"] as? Double) ?? (json["expires_in"] as? Int).map(Double.init) ?? 3600
        return Tokens(accessToken: access, expires: now.addingTimeInterval(lifetime - 60),
                      refreshToken: json["refresh_token"] as? String, email: (json["id_token"] as? String).flatMap(email(fromIDToken:)))
    }

    /// The address in an ID token. The token came straight from Google over TLS, so its signature is not checked.
    public static func email(fromIDToken token: String) -> String? {
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var payload = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while payload.count % 4 != 0 { payload += "=" }
        guard let data = Data(base64Encoded: payload),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        return json["email"] as? String
    }

    private static func form(_ url: URL, _ fields: [String: String]) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        request.httpBody = fields.sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")" }
            .joined(separator: "&").data(using: .utf8)
        return request
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

public enum GoogleCalendarError: LocalizedError, Equatable {
    case signIn(String)
    case signInExpired
    case request(String)

    public var errorDescription: String? {
        switch self {
        case .signIn(let reason), .request(let reason): return reason
        case .signInExpired: return "Google signed this account out. Sign in again to read its calendars."
        }
    }
}

/// The Google Calendar API answers, read into the shapes a meeting needs.
public enum GoogleCalendarAPI {
    static let base = "https://www.googleapis.com/calendar/v3"

    public static func calendarList(token: String) -> URLRequest {
        authorized(URL(string: base + "/users/me/calendarList?maxResults=250")!, token: token)
    }

    public static func events(calendar: String, from start: Date, to end: Date, token: String) -> URLRequest {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/@#")
        let path = calendar.addingPercentEncoding(withAllowedCharacters: allowed) ?? calendar
        var parts = URLComponents(string: base + "/calendars/\(path)/events")!
        let format = ISO8601DateFormatter()
        parts.queryItems = [URLQueryItem(name: "timeMin", value: format.string(from: start)),
                            URLQueryItem(name: "timeMax", value: format.string(from: end)),
                            URLQueryItem(name: "singleEvents", value: "true"),
                            URLQueryItem(name: "orderBy", value: "startTime"),
                            URLQueryItem(name: "maxResults", value: "50")]
        return authorized(parts.url!, token: token)
    }

    public static func calendars(from data: Data) throws -> [CalendarInfo] {
        let items = try object(data)["items"] as? [[String: Any]] ?? []
        return items.compactMap { item in
            guard let id = item["id"] as? String else { return nil }
            let title = item["summaryOverride"] as? String ?? item["summary"] as? String ?? id
            return CalendarInfo(id: id, title: title)
        }.sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
    }

    /// Events that took place or will; cancelled ones and ones the user declined are left out.
    public static func events(from data: Data, calendarID: String, calendarName: String, accountName: String) throws -> [CalendarEvent] {
        let items = try object(data)["items"] as? [[String: Any]] ?? []
        return items.compactMap { item in
            guard item["status"] as? String != "cancelled", let id = item["id"] as? String,
                  let (start, allDay) = time(item["start"]), let (end, _) = time(item["end"]) else { return nil }
            let people = item["attendees"] as? [[String: Any]] ?? []
            if people.contains(where: { $0["self"] as? Bool == true && $0["responseStatus"] as? String == "declined" }) { return nil }
            let attendees = people.filter { $0["resource"] as? Bool != true }.compactMap { person -> (name: String, email: String)? in
                let email = person["email"] as? String
                guard let name = (person["displayName"] as? String).flatMap({ $0.isEmpty ? nil : $0 }) ?? email else { return nil }
                return (name, email ?? "")
            }
            let entries = ((item["conferenceData"] as? [String: Any])?["entryPoints"] as? [[String: Any]] ?? [])
                .filter { $0["entryPointType"] as? String == "video" }.compactMap { $0["uri"] as? String }
            let link = JoinLink.find(in: [item["hangoutLink"] as? String] + entries
                                     + [item["location"] as? String, item["description"] as? String])
            return CalendarEvent(id: id + "@" + String(Int(start.timeIntervalSince1970)), title: item["summary"] as? String ?? "",
                                 start: start, end: end, isAllDay: allDay, attendees: attendees.map(\.name),
                                 attendeeEmails: attendees.map(\.email), joinURL: link?.url,
                                 calendarID: calendarID, calendarName: calendarName, accountName: accountName)
        }
    }

    /// Google's own error message, so a refusal reads as Google wrote it.
    public static func failure(_ data: Data, status: Int) -> GoogleCalendarError {
        let error = (try? object(data))?["error"] as? [String: Any]
        let message = error?["message"] as? String ?? "HTTP \(status)"
        return .request("Google Calendar refused the request: \(message)")
    }

    private static func time(_ value: Any?) -> (Date, Bool)? {
        guard let value = value as? [String: Any] else { return nil }
        if let stamp = value["dateTime"] as? String {
            let format = ISO8601DateFormatter()
            if let date = format.date(from: stamp) { return (date, false) }
            format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return format.date(from: stamp).map { ($0, false) }
        }
        if let day = value["date"] as? String {
            let format = DateFormatter()
            format.calendar = Calendar(identifier: .gregorian)
            format.locale = Locale(identifier: "en_US_POSIX")
            format.timeZone = .current
            format.dateFormat = "yyyy-MM-dd"
            return format.date(from: day).map { ($0, true) }
        }
        return nil
    }

    private static func object(_ data: Data) throws -> [String: Any] {
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw GoogleCalendarError.request("Google Calendar sent an answer Molanzi could not read.")
        }
        return json
    }

    private static func authorized(_ url: URL, token: String) -> URLRequest {
        var request = URLRequest(url: url)
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 15
        return request
    }
}

/// Where each Google account's refresh token is kept.
public protocol GoogleTokenStore {
    func token(for email: String) -> String?
    @discardableResult func save(_ token: String?, for email: String) -> Bool
}

/// Refresh tokens live in the login Keychain, one item per Google address.
public struct GoogleKeychain: GoogleTokenStore {
    static let service = "com.madappgang.molanzi.google"

    public init() {}

    private func query(_ email: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: Self.service, kSecAttrAccount as String: email]
    }

    public func token(for email: String) -> String? {
        var request = query(email)
        request[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    public func save(_ token: String?, for email: String) -> Bool {
        guard let token, !token.isEmpty else {
            let status = SecItemDelete(query(email) as CFDictionary)
            return status == errSecSuccess || status == errSecItemNotFound
        }
        let status = SecItemUpdate(query(email) as CFDictionary, [kSecValueData as String: Data(token.utf8)] as CFDictionary)
        guard status == errSecItemNotFound else { return status == errSecSuccess }
        var item = query(email)
        item[kSecValueData as String] = Data(token.utf8)
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }
}

/// The calendars of Google accounts the user signed in to inside Molanzi.
@MainActor
public final class GoogleCalendarSource {
    /// Opens Google's sign-in page and returns the redirect it ends on.
    public typealias Authorize = @MainActor (_ url: URL, _ callbackScheme: String) async throws -> URL
    public typealias Send = (URLRequest) async throws -> (Data, Int)

    public let clientID: String
    /// Signed-in addresses, in the order they were added.
    public private(set) var emails: [String]
    /// Accounts whose sign-in Google ended; they stay listed until signed in again or removed.
    public private(set) var expired: Set<String> = []
    private let authorize: Authorize
    private let send: Send
    private let tokens: GoogleTokenStore
    private let defaults: UserDefaults
    private var access: [String: GoogleOAuth.Tokens] = [:]
    private var calendarNames: [String: String] = [:]
    static let accountsKey = "googleCalendarAccounts"
    public static let idPrefix = "google:"

    public init(clientID: String, authorize: @escaping Authorize, send: Send? = nil,
                tokens: GoogleTokenStore = GoogleKeychain(), defaults: UserDefaults = .standard) {
        self.clientID = clientID
        self.authorize = authorize
        self.send = send ?? { request in
            let (data, response) = try await URLSession.shared.data(for: request)
            return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
        }
        self.tokens = tokens
        self.defaults = defaults
        emails = defaults.stringArray(forKey: Self.accountsKey) ?? []
    }

    /// Signs in to one more Google account, or again to one already listed. Returns its address.
    @discardableResult
    public func signIn(hint: String? = nil) async throws -> String {
        let verifier = GoogleOAuth.makeVerifier()
        let state = UUID().uuidString
        let url = GoogleOAuth.authorizationURL(clientID: clientID, verifier: verifier, state: state, loginHint: hint)
        let callback = try await authorize(url, GoogleOAuth.callbackScheme(clientID: clientID))
        let code = try GoogleOAuth.code(from: callback, state: state)
        let (data, status) = try await send(GoogleOAuth.codeExchange(clientID: clientID, code: code, verifier: verifier))
        let issued = try GoogleOAuth.tokens(from: data, status: status)
        guard let email = issued.email else { throw GoogleCalendarError.signIn("Google did not say which account signed in.") }
        guard let refresh = issued.refreshToken else { throw GoogleCalendarError.signIn("Google gave no lasting sign-in for \(email).") }
        guard tokens.save(refresh, for: email) else { throw GoogleCalendarError.signIn("The Keychain could not store the Google sign-in.") }
        access[email] = issued
        expired.remove(email)
        if !emails.contains(email) { emails.append(email) }
        defaults.set(emails, forKey: Self.accountsKey)
        return email
    }

    /// Forgets the account here and asks Google to end its sign-in.
    public func remove(_ email: String) async {
        let token = tokens.token(for: email)
        tokens.save(nil, for: email)
        access[email] = nil
        expired.remove(email)
        emails.removeAll { $0 == email }
        defaults.set(emails, forKey: Self.accountsKey)
        if let token { _ = try? await send(GoogleOAuth.revoke(token: token)) }
    }

    public static func calendarID(_ email: String, _ calendar: String) -> String { idPrefix + email + "/" + calendar }

    static func split(_ id: String) -> (email: String, calendar: String)? {
        guard id.hasPrefix(idPrefix) else { return nil }
        let rest = id.dropFirst(idPrefix.count)
        guard let slash = rest.firstIndex(of: "/") else { return nil }
        return (String(rest[..<slash]), String(rest[rest.index(after: slash)...]))
    }

    /// Every signed-in account with its calendars; an account Google signed out is listed without calendars.
    public func accounts() async -> (accounts: [CalendarAccount], errors: [String]) {
        var result: [CalendarAccount] = []
        var errors: [String] = []
        for email in emails {
            do {
                let (data, status) = try await authorized(email) { GoogleCalendarAPI.calendarList(token: $0) }
                guard status == 200 else { throw GoogleCalendarAPI.failure(data, status: status) }
                let calendars = try GoogleCalendarAPI.calendars(from: data).map { info in
                    let id = Self.calendarID(email, info.id)
                    calendarNames[id] = info.title
                    return CalendarInfo(id: id, title: info.title)
                }
                result.append(CalendarAccount(id: Self.idPrefix + email, name: email, calendars: calendars))
            } catch {
                result.append(CalendarAccount(id: Self.idPrefix + email, name: email, calendars: []))
                if error as? GoogleCalendarError != .signInExpired { errors.append("\(email): \(error.localizedDescription)") }
            }
        }
        return (result, errors)
    }

    /// Events of the chosen Google calendars; nil chooses every calendar of every account.
    public func events(from start: Date, to end: Date, calendars chosen: Set<String>?) async -> [CalendarEvent] {
        var ids: Set<String> = chosen?.filter { $0.hasPrefix(Self.idPrefix) } ?? []
        if chosen == nil {
            for email in emails where !expired.contains(email) {
                guard let (data, status) = try? await authorized(email, { GoogleCalendarAPI.calendarList(token: $0) }), status == 200,
                      let list = try? GoogleCalendarAPI.calendars(from: data) else { continue }
                for info in list {
                    calendarNames[Self.calendarID(email, info.id)] = info.title
                    ids.insert(Self.calendarID(email, info.id))
                }
            }
        }
        var events: [CalendarEvent] = []
        for id in ids.sorted() {
            guard let (email, calendar) = Self.split(id), emails.contains(email), !expired.contains(email),
                  let (data, status) = try? await authorized(email, { GoogleCalendarAPI.events(calendar: calendar, from: start, to: end, token: $0) }),
                  status == 200 else { continue }
            events += (try? GoogleCalendarAPI.events(from: data, calendarID: id, calendarName: calendarNames[id] ?? calendar,
                                                     accountName: email)) ?? []
        }
        return events
    }

    /// Sends a request with a fresh access token, refreshing it once when Google says it lapsed.
    private func authorized(_ email: String, _ make: (String) -> URLRequest) async throws -> (Data, Int) {
        var token = try await accessToken(email)
        var answer = try await send(make(token))
        if answer.1 == 401 {
            access[email] = nil
            token = try await accessToken(email)
            answer = try await send(make(token))
        }
        return answer
    }

    private func accessToken(_ email: String) async throws -> String {
        if let cached = access[email], cached.expires > Date() { return cached.accessToken }
        guard let refresh = tokens.token(for: email) else {
            expired.insert(email)
            throw GoogleCalendarError.signInExpired
        }
        do {
            let (data, status) = try await send(GoogleOAuth.refresh(clientID: clientID, refreshToken: refresh))
            let issued = try GoogleOAuth.tokens(from: data, status: status)
            access[email] = issued
            expired.remove(email)
            return issued.accessToken
        } catch GoogleCalendarError.signInExpired {
            expired.insert(email)
            throw GoogleCalendarError.signInExpired
        }
    }
}
