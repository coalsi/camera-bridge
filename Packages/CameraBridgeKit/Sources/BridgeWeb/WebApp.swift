import BridgeEngine
import BridgeSupport
import CameraAdapters
import Foundation
import Synchronization

/// How the web interface runs (the daemon fills it from its flags).
public struct WebConfiguration: Sendable {
    /// The bridge's data directory (the web interface keeps `web/auth.json` in it).
    public var dataDirectory: URL
    /// The interface's files; nil serves only the API.
    public var staticDirectory: URL?
    public var port: UInt16
    /// Listen on 127.0.0.1 only (development and tests).
    public var loopbackOnly: Bool
    /// Host names (besides IP addresses, `localhost`, `*.local`, `*.home.arpa` and names without a dot) that may be used in the address.
    public var allowedHosts: [String]
    /// When set, first-run setup asks for it (the image prints it on the console), so a stranger on the network cannot take over a new bridge.
    public var setupToken: String?
    public var product: String
    public var version: String
    public var build: String
    public var passwordIterations: Int
    /// Add `Secure` to the session cookie (when a TLS front end is in use).
    public var secureCookies: Bool
    /// How often the event stream looks at the bridge while somebody listens.
    public var eventInterval: Duration
    /// How often the live preview takes a picture.
    public var liveFrameInterval: Duration
    public var maximumLiveStreams: Int
    public var maximumEventStreams: Int
    /// A preview ends after this long; the page starts it again while it is open.
    public var liveLifetime: Duration
    /// List the demo camera (a test pattern) among the camera types.
    public var offersDemoCamera: Bool
    /// How the Wyze plugin reaches Wyze's servers (tests give a fake); nil: the real servers.
    public var wyzeTransport: (any WyzeTransport)? = nil
    /// The neighbour table the Wyze plugin reads (tests give a fixed one); nil: the system's.
    public var wyzeNeighborTable: (@Sendable () -> String?)? = nil
    /// How the eufy plugin reaches its helper (tests give a fake); nil: the real `eufy-bridge` (`EufyBridge.shared`).
    public var eufyBridge: (any EufyBridgeCalling)? = nil
    public var diagnosticsContext: @Sendable (_ launched: Date) -> DiagnosticsContext
    public var limits: HTTPServer.Limits
    /// Where recordings may be stored (the box: its one built-in location); empty offers none, and no folder can then be chosen from the page.
    public var archiveLocations: [ArchiveLocation]
    /// Archive requests (fragment, init, keyframe, activity) served at once, in all and per peer address; the next gets `429 busy`.
    public var maximumArchiveReads: Int
    public var maximumArchiveReadsPerAddress: Int
    /// The largest media answer: a fragment is at most 16 MiB (`ArchiveConstants.fragmentMaximumBytes`); a bigger one is `502 unreadable`.
    public var maximumSegmentBytes: Int
    /// How often a paired device's live view checks that the device is still added: one removed while it watches loses its picture within this long.
    /// Never more often than every 100 ms (a smaller value counts as 100 ms).
    public var viewerRecheckInterval: Duration
    /// Announces the bridge to Apple TVs and iPhones as `_camera-bridge._tcp` (`ViewerAnnouncer`) through this advertiser. nil announces nothing: the default, and
    /// what development runs, the Mac and the tests keep.
    public var viewerAdvertiser: (any ServiceAdvertiser)? = nil
    /// The box's network as Away from home reads it (its global IPv6 addresses and own networks). nil where there is none: the Mac and the tests that do not
    /// need it.
    public var awayNetwork: (any AwayNetwork)? = nil
    /// The time of day (where a recorded HLS range ends at most); tests move it.
    public var now: @Sendable () -> Date = { Date() }
    /// A clock nobody sets, for what expires and how long something has been idle (HLS tickets, an HLS packager); tests move it.
    public var uptime: @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
    /// How long a request for a camera's first HLS playlist waits for three finished segments before it is answered 503 (the master: 200 if one is out).
    /// Under AVPlayer's own 20 s for a playlist, past which the item fails without an answer (CoreMediaErrorDomain -12884).
    public var hlsFirstPlaylistWait: Duration = .seconds(18)
    /// The Camera Bridge website whose box API (`/api/v1/box/`) the secure address and Away from home call: scheme, host and port. nil, the
    /// default: https://www.camera-bridge.app (`BoxClient.defaultBase`). Only a test VM's stand-in sets it (`DaemonOptions.testWebsite`).
    public var website: URL? = nil

