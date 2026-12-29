import XCTest
@testable import MolanziVoice

final class GoogleOAuthTests: XCTestCase {
    private let client = "123-abc.apps.googleusercontent.com"

    func testSignInPageAsksForReadOnlyCalendarsWithPKCEAndALastingSignIn() throws {
        let verifier = GoogleOAuth.makeVerifier()
        XCTAssertEqual(verifier.count, 43)
        XCTAssertNotEqual(verifier, GoogleOAuth.makeVerifier())
        let url = GoogleOAuth.authorizationURL(clientID: client, verifier: verifier, state: "s1", loginHint: "a@b.com")
        let items = Dictionary(uniqueKeysWithValues: (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [])
            .map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(url.host, "accounts.google.com")
        XCTAssertEqual(items["redirect_uri"], "com.googleusercontent.apps.123-abc:/oauth2redirect")
        XCTAssertEqual(items["code_challenge"], GoogleOAuth.challenge(for: verifier))
        XCTAssertEqual(items["code_challenge_method"], "S256")
        XCTAssertEqual(items["access_type"], "offline")
        XCTAssertEqual(items["login_hint"], "a@b.com")
        XCTAssertEqual(items["state"], "s1")
        XCTAssertTrue(items["scope"]?.contains("calendar.readonly") == true)
        XCTAssertFalse(items["scope"]?.contains("auth/calendar ") == true)
        XCTAssertEqual(GoogleOAuth.callbackScheme(clientID: client), "com.googleusercontent.apps.123-abc")
        // RFC 7636 appendix B.
        XCTAssertEqual(GoogleOAuth.challenge(for: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"), "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
    }

    func testTheRedirectYieldsTheCodeOnlyForThisSignIn() throws {
        let ok = URL(string: "com.googleusercontent.apps.123-abc:/oauth2redirect?state=s1&code=4/xyz")!
        XCTAssertEqual(try GoogleOAuth.code(from: ok, state: "s1"), "4/xyz")
        XCTAssertThrowsError(try GoogleOAuth.code(from: ok, state: "other"))
        let denied = URL(string: "com.googleusercontent.apps.123-abc:/oauth2redirect?error=access_denied&state=s1")!
        XCTAssertThrowsError(try GoogleOAuth.code(from: denied, state: "s1")) { error in
            XCTAssertEqual(error as? GoogleCalendarError, .signIn("Google sign-in was cancelled."))
        }
    }

    func testTokenAnswersGiveTheAccountAndAnEndedSignInIsRecognised() throws {
        let now = Date(timeIntervalSince1970: 1_000)
        let answer = #"{"access_token":"at","expires_in":3600,"refresh_token":"rt","id_token":"\#(idToken("me@example.com"))"}"#
        let tokens = try GoogleOAuth.tokens(from: Data(answer.utf8), status: 200, now: now)
        XCTAssertEqual(tokens.accessToken, "at")
        XCTAssertEqual(tokens.refreshToken, "rt")
        XCTAssertEqual(tokens.email, "me@example.com")
        XCTAssertEqual(tokens.expires, now.addingTimeInterval(3540))
        XCTAssertThrowsError(try GoogleOAuth.tokens(from: Data(#"{"error":"invalid_grant"}"#.utf8), status: 400)) { error in
            XCTAssertEqual(error as? GoogleCalendarError, .signInExpired)
        }
        let exchange = GoogleOAuth.codeExchange(clientID: client, code: "4/x y", verifier: "v")
        let body = String(data: exchange.httpBody ?? Data(), encoding: .utf8) ?? ""
        XCTAssertTrue(body.contains("code=4%2Fx%20y"))
        XCTAssertTrue(body.contains("code_verifier=v"))
        XCTAssertFalse(body.contains("client_secret"))
    }
}

final class GoogleCalendarAPITests: XCTestCase {
    func testCalendarListUsesTheUsersOwnNames() throws {
        let data = Data(#"{"items":[{"id":"work@x.com","summary":"Work"},{"id":"p","summary":"Team","summaryOverride":"Alpha"}]}"#.utf8)
        XCTAssertEqual(try GoogleCalendarAPI.calendars(from: data), [CalendarInfo(id: "p", title: "Alpha"), CalendarInfo(id: "work@x.com", title: "Work")])
    }

    func testEventsKeepMeetingsAndDropCancelledAndDeclinedOnes() throws {
        let json = """
        {"items":[
          {"id":"a","summary":"Sync","start":{"dateTime":"2026-12-06T10:00:00+11:00"},"end":{"dateTime":"2026-12-06T10:30:00+11:00"},
           "hangoutLink":"https://meet.google.com/abc-defg-hij",
           "attendees":[{"email":"me@x.com","self":true,"responseStatus":"accepted"},{"email":"ann@x.com","displayName":"Ann"},
                        {"email":"room@resource.calendar.google.com","resource":true},{"email":"bob@x.com"}]},
          {"id":"b","status":"cancelled","start":{"dateTime":"2026-12-06T11:00:00Z"},"end":{"dateTime":"2026-12-06T12:00:00Z"}},
          {"id":"c","summary":"Skip","start":{"dateTime":"2026-12-06T11:00:00Z"},"end":{"dateTime":"2026-12-06T12:00:00Z"},
           "attendees":[{"email":"me@x.com","self":true,"responseStatus":"declined"}]},
          {"id":"d","summary":"Holiday","start":{"date":"2026-12-07"},"end":{"date":"2026-12-08"}},
          {"id":"e","summary":"Zoom","start":{"dateTime":"2026-12-06T13:00:00.000Z"},"end":{"dateTime":"2026-12-06T14:00:00.000Z"},
           "conferenceData":{"entryPoints":[{"entryPointType":"phone","uri":"tel:+1"},{"entryPointType":"video","uri":"https://us02web.zoom.us/j/123"}]}}
        ]}
        """
        let events = try GoogleCalendarAPI.events(from: Data(json.utf8), calendarID: "google:me@x.com/p", calendarName: "Work", accountName: "me@x.com")
        XCTAssertEqual(events.map(\.title), ["Sync", "Holiday", "Zoom"])
        let sync = events[0]
        XCTAssertEqual(sync.start, ISO8601DateFormatter().date(from: "2026-12-05T23:00:00Z"))
        XCTAssertEqual(sync.attendees, ["me@x.com", "Ann", "bob@x.com"])
        XCTAssertEqual(sync.attendeeEmails, ["me@x.com", "ann@x.com", "bob@x.com"])
        XCTAssertEqual(sync.joinURL?.absoluteString, "https://meet.google.com/abc-defg-hij")
        XCTAssertEqual(sync.calendarID, "google:me@x.com/p")
        XCTAssertEqual(sync.accountName, "me@x.com")
        XCTAssertTrue(events[1].isAllDay)
        XCTAssertEqual(events[2].joinURL?.absoluteString, "https://us02web.zoom.us/j/123")
    }

    func testCalendarAddressesAreEscapedInThePath() {
        let request = GoogleCalendarAPI.events(calendar: "en.australian#holiday@group.v.calendar.google.com", from: Date(), to: Date(), token: "t")
        XCTAssertTrue(request.url?.absoluteString.contains("/calendars/en.australian%23holiday%40group.v.calendar.google.com/events?") == true)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer t")
    }
}

@MainActor
final class GoogleCalendarSourceTests: XCTestCase {
    private final class Tokens: GoogleTokenStore {
        var saved: [String: String] = [:]
        func token(for email: String) -> String? { saved[email] }
        func save(_ token: String?, for email: String) -> Bool { saved[email] = token; return true }
    }

    /// Answers like Google: the token endpoint, the calendar list and events.
    private final class Google {
        var requests: [URLRequest] = []
        var refreshAnswer = (#"{"access_token":"fresh","expires_in":3600}"#, 200)
        var rejectFirstListWith401 = false

        func send(_ request: URLRequest) -> (Data, Int) {
            requests.append(request)
            let url = request.url!.absoluteString
            let body = String(data: request.httpBody ?? Data(), encoding: .utf8) ?? ""
            if url.contains("/token"), body.contains("authorization_code") {
                return (Data(#"{"access_token":"first","expires_in":3600,"refresh_token":"rt","id_token":"\#(idToken("me@x.com"))"}"#.utf8), 200)
            }
            if url.contains("/token") { return (Data(refreshAnswer.0.utf8), refreshAnswer.1) }
            if url.contains("/revoke") { return (Data(), 200) }
            if url.contains("calendarList") {
                if rejectFirstListWith401 { rejectFirstListWith401 = false; return (Data(), 401) }
                return (Data(#"{"items":[{"id":"me@x.com","summary":"Me"}]}"#.utf8), 200)
            }
            let start = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-60))
            let end = ISO8601DateFormatter().string(from: Date().addingTimeInterval(1800))
            return (Data(#"{"items":[{"id":"m","summary":"Standup","start":{"dateTime":"\#(start)"},"end":{"dateTime":"\#(end)"}}]}"#.utf8), 200)
        }
    }

    private func source(_ google: Google, _ tokens: Tokens, _ defaults: UserDefaults) -> GoogleCalendarSource {
        GoogleCalendarSource(clientID: "123-abc.apps.googleusercontent.com", authorize: { url, scheme in
            let state = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "state" }?.value ?? ""
            return URL(string: "\(scheme):/oauth2redirect?state=\(state)&code=c")!
        }, send: { google.send($0) }, tokens: tokens, defaults: defaults)
    }

    private func defaults() -> UserDefaults {
        let suite = "google-calendars-\(UUID().uuidString)"
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        return UserDefaults(suiteName: suite)!
    }

    func testSigningInKeepsTheAccountAndItsCalendarsAreRead() async throws {
        let google = Google(), tokens = Tokens(), store = defaults()
        let calendars = source(google, tokens, store)
        let email = try await calendars.signIn()
        XCTAssertEqual(email, "me@x.com")
        XCTAssertEqual(tokens.saved["me@x.com"], "rt")
        XCTAssertEqual(source(google, tokens, store).emails, ["me@x.com"])
        let (accounts, errors) = await calendars.accounts()
        XCTAssertEqual(errors, [])
        XCTAssertEqual(accounts, [CalendarAccount(id: "google:me@x.com", name: "me@x.com",
                                                  calendars: [CalendarInfo(id: "google:me@x.com/me@x.com", title: "Me")])])
        let events = await calendars.events(from: Date(), to: Date() + 300, calendars: nil)
        XCTAssertEqual(events.map(\.title), ["Standup"])
        XCTAssertEqual(events.first?.calendarName, "Me")
        // A Mac calendar in the choice is not sent to Google.
        let none = await calendars.events(from: Date(), to: Date() + 300, calendars: ["mac-calendar"])
        XCTAssertEqual(none, [])
    }

    func testALapsedTokenIsRefreshedAndAnEndedSignInIsShown() async throws {
        let google = Google(), tokens = Tokens(), store = defaults()
        let calendars = source(google, tokens, store)
        try await calendars.signIn()
        google.rejectFirstListWith401 = true
        let (accounts, _) = await calendars.accounts()
        XCTAssertEqual(accounts.first?.calendars.count, 1)
        XCTAssertTrue(google.requests.contains { String(data: $0.httpBody ?? Data(), encoding: .utf8)?.contains("grant_type=refresh_token") == true })

        // After a restart, Google refuses the stored sign-in.
        google.refreshAnswer = (#"{"error":"invalid_grant"}"#, 400)
        let restarted = source(google, tokens, store)
        let (listed, errors) = await restarted.accounts()
        XCTAssertEqual(listed.map(\.name), ["me@x.com"])
        XCTAssertEqual(listed.first?.calendars, [])
        XCTAssertEqual(errors, [])
        XCTAssertEqual(restarted.expired, ["me@x.com"])
    }

    func testRemovingAnAccountForgetsItAndEndsItsSignInAtGoogle() async throws {
        let google = Google(), tokens = Tokens(), store = defaults()
        let calendars = source(google, tokens, store)
        try await calendars.signIn()
        await calendars.remove("me@x.com")
        XCTAssertEqual(calendars.emails, [])
        XCTAssertNil(tokens.saved["me@x.com"])
        XCTAssertTrue(google.requests.last?.url?.absoluteString.contains("/revoke") == true)
    }

    func testMeetingsMatchEventsFromGoogleWithoutMacCalendarAccess() async throws {
        final class NoMac: CalendarSource {
            var onChange: (() -> Void)?
            var access: CalendarAccess { .denied }
            func requestAccess() async throws -> Bool { false }
            func accounts() async throws -> [CalendarAccount] { [] }
            func events(from start: Date, to end: Date, calendars: Set<String>?) async throws -> [CalendarEvent] { XCTFail(); return [] }
        }
        let google = Google(), tokens = Tokens(), store = defaults()
        let calendars = MeetingCalendars(source: NoMac(), google: source(google, tokens, store), defaults: store)
        await calendars.signInToGoogle()
        XCTAssertNil(calendars.error)
        XCTAssertTrue(calendars.hasGoogleAccounts)
        XCTAssertEqual(calendars.accounts.map(\.name), ["me@x.com"])
        let event = await calendars.event()
        XCTAssertEqual(event?.title, "Standup")
        // A calendar left out of the choice is not read.
        calendars.chosen = []
        let none = await calendars.event()
        XCTAssertNil(none)
        await calendars.removeGoogle("me@x.com")
        XCTAssertEqual(calendars.accounts, [])
    }
}

/// An unsigned ID token carrying only an address.
private func idToken(_ email: String) -> String {
    let payload = Data(#"{"email":"\#(email)"}"#.utf8).base64EncodedString()
        .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    return "e30." + payload + ".sig"
}