    public init(dataDirectory: URL, staticDirectory: URL? = nil, port: UInt16 = 80, loopbackOnly: Bool = false, allowedHosts: [String] = [],
                setupToken: String? = nil, product: String = "Camera Bridge OS", version: String = "0.1", build: String = "development",
                passwordIterations: Int = AuthStore.defaultIterations, secureCookies: Bool = false) {
        self.dataDirectory = dataDirectory
        self.staticDirectory = staticDirectory
        self.port = port
        self.loopbackOnly = loopbackOnly
        self.allowedHosts = allowedHosts
        self.setupToken = setupToken
        self.product = product
        self.version = version
        self.build = build
        self.passwordIterations = passwordIterations
        self.secureCookies = secureCookies
        eventInterval = .milliseconds(500)
        liveFrameInterval = .milliseconds(700)
        maximumLiveStreams = 16
        maximumEventStreams = 64
        liveLifetime = .seconds(900)
        offersDemoCamera = true
        limits = HTTPServer.Limits()
        archiveLocations = []
        maximumArchiveReads = 24
        maximumArchiveReadsPerAddress = 16
        maximumSegmentBytes = 16 * 1_048_576
        viewerRecheckInterval = .seconds(5)
        diagnosticsContext = { launched in
            var context = DiagnosticsContext.current(appVersion: version, appBuild: build, macModel: "unknown", launched: launched)
            context.appName = product
            return context
        }
    }
}

/// What a handler sees of its request.
struct RequestContext: Sendable {
    var request: HTTPRequest
    var params: [String: String]
    var session: AuthStore.Session?
    var sessionToken: String?
    /// The paired device whose key opened a `viewer` route; nil for a browser (a request with a key has no session, whatever cookie it sent).
    var viewer: AuthStore.ViewerInfo?

    func uuid(_ name: String) throws -> UUID {
        guard let text = params[name], let id = UUID(uuidString: text) else { throw APIError.notFound("There is no camera with this identifier.") }
        return id
    }
}

/// A problem the API answers with: a status, a short code for the page's code and a sentence for the person.
struct APIError: Error {
    var status: Int
    var code: String
    var message: String
    var field: String?
    var headers: [(String, String)] = []

    static func badRequest(_ message: String, field: String? = nil) -> APIError {
        APIError(status: 400, code: "invalid", message: message, field: field)
    }

    static func notFound(_ message: String = "That doesn’t exist.") -> APIError {
        APIError(status: 404, code: "not_found", message: message)
    }

    static func conflict(_ code: String, _ message: String) -> APIError {
        APIError(status: 409, code: code, message: message)
    }

    static func unavailable(_ message: String) -> APIError {
        APIError(status: 503, code: "unavailable", message: message)
    }
}

/// `{error, code, message, field?}`: `error` and `code` are the same short code (`code` is the name a page may look for first), `message`
/// the sentence for the person, `field` the input it is about.
private struct ErrorBody: Encodable {
    var error: String
    var code: String
    var message: String
    var field: String?
}

extension HTTPResponse {
    /// A JSON answer (`Cache-Control: no-store`: the API's answers are never kept).
    static func json<T: Encodable>(_ value: T, status: Int = 200) -> HTTPResponse {
        let data = (try? JSONEncoder.iso.encode(value)) ?? Data("null".utf8)
        var response = HTTPResponse(status: status, contentType: "application/json; charset=utf-8", data: data)
        response.headers["Cache-Control"] = "no-store"
        return response
    }

    static func error(_ error: APIError) -> HTTPResponse {
        var response = json(ErrorBody(error: error.code, code: error.code, message: error.message, field: error.field), status: error.status)
        for (name, value) in error.headers { response.headers.add(name, value) }   // added: two `Set-Cookie` lines both stay
        return response
    }
}

/// The web interface: the API under `/api/v1` and the interface's files, as a function from request to response. `WebService` puts it
/// behind an `HTTPServer`; tests call `handle` directly or over a loopback socket.
///
/// Security, in the order a request meets it:
/// 1. **Host header.** Only an IP address, `localhost`, a `.local` or `.home.arpa` name, a name without a dot, or a name in
///    `allowedHosts` is served, so a web page on the internet cannot reach the bridge through the visitor's browser by pointing a
///    name of its own at the bridge's address (DNS rebinding).
/// 2. **Setup.** Until the administrator's password exists, the API answers only the status, the session probe and setup itself.
/// 3. **Session.** Every other API call needs the session cookie (256 random bits, `HttpOnly`, `SameSite=Strict`): `cb_session`, and over
///    HTTPS `__Host-cb_session` (a sibling name under camera-bridge.app cannot set a `__Host-` cookie, so it cannot shadow it; a browser
///    that signed in over HTTPS before has `cb_session`, which is still read and moved to the new name on its next request).
///    The fifteen `viewer` routes (`Route.Access.viewer`: live and recorded video, pictures, `GET viewer`, moving a camera and an iPhone's Away from home tunnel) also take a
///    paired device's key (an Apple TV's, an iPhone's), as `Authorization: Bearer <key>`. A key that is there decides alone: a wrong, expired or removed one is
///    `401 viewer_key`, even beside a valid cookie. A key in the address (`token=`, `access_token=`) is refused even with a good header,
///    and every other route never looks at one.
/// 4. **Cross-site requests.** A request that changes anything must have an `Origin` (or `Sec-Fetch-Site`) of this same site, and a
///    signed-in one must carry the session's `X-CSRF-Token` (a device's key needs none: unlike a cookie, no browser sends it by itself); a body
///    must be `application/json`.
/// 5. **Headers on every answer.** A strict Content-Security-Policy (own files only), `nosniff`, no referrer, no framing, no
///    cross-origin reads; API answers are `no-store`.
public final class WebApp: Sendable {
    static let cookieName = "cb_session"
    /// The session cookie's name over HTTPS: a cookie with the `__Host-` prefix must be `Secure`, `Path=/` and without `Domain`.
    static let secureCookieName = "__Host-cb_session"

    let configuration: WebConfiguration
    let backend: any BridgeBackend
    let system: any SystemControlling
    let auth: AuthStore
    let logs: LogFeed
    let hub: EventHub
    /// Everything that was a notice, kept in the data directory (`NotificationLog`).
    let notifications: NotificationLog
    let files: StaticFiles
    let launched: Date
    let log = Log(category: "web")
    private let streams = Mutex(StreamCounts())
    let nestSignIns = Mutex<[String: NestSignIn]>([:])
    /// The Wyze plugin (`Plugins/WyzePlugin.swift`).
    let wyze: WyzePlugin
    /// The eufy plugin (`Plugins/EufyPlugin.swift`).
    let eufy: EufyPlugin
    /// What the NVR routes remember between requests (`WebApp+NVR.swift`): admission counters, per-file playback information, folder checks.
    let archiveState = ArchiveWebState()
    /// The tickets HLS files are fetched with (`WebApp+HLS.swift`), in memory only.
    let hlsTickets = HLSTickets()
    /// The running live HLS packagers (`HLS/HLSLivePackager.swift`).
    let hlsPackagers = HLSLivePackagers()
    /// The secure address (`SecureAddress/`): the box's HTTPS name, its certificate and the redirect to it.
    let secureAddress: SecureAddressService
    /// Away from home (`Away/`): the devices that reach the box from outside through its WireGuard tunnel.
    let away: AwayService
    /// Announces the bridge to Apple TVs; nil without a `WebConfiguration.viewerAdvertiser`.
    let announcer: ViewerAnnouncer?
    /// The task that gathers what is announced and hands it to the announcer, from `startAnnouncing` until it is done or `stopAnnouncing`.
    private let announcing = Mutex<Task<Void, Never>?>(nil)

    struct StreamCounts {
        var live = 0
        var events = 0
    }

    public convenience init(configuration: WebConfiguration, backend: any BridgeBackend, system: any SystemControlling, logs: LogFeed, auth: AuthStore? = nil) {
        self.init(configuration: configuration, backend: backend, system: system, logs: logs, auth: auth, secureAddress: nil)
    }

    init(configuration: WebConfiguration, backend: any BridgeBackend, system: any SystemControlling, logs: LogFeed, auth: AuthStore?, secureAddress: SecureAddressService?,
         away: AwayService? = nil) {
        // Locals first: the Away from home service needs both, and `self` can't be read before every property is set.
        let auth = auth ?? AuthStore(directory: configuration.dataDirectory, iterations: configuration.passwordIterations)
        let secureAddress = secureAddress ?? SecureAddressService(backend: backend, system: system, directory: configuration.dataDirectory,
                                                                  client: configuration.website.map { BoxClient(base: BoxClient.apiBase(website: $0)) })
        self.secureAddress = secureAddress
        self.auth = auth
        // The tunnel's subnet avoids the /16 of every camera, so the route to a camera is never taken by the tunnel.
        self.away = away ?? AwayService(system: system, secureAddress: secureAddress, auth: auth, network: configuration.awayNetwork,
                                        directory: configuration.dataDirectory,
                                        cameraAddresses: { await backend.overview().configurations.map(\.endpoint.host) }, now: configuration.now)
        announcer = configuration.viewerAdvertiser.map { ViewerAnnouncer(advertiser: $0) }
        self.configuration = configuration
        self.backend = backend
        self.system = system
        self.logs = logs
        notifications = NotificationLog(directory: configuration.dataDirectory)
        Self.clearClipWork(dataDirectory: configuration.dataDirectory)
        hub = EventHub(backend: backend, interval: configuration.eventInterval, notifications: notifications)
        files = StaticFiles(directory: configuration.staticDirectory)
        launched = Date()
        wyze = WyzePlugin(backend: backend, cloud: configuration.wyzeTransport.map { WyzeCloud(transport: $0) } ?? WyzeCloud(),
                          neighbors: configuration.wyzeNeighborTable ?? { NeighborTable.read() })
        eufy = EufyPlugin(backend: backend, bridge: configuration.eufyBridge ?? EufyBridge.shared)
    }

    func startEvents() {
        hub.start()
        let wyze = wyze, eufy = eufy, secureAddress = secureAddress, away = away
        Task { await secureAddress.start() }
        Task { await away.start() }
        Task { await wyze.start() }
        Task { await eufy.start() }
    }

    func stopEvents() {
        hub.stop()
        let (secureAddress, hlsPackagers, away) = (secureAddress, hlsPackagers, away)
        Task { await secureAddress.stop() }
        Task { await away.stop() }
        Task { await hlsPackagers.stopAll() }
    }

    /// Announces the bridge to Apple TVs on `port`, the port the web interface listens on. Returns at once: a task asks for the box's identity (made
    /// the first time it is asked for), name and version and hands them to the announcer, which registers and tries again on its own, so announcing
    /// never delays the start. Nothing without a `WebConfiguration.viewerAdvertiser`.
    func startAnnouncing(port: UInt16) {
        guard let announcer else { return }
        let (auth, system) = (auth, system)
        let task = Task {
            let id = await auth.bridgeID()
            let version = await system.info().version
            let name = await auth.bridgeName
            guard !Task.isCancelled else { return }
            await announcer.start(ViewerAnnouncer.Announcement(id: id, name: name, version: version, port: port))
            // A name saved while this task was asking found nothing announced to rename (`patchSettings`, `setup`): look at it again.
            await announcer.rename(to: await auth.bridgeName)
        }
        announcing.withLock { previous in
            previous?.cancel()
            previous = task
        }
    }

    /// Withdraws the announcement and ends its retries. The task that gathers what to announce is ended first, so one still at it cannot start
    /// the announcement after this.
    func stopAnnouncing() async {
        let task = announcing.withLock { task -> Task<Void, Never>? in
            defer { task = nil }
            return task
        }
        task?.cancel()
        await task?.value
        await announcer?.stop()
    }

    // MARK: Stream slots

    func takeLiveSlot() -> Bool {
        streams.withLock { counts in
            guard counts.live < configuration.maximumLiveStreams else { return false }
            counts.live += 1
            return true
        }
    }

    func releaseLiveSlot() {
        streams.withLock { $0.live = max(0, $0.live - 1) }
    }

    func takeEventSlot() -> Bool {
        streams.withLock { counts in
            guard counts.events < configuration.maximumEventStreams else { return false }
            counts.events += 1
            return true
        }
    }

    func releaseEventSlot() {
        streams.withLock { $0.events = max(0, $0.events - 1) }
    }

    // MARK: Handling

    public func handle(_ request: HTTPRequest) async -> HTTPResponse {
        let request = SecureAddressRules.normalized(request)
        var response = await dispatch(request)
        Self.addSecurityHeaders(to: &response, isAPI: request.path.hasPrefix("/api/"))
        // A path under hls/ holds a live ticket: never logged.
        let shown = request.path.hasPrefix("/api/v1/hls/") ? "/api/v1/hls/…" : request.path
        log.debug("\(request.method) \(shown) -> \(response.status)")
        return response
    }

    private func dispatch(_ request: HTTPRequest) async -> HTTPResponse {
        let secure = secureAddress.snapshot.current
        // The hotspot's status is a file read on the box: asked only for a request the redirect would otherwise send on.
        if let target = SecureAddressRules.redirectTarget(for: request, host: secure.host, enabled: secure.redirect, certificateValid: secure.certificateValid,
                                                          hotspotOpen: self.system.setupHotspot() != nil) {
            var response = HTTPResponse.text("", status: 302)
            response.headers["Location"] = target
            response.headers["Cache-Control"] = "no-store"
            return response
        }
        // The box's own secure name is allowed besides the usual ones (and only that one, never a pattern).
        let extraHosts = secure.host.map { configuration.allowedHosts + [$0] } ?? configuration.allowedHosts
        guard Self.hostAllowed(request, extra: extraHosts) else {
            // While the setup hotspot is open every name points at the box: a phone that checks for a captive portal is sent to the setup page.
            if let hotspot = system.setupHotspot() { return Self.captiveRedirect(to: hotspot) }
            return .text("Unrecognised host name. Use the bridge’s IP address or its .local name.\n", status: 421)
        }
        let path = request.path
        guard path == "/api" || path.hasPrefix("/api/") else { return files.response(for: request) }
        do {
            return try await api(request)
        } catch let error as APIError {
            return .error(error)
        } catch let error as DecodingError {
            return .error(Self.badRequest(for: error))
        } catch let problem as SetupProblem {
            return .error(.badRequest(problem.message, field: problem.field))
        } catch {
            log.error("\(request.method) \(path) failed: \(ErrorText.logDescription(error))")
            return .error(APIError(status: 500, code: "internal", message: ErrorText.describe(error)))
        }
    }

    // MARK: API dispatch

    private func api(_ request: HTTPRequest) async throws -> HTTPResponse {
        let segments = request.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard segments.count >= 2, segments[0] == "api", segments[1] == "v1" else { throw APIError.notFound("This address isn’t part of the API.") }
        let route: Route, params: [String: String]
        switch Router.match(method: request.method == "HEAD" ? "GET" : request.method, segments: Array(segments.dropFirst(2)), routes: Self.routes) {
        case .found(let found, let matched):
            (route, params) = (found, matched)
        case .methodNotAllowed(let allowed):
            throw APIError(status: 405, code: "method_not_allowed", message: "That isn’t possible here.", headers: [("Allow", allowed.joined(separator: ", "))])
        case .notFound:
            throw APIError.notFound("This address isn’t part of the API.")
        }
        let unsafe = !["GET", "HEAD"].contains(request.method)
        if unsafe {
            guard Self.originAllowed(request, secure: request.isSecure || configuration.secureCookies) else {
                throw APIError(status: 403, code: "cross_origin", message: "This request came from another site, so it was refused.")
            }
            if !request.body.isEmpty {
                let type = (request.headers["Content-Type"] ?? "").lowercased()
                guard type.hasPrefix("application/json") else {
                    throw APIError(status: 415, code: "unsupported_media_type", message: "Send JSON with Content-Type: application/json.")
                }
            }
        }
        var context = RequestContext(request: request, params: params)
        let configured = await auth.isConfigured
        var movesCookie = false
        let cookies = request.cookies
        for (name, legacy) in [(Self.secureCookieName, false), (Self.cookieName, true)] {
            guard let token = cookies[name], let session = await auth.session(token: token) else { continue }
            context.session = session
            context.sessionToken = token
            movesCookie = legacy && request.isSecure
            break
        }
        switch route.access {
        case .open:
            break
        case .session:
            try requireSession(context, unsafe: unsafe, configured: configured)
        case .viewer:
            if request.query.contains(where: { Self.addressTokenNames.contains($0.name) }) { throw Self.keyInTheAddress }
            if let key = Self.bearerToken(in: request) {
                // The key decides alone, whatever cookie came with it: the request is the TV's, with no session and no cookie to move.
                guard let viewer = await auth.viewer(token: key, address: request.remoteAddress) else { throw Self.viewerKeyRefused }
                context.viewer = viewer
                context.session = nil
                context.sessionToken = nil
                movesCookie = false
            } else {
                try requireSession(context, unsafe: unsafe, configured: configured)
            }
        }
        var response = try await route.handler(self, context)
        // A browser signed in over HTTPS before `__Host-cb_session` existed: the same session under the new name, the old name cleared.
        if movesCookie, let token = context.sessionToken, response.headers.values(for: "Set-Cookie").isEmpty {
            response.headers.add("Set-Cookie", sessionCookie(token: token, secure: true))
            response.headers.add("Set-Cookie", Self.clearedCookie(named: Self.cookieName))
        }
        return response
    }

    /// What a `session` route asks of a request, and a `viewer` route of one without a key: a password exists, the session cookie is good,
    /// and a request that changes something carries the session's CSRF token.
    private func requireSession(_ context: RequestContext, unsafe: Bool, configured: Bool) throws {
        guard configured else { throw APIError(status: 403, code: "setup_required", message: "Set the administrator password first.") }
        guard let session = context.session else {
            throw APIError(status: 401, code: "unauthorized", message: "Sign in to continue.", headers: Self.clearedCookies().map { ("Set-Cookie", $0) })
        }
        if unsafe {
            guard let presented = context.request.headers["X-CSRF-Token"], Secrets.constantTimeEqual(presented, session.csrfToken) else {
                throw APIError(status: 403, code: "csrf", message: "This page is out of date. Reload it and try again.")
            }
        }
    }

    // MARK: Paired devices' keys

    /// The query names a key might be put under, refused on the viewer routes (an address ends up in logs and histories).
    static let addressTokenNames: Set<String> = ["token", "access_token"]

    static let keyInTheAddress = APIError.badRequest("Send the key in the Authorization header (Bearer), never in the address.", field: "token")

    /// A key that opens nothing: a wrong one, one unused for a year, or a removed TV's. No cookie is cleared with it.
    static let viewerKeyRefused = APIError(status: 401, code: "viewer_key", message: "This device was removed from Camera Bridge. Pair it again.",
                                           headers: [("WWW-Authenticate", "Bearer")])

    // MARK: Cookies

    /// `__Host-cb_session` with `Secure` over HTTPS, `cb_session` on plain HTTP (where a browser keeps no `Secure` cookie).
    func sessionCookie(token: String, secure: Bool) -> String {
        let secure = secure || configuration.secureCookies
        return "\(secure ? Self.secureCookieName : Self.cookieName)=\(token); Path=/; HttpOnly; SameSite=Strict; Max-Age=\(Int(AuthStore.absoluteLifetime))"
            + (secure ? "; Secure" : "")
    }

    /// Clears the cookie `name` (the `__Host-` one needs `Secure`, or the browser ignores the line).
    static func clearedCookie(named name: String = cookieName) -> String {
        "\(name)=; Path=/; HttpOnly; SameSite=Strict; Max-Age=0" + (name == secureCookieName ? "; Secure" : "")
    }

    /// Both names cleared: signing out, or a session that is gone.
    static func clearedCookies() -> [String] {
        [clearedCookie(named: cookieName), clearedCookie(named: secureCookieName)]
    }

    // MARK: Request checks

    /// The token of `Authorization: Bearer <token>` ("Bearer" in any case, the token trimmed); nil without that header or with nothing in it.
    /// `GET monitor` reads its token this way, and the viewer routes a paired device's key.
    static func bearerToken(in request: HTTPRequest) -> String? {
        guard let header = request.headers["Authorization"], header.prefix(7).lowercased() == "bearer " else { return nil }
        let token = header.dropFirst(7).trimmingCharacters(in: .whitespaces)
        return token.isEmpty ? nil : token
    }

    /// Whether the address in the `Host` header may reach the bridge (see the type's documentation).
    static func hostAllowed(_ request: HTTPRequest, extra: [String]) -> Bool {
        guard let name = request.hostName?.lowercased(), !name.isEmpty else { return request.version == "HTTP/1.0" }
        if extra.contains(where: { $0.lowercased() == name }) { return true }
        if name == "localhost" || name.hasSuffix(".local") || name.hasSuffix(".local.") || name.hasSuffix(".home.arpa") { return true }
        if name.contains(":") { return name.allSatisfy { $0.isHexDigit || $0 == ":" || $0 == "." || $0 == "%" || $0.isLetter } }   // IPv6
        let parts = name.split(separator: ".", omittingEmptySubsequences: false)
        if parts.count == 4, parts.allSatisfy({ Int($0).map { (0...255).contains($0) } ?? false }) { return true }   // IPv4
        if !name.contains(".") { return name.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" } }   // a name on the local network
        return false
    }

    /// A request that changes something must come from this site: its `Origin` names the host it was sent to, or (no Origin) the
    /// browser says it is same-origin; a client that is no browser sends neither.
    static func originAllowed(_ request: HTTPRequest, secure: Bool = false) -> Bool {
        if let origin = request.headers["Origin"] {
            guard let range = origin.range(of: "://"), let host = request.headers["Host"],
                  origin[..<range.lowerBound].lowercased() == (secure ? "https" : "http") else { return false }
            return authority(String(origin[range.upperBound...])) == authority(host)
        }
        if let site = request.headers["Sec-Fetch-Site"]?.lowercased() { return site == "same-origin" || site == "none" }
        return true
    }

    private static func authority(_ text: String) -> String {
        var value = text.lowercased().trimmingCharacters(in: .whitespaces)
        if value.hasSuffix(":80") { value.removeLast(3) }
        return value
    }

    static func addSecurityHeaders(to response: inout HTTPResponse, isAPI: Bool) {
        // `media-src 'self' blob:` is the one directive the NVR adds: the player's MediaSource object URL is a blob. Nothing else is widened.
        response.headers["Content-Security-Policy"] = "default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self' data:; media-src 'self' blob:; "
            + "connect-src 'self'; font-src 'self'; manifest-src 'self'; base-uri 'none'; form-action 'self'; frame-ancestors 'none'"
        response.headers["X-Content-Type-Options"] = "nosniff"
        response.headers["X-Frame-Options"] = "DENY"
        response.headers["Referrer-Policy"] = "no-referrer"
        response.headers["Cross-Origin-Opener-Policy"] = "same-origin"
        response.headers["Cross-Origin-Resource-Policy"] = "same-origin"
        // The page may ask the browser where it is (Sky Watcher's "Use this browser's location", for the box's own pages only); the rest stay off.
        response.headers["Permissions-Policy"] = "camera=(), microphone=(), geolocation=(self), payment=(), usb=()"
        if isAPI, response.headers["Cache-Control"] == nil { response.headers["Cache-Control"] = "no-store" }
    }

    /// A decoding error as the sentence the page shows, without quoting what was sent.
    static func badRequest(for error: DecodingError) -> APIError {
        func name(_ path: [any CodingKey]) -> String? {
            let text = path.map(\.stringValue).filter { !$0.isEmpty }.joined(separator: ".")
            return text.isEmpty ? nil : text
        }
        switch error {
        case .keyNotFound(let key, _):
            return .badRequest("“\(key.stringValue)” is missing.", field: key.stringValue)
        case .typeMismatch(_, let context), .valueNotFound(_, let context):
            let field = name(context.codingPath)
            return .badRequest(field.map { "“\($0)” has the wrong kind of value." } ?? "The request isn’t what was expected.", field: field)
        case .dataCorrupted(let context):
            let field = name(context.codingPath)
            return .badRequest(field.map { "“\($0)” isn’t one of the allowed values." } ?? "The request isn’t valid JSON.", field: field)
        @unknown default:
            return .badRequest("The request isn’t what was expected.")
        }
    }

    // MARK: Body helpers

    func decode<T: Decodable>(_ type: T.Type, from context: RequestContext) throws -> T {
        guard !context.request.body.isEmpty else { throw APIError.badRequest("The request has no body.") }
        do {
            return try JSONDecoder.iso.decode(type, from: context.request.body)
        } catch let error as DecodingError {
            throw Self.badRequest(for: error)
        } catch {
            throw APIError.badRequest("The request isn’t valid JSON.")
        }
    }
}

// MARK: - Routes

struct Route: Sendable {
    /// Who may call the route: anybody (`open`), a signed-in browser (`session`), or a signed-in browser or a paired device with its key
    /// (`viewer`; see `WebApp`'s security notes).
    enum Access { case open, session, viewer }

    let method: String
    let pattern: [String]
    let access: Access
    let takesBody: Bool
    let handler: @Sendable (WebApp, RequestContext) async throws -> HTTPResponse

    init(_ method: String, _ path: String, _ access: Access = .session, takesBody: Bool = false,
         handler: @escaping @Sendable (WebApp, RequestContext) async throws -> HTTPResponse) {
        self.method = method
        self.pattern = path.split(separator: "/").map(String.init)
        self.access = access
        self.takesBody = takesBody
        self.handler = handler
    }
}

enum Router {
    enum Match {
        case found(Route, [String: String])
        case methodNotAllowed([String])
        case notFound
    }

    static func match(method: String, segments: [String], routes: [Route]) -> Match {
        var allowed: [String] = []
        for route in routes {
            guard let params = params(route.pattern, segments) else { continue }
            if route.method == method { return .found(route, params) }
            if !allowed.contains(route.method) { allowed.append(route.method) }
        }
        return allowed.isEmpty ? .notFound : .methodNotAllowed(allowed)
    }

    private static func params(_ pattern: [String], _ segments: [String]) -> [String: String]? {
        guard pattern.count == segments.count else { return nil }
        var result: [String: String] = [:]
        for (expected, actual) in zip(pattern, segments) {
            if expected.hasPrefix(":") {
                guard let decoded = actual.removingPercentEncoding, !decoded.isEmpty else { return nil }
                result[String(expected.dropFirst())] = decoded
            } else if expected != actual {
                return nil
            }
        }
        return result
    }
}
