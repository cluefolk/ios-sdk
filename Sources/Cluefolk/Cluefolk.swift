import Foundation
import CoreFoundation
import CryptoKit
import Darwin
import Security
import UIKit
import WebKit

/// Only the project ID is required. The widget is built into the SDK and the logo
/// is the app's own icon unless `logoImageName` names an image in the app bundle.
@objc(CLFOptions) public final class CluefolkOptions: NSObject {
  @objc public static let defaultAPIURL = URL(string: "https://cluefolk.com")!
  @objc public let projectId: String
  @objc public let apiURL: URL
  @objc public let logoImageName: String?
  @objc public convenience init(projectId: String) {
    self.init(projectId: projectId, apiURL: Self.defaultAPIURL, logoImageName: nil)
  }
  @objc public init(projectId: String, apiURL: URL, logoImageName: String?) {
    self.projectId = projectId
    self.apiURL = apiURL
    self.logoImageName = logoImageName
  }
}

struct StoredSession: Codable, Sendable {
  let token: String
  var expiresAt: Date
  let playerId: String
  let kind: String
  let externalUserId: String?
  var claimedExternalId: String
}

/// Keychain record bound to project and API origin.
struct StoredAccount: Codable, Sendable {
  let project: String
  let apiOrigin: String
  var session: StoredSession?
  var lastVerifiedExternalId: String?
}

/// The errors the SDK throws (`initialize`, `setAttributes`, `unsetAttributes`,
/// `setConversationContext`) and passes to completion handlers (`loginWithIdentity`,
/// `getUnreadCount`). Network failures arrive as `URLError`.
///
/// Objective-C receives them as `NSError` in the domain `com.cluefolk.sdk` with the code
/// noted on each case. `userInfo["code"]` contains the SDK error name;
/// `requestFailed` also carries the HTTP status in `userInfo["status"]`.
public enum CluefolkError: Error, Equatable, CustomNSError {
  /// Code 1. `initialize` got an empty project ID or an API URL that is not plain HTTPS,
  /// or the SDK is already initialized (call `shutdown()` first).
  case invalidConfiguration
  /// Code 2. Attributes or context that are not JSON values or exceed the limits.
  case invalidArgument
  /// Code 3. `initialize` has not finished yet; wait for `isReady` or `onCluefolkReady()`.
  case notReady
  /// Code 4. The project accepts verified players only and no identity token was available.
  case identityRequired
  /// Code 5. The Cluefolk server answered with this HTTP status.
  case requestFailed(Int)
  /// Code 6. The Cluefolk server sent an answer the SDK cannot use.
  case invalidResponse
  /// Code 7. The Keychain could not save the session (for example, the device is locked).
  case storageUnavailable
  /// Code 8. The account changed (`logout()`, another sign-in or `shutdown()`) before the
  /// operation finished.
  case accountChanged

  public static var errorDomain: String { "com.cluefolk.sdk" }
  public var errorCode: Int { codes.number }
  var sdkCode: String { codes.name }

  private var codes: (number: Int, name: String) {
    switch self {
    case .invalidConfiguration: return (1, "INVALID_CONFIGURATION")
    case .invalidArgument: return (2, "INVALID_ARGUMENT")
    case .notReady: return (3, "NOT_READY")
    case .identityRequired: return (4, "IDENTITY_REQUIRED")
    case .requestFailed(let status): return (5, "HTTP_\(status)")
    case .invalidResponse: return (6, "INVALID_RESPONSE")
    case .storageUnavailable: return (7, "STORAGE_UNAVAILABLE")
    case .accountChanged: return (8, "ACCOUNT_CHANGED")
    }
  }
  public var errorUserInfo: [String: Any] {
    if case .requestFailed(let status) = self { return ["code": sdkCode, "status": status] }
    return ["code": sdkCode]
  }
}

/// The identity provider's single answer: its callback or, when it never calls back,
/// no token after 15 seconds.
@MainActor private final class IdentityWaiter {
  private var continuation: CheckedContinuation<String?, Never>?
  private var timeout: Task<Void, Never>?
  init(_ continuation: CheckedContinuation<String?, Never>) {
    self.continuation = continuation
    timeout = Task {
      try? await Task.sleep(nanoseconds: 15_000_000_000)
      self.finish(nil)
    }
  }
  func finish(_ token: String?) {
    guard let continuation else { return }
    self.continuation = nil
    timeout?.cancel()
    continuation.resume(returning: token.flatMap {
      $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0
    })
  }
}

/// A session the server issued, checked but not yet in use.
struct IssuedSession {
  let stored: StoredSession
  let unread: Int
  let cursor: String
  /// The server moved this install's anonymous history into the verified player.
  let merged: Bool
  let history: [String: Any]?
  var mergeSources: [String] = []
}

private struct UnsupportedCommand: Error {}

private final class RedirectBlocker: NSObject, URLSessionTaskDelegate {
  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
    completionHandler: @escaping (URLRequest?) -> Void
  ) { completionHandler(nil) }
}

@MainActor @objc(CLFEventListener) public protocol CluefolkEventListener: AnyObject {
  func onCluefolkReady()
  func onCluefolkOpened()
  func onCluefolkClosed()
  func onCluefolkUnreadChanged(_ count: Int)
  func onCluefolkConversationCreated(_ conversationId: String)
  func onCluefolkConversationStatusChanged(_ conversationId: String, status: String)
  func onCluefolkMessageSent(_ conversationId: String, messageId: String)
  func onCluefolkError(_ code: String)
}

@MainActor @objc(CLFCluefolk) public final class Cluefolk: NSObject {
  /// The SDK version, as tagged in the Swift package repository.
  @objc public nonisolated static let sdkVersion = "0.4.1"
  nonisolated static let maxResponseBytes = 1_048_576
  /// The server emits at most 100 messages / 220 KB per page. This bounds one
  /// bootstrap snapshot to 12,800 messages and about 28 MB of response JSON.
  @objc public static let shared = Cluefolk()
  @objc public weak var eventListener: CluefolkEventListener? {
    didSet { if isReady { eventListener?.onCluefolkReady() } }
  }
  @objc public private(set) var isReady = false
  static let draftFields: Set<String> = [
    "body", "attachments", "clientId", "version", "visibility", "dirty", "mentions", "pendingClientId",
    "conversationId", "category", "fields", "context", "origins",
  ]
  private var options: CluefolkOptions?
  private var initialization: Task<Void, Never>?
  private var session: StoredSession?
  private var lastVerifiedExternalId: String?
  private var anonymousPlayerId: String?
  private var installSecret: String?
  private var provider: ((@escaping (String?, NSError?) -> Void) -> Void)?
  private var providerRevision = UUID()
  private var sessionCreation: Task<Void, Error>?
  private var sessionRefreshing = false
  private var generation = UUID()
  private var lifetime = UUID()
  /// The newest sign-in: an older one that finishes later does not replace its session.
  private var signIns = SignInOrder()
  /// loginWithIdentity in flight, by the token's subject: a repeated call joins it.
  private var login: (subject: String, task: Task<Void, Error>)?
  /// Moves and deletions of drafts and image copies, in order; reads wait for them.
  private var storageWork: Task<Void, Never>?
  private var storageTransfers: StorageTransfers?
  private var accountData = SessionAccountData()
  private var context: [String: Any] {
    get { accountData.context }
    set { accountData.context = newValue }
  }
  private var appearance: Appearance?
  private var logo: String?
  private var attributes: [String: Any] {
    get { accountData.attributes }
    set { accountData.attributes = newValue }
  }
  private var unset: Set<String> {
    get { accountData.unset }
    set { accountData.unset = newValue }
  }
  private var attributeTask: Task<Void, Never>?
  private var activeBatch: (path: String, body: [String: Any])? {
    get { accountData.activeBatch }
    set { accountData.activeBatch = newValue }
  }
  private var attributeRevision: Int64 = 0
  private weak var support: SupportController?
  private var supportOpened = false
  private var opening: UUID?
  /// sdk.bootstrap navigation: {screen: home|chat, category?, message?}.
  var navigation: [String: String] = ["screen": "home"]
  private var language = Locale.preferredLanguages.first ?? "en"
  /// Off: support turns the way the game does. On: it turns to everything the app allows.
  /// The theme's rotation decides.
  var freeRotation: Bool { appearance?.rotation == .free }
  /// The game's own player ID for anonymous players: nil until the game sets one,
  /// empty when the game cleared it. Memory only; logout forgets it.
  private var gamePlayerId: String?
  private var gamePlayerIdSyncing = false
  private var metadata: [String: Any] = [:]
  private var unreadPolling: Task<Void, Never>?
  private var unreadRefreshing = false
  private var unreadCount: Int?
  private var unreadObservedAt: TimeInterval?
  private var initialHistory: [String: Any]?
  private var historySyncId = UUID().uuidString
  private var historyEventCursor: String?
  private var pendingPush: [String: Any]?
  private weak var pushController: UIViewController?
  private lazy var network: URLSession = {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.timeoutIntervalForRequest = 15
    configuration.httpCookieStorage = nil
    return URLSession(configuration: configuration, delegate: RedirectBlocker(), delegateQueue: nil)
  }()

  static func trusted(_ url: URL) -> Bool {
    guard url.host != nil, url.user == nil, url.password == nil, url.query == nil,
      url.fragment == nil
    else { return false }
    if url.scheme == "https" { return true }
    #if DEBUG
      return url.scheme == "http" && ["localhost", "127.0.0.1", "::1"].contains(url.host ?? "")
    #else
      return false
    #endif
  }
  /// The widget header shows the game's icon: the named image or the app icon,
  /// as a 192-pixel PNG data URL.
  static func gameIcon(named name: String?) -> String? {
    let icons = Bundle.main.object(forInfoDictionaryKey: "CFBundleIcons") as? [String: Any]
    let primary = (icons?["CFBundlePrimaryIcon"] as? [String: Any])?["CFBundleIconFiles"] as? [String]
    guard let source = name.flatMap({ UIImage(named: $0) }) ?? primary?.last.flatMap({ UIImage(named: $0) })
    else { return nil }
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    let png = UIGraphicsImageRenderer(size: CGSize(width: 192, height: 192), format: format).pngData { _ in
      source.draw(in: CGRect(x: 0, y: 0, width: 192, height: 192))
    }
    return "data:image/png;base64," + png.base64EncodedString()
  }
  static func origin(_ url: URL) -> String {
    "\(url.scheme ?? "")://\(url.host ?? "")\(url.port.map { ":\($0)" } ?? "")"
  }

  /// Returns at once and reads the saved session in the background; `isReady` and
  /// `onCluefolkReady()` follow. Throws `CluefolkError.invalidConfiguration` for an empty
  /// project ID, an API URL that is not plain HTTPS, or a second call before `shutdown()`.
  @objc public func initialize(_ options: CluefolkOptions) throws {
    guard Self.trusted(options.apiURL), !options.projectId.isEmpty
    else { throw CluefolkError.invalidConfiguration }
    guard self.options == nil else { throw CluefolkError.invalidConfiguration }
    self.options = options
    storageTransfers = Self.transfers(for: options)
    var system = utsname()
    uname(&system)
    let model = withUnsafeBytes(of: &system.machine) { bytes in
      String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
    }
    metadata = [
      "language": language,
      "platform": "ios", "sdkVersion": Self.sdkVersion, "osVersion": UIDevice.current.systemVersion,
      "deviceModel": model,
      "appVersion": String((Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "").prefix(128)),
      "appBuild": String((Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "").prefix(128)),
    ]
    for name in [UIApplication.didBecomeActiveNotification, UIApplication.willResignActiveNotification] {
      NotificationCenter.default.addObserver(self, selector: #selector(applicationStateChanged(_:)), name: name, object: nil)
    }
    let currentLifetime = lifetime
    initialization = Task {
      let stored = await Task.detached(priority: .utility) { Self.readAccount() }.value
      guard lifetime == currentLifetime else { return }
      if let stored, stored.project == options.projectId, stored.apiOrigin == Self.origin(options.apiURL) {
        lastVerifiedExternalId = stored.lastVerifiedExternalId
        anonymousPlayerId = Self.anonymousPlayer(from: stored.session)
        if let value = stored.session {
          accountData.adopt(value)
          if value.expiresAt > Date() { session = value }
        }
      }
      isReady = true
      _ = transferWork()
      initialization = nil
      eventListener?.onCluefolkReady()
      applicationStateChanged()
      consumePendingPush()
      syncGamePlayerId()
    }
  }

  /// Optional: lets the SDK ask your game for an identity token. `open`/`openChat` ask it once
  /// whenever the player is anonymous (or has no session yet) and switch to a verified session
  /// when it answers with a token. Without a token (an error, nil, or no answer within 15
  /// seconds) support continues anonymously and the listener receives `IDENTITY_UNAVAILABLE`.
  /// Without a provider support is anonymous until `loginWithIdentity`. nil removes it.
  @objc public func setIdentityTokenProvider(
    _ provider: ((@escaping (String?, NSError?) -> Void) -> Void)?
  ) {
    self.provider = provider
    providerRevision = UUID()
  }

  /// Releases callbacks and transient state while preserving the Keychain session.
  @objc public func shutdown() {
    lifetime = UUID()
    isReady = false
    NotificationCenter.default.removeObserver(self)
    unreadPolling?.cancel()
    unreadPolling = nil
    pendingPush = nil
    pushController = nil
    initialization?.cancel()
    initialization = nil
    eventListener = nil
    setIdentityTokenProvider(nil)
    resetAccount(clearCredentials: false)
    lastVerifiedExternalId = nil
    installSecret = nil
    appearance = nil
    logo = nil
    options = nil
    storageTransfers = nil
  }

  /// Signs the player in with an identity token from your game backend. The SDK creates the
  /// verified session first and switches to it only when it is ready: on failure the current
  /// session stays as it was. When the current session is already verified for the token's
  /// `sub`, it completes at once without a request; a repeated call while one for the same
  /// `sub` is running completes with it. This device's anonymous history moves to the account.
  @objc public func loginWithIdentity(_ jwt: String, completion: @escaping (NSError?) -> Void) {
    guard isReady else {
      completion(CluefolkError.notReady as NSError)
      return
    }
    let subject = Self.identitySubject(jwt)
    if Self.alreadySignedIn(session, subject: subject) {
      signIns.cancel()
      login = nil
      completion(nil)
      return
    }
    let currentLifetime = lifetime
    let task: Task<Void, Error>
    if let subject, let running = login, running.subject == subject {
      task = running.task
    } else {
      let attempt = signIns.begin()
      task = Task {
        do { try await signIn(jwt, closing: true, attempt: attempt) } catch {
          guard lifetime == currentLifetime, signIns.contains(attempt) else { throw CluefolkError.accountChanged }
          if error as? CluefolkError != .accountChanged { emitError(error) }
          throw error
        }
      }
      login = subject.map { ($0, task) }
    }
    Task {
      let result = await task.result
      if login?.task == task { login = nil }
      guard lifetime == currentLifetime else { return }
      switch result {
      case .success: completion(nil)
      case .failure(let error): completion(error as NSError)
      }
    }
  }
  /// The `sub` claim of an identity token, read without verifying it (the server verifies).
  nonisolated static func identitySubject(_ jwt: String) -> String? {
    let parts = jwt.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count == 3, (1...8192).contains(parts[1].utf8.count) else { return nil }
    var text = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    text += String(repeating: "=", count: (4 - text.utf8.count % 4) % 4)
    guard let data = Data(base64Encoded: text),
      let claims = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
      let subject = claims["sub"] as? String, !subject.isEmpty
    else { return nil }
    return subject
  }
  /// A usable session verified for this subject: signing in again changes nothing.
  nonisolated static func alreadySignedIn(_ session: StoredSession?, subject: String?, now: Date = Date()) -> Bool {
    guard let session, let subject, session.kind == "verified", session.externalUserId == subject
    else { return false }
    return session.expiresAt > now.addingTimeInterval(30)
  }
  /// Creates a verified session and switches to it only once it is issued and saved; any
  /// failure before that leaves the current session in place. `closing` closes an open support
  /// screen, which still shows the previous session.
  private func signIn(_ token: String, closing: Bool, attempt reserved: UUID? = nil) async throws {
    let attempt = reserved ?? signIns.begin()
    guard signIns.contains(attempt) else { throw CluefolkError.accountChanged }
    let expected = generation
    let currentLifetime = lifetime
    guard let apiURL = options?.apiURL else { throw CluefolkError.notReady }
    let body = try await sessionBody().merging(["identityToken": token]) { $1 }
    guard generation == expected, signIns.contains(attempt) else { throw CluefolkError.accountChanged }
    var issued = try await issueSession("/sessions", body: body, at: apiURL)
    do { issued.mergeSources = try await loadLocalMerges(issued.stored, at: apiURL, generation: expected) }
    catch { revoke(issued.stored.token, at: apiURL); throw error }
    guard lifetime == currentLifetime, generation == expected, signIns.contains(attempt) else {
      revoke(issued.stored.token, at: apiURL)
      throw CluefolkError.accountChanged
    }
    let previous = session
    try adopt(issued, replacing: previous, newGeneration: true, closing: closing)
    await settle(issued)
  }
  private func issueSession(_ path: String, body: [String: Any], at apiURL: URL) async throws -> IssuedSession {
    let response = try await request(path, body: body, at: apiURL)
    do {
      return try Self.issuedSession(response)
    } catch {
      if let token = response["sessionToken"] as? String, !token.isEmpty {
        revoke(token, at: apiURL)
      }
      throw error
    }
  }
  /// Checks a session response from the server.
  nonisolated static func issuedSession(_ result: [String: Any]) throws -> IssuedSession {
    let external = result["externalUserId"] as? String
    guard let token = result["sessionToken"] as? String, !token.isEmpty,
      let date = result["sessionExpiresAt"] as? String, let expiresAt = parseDate(date),
      let playerId = result["playerId"] as? String, !playerId.isEmpty,
      let kind = result["playerKind"] as? String, kind == "anonymous" || (kind == "verified" && external != nil),
      let cursor = result["eventCursor"] as? String,
      cursor.range(of: "\\A[0-9]{1,20}:[0-9]{1,19}\\z", options: .regularExpression) != nil
    else { throw CluefolkError.invalidResponse }
    let unread = try parseUnreadCount(result["unreadCount"])
    let stored = StoredSession(
      token: token, expiresAt: expiresAt, playerId: playerId, kind: kind, externalUserId: external,
      claimedExternalId: result["claimedExternalId"] as? String ?? "")
    return IssuedSession(
      stored: stored, unread: unread, cursor: cursor, merged: result["merged"] as? Bool ?? false,
      history: completeHistory(result["history"] as? [String: Any]))
  }
  /// Only a complete snapshot can seed the message cache.
  nonisolated static func completeHistory(_ page: [String: Any]?) -> [String: Any]? {
    guard let page, page["nextCursor"] as? String == "",
      page["conversations"] is [[String: Any]], page["messages"] is [[String: Any]]
    else { return nil }
    return page
  }
  nonisolated static func parseUnreadCount(_ value: Any?) throws -> Int {
    guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
      let count = value as? Int, count >= 0
    else { throw CluefolkError.invalidResponse }
    return count
  }
  /// Puts an issued session in use. It throws only before anything changed: when the Keychain
  /// cannot save it, the session is revoked and the previous one stays.
  private func adopt(_ issued: IssuedSession, replacing previous: StoredSession?, newGeneration: Bool, closing: Bool) throws {
    guard let options else { throw CluefolkError.notReady }
    let stored = issued.stored
    let verified = stored.kind == "verified" ? stored.externalUserId : lastVerifiedExternalId
    do {
      // The server's merge is already committed. Persist its local work before
      // replacing the only saved reference to the anonymous account.
      if !issued.mergeSources.isEmpty {
        guard let storageTransfers else { throw CluefolkError.storageUnavailable }
        for from in issued.mergeSources {
          try storageTransfers.enqueue(source: Self.storageNamespace(options, player: from), target: Self.storageNamespace(options, player: stored.playerId))
        }
      }
      try persist(stored, verified)
    } catch {
      revoke(stored.token, at: options.apiURL)
      throw error
    }
    let revision = accountData.revision
    let continuingAccount = accountData.adopt(stored, mergeSources: issued.mergeSources)
    if newGeneration {
      beginSession()
    } else {
      signIns.cancel()
      if accountData.revision != revision { cancelAccountRequests() }
    }
    let previousSupport = closing || !continuingAccount ? support : nil
    if closing { opening = nil }
    session = stored
    if stored.kind == "anonymous" { anonymousPlayerId = stored.playerId }
    lastVerifiedExternalId = verified
    initialHistory = issued.history
    historySyncId = UUID().uuidString
    historyEventCursor = issued.cursor
    scheduleAttributes()
    syncGamePlayerId()
    if let previous, previous.token != stored.token { revoke(previous.token, at: options.apiURL) }
    notifyUnreadChanged(issued.unread)
    if let previousSupport, self.support === previousSupport { closeSupport() }
  }
  /// Finish queued local moves before opening support for a pending push.
  private func settle(_ issued: IssuedSession) async {
    guard session?.token == issued.stored.token else { return }
    let expected = generation
    try? await transferWork().value
    guard generation == expected, session?.token == issued.stored.token else { return }
    consumePendingPush()
  }
  /// The anonymous player may still own local data after its credential expires.
  nonisolated static func anonymousPlayer(from cached: StoredSession?) -> String? {
    cached?.kind == "anonymous" ? cached?.playerId : nil
  }
  /// Runs after the storage work queued before it.
  @discardableResult private func storage(_ work: @escaping @Sendable () async -> Void) -> Task<Void, Never> {
    let before = storageWork
    let task = Task {
      await before?.value
      await work()
    }
    storageWork = task
    return task
  }
  /// The journal is separate from credentials and bound to the project/API.
  /// It survives logout, shutdown and a process ending between the two stores.
  private static func transfers(for options: CluefolkOptions) -> StorageTransfers {
    let digest = SHA256.hash(data: Data(storageNamespace(options, player: "").utf8))
      .map { String(format: "%02x", $0) }.joined()
    let account = "storage-transfers/" + digest
    return StorageTransfers(read: {
      let stored = keychainRead(account)
      if stored.status == errSecItemNotFound { return [] }
      guard stored.status == errSecSuccess, let data = stored.data else { throw CluefolkError.storageUnavailable }
      return try JSONDecoder().decode([StorageTransfer].self, from: data)
    }, write: { pending in
      let data = pending.isEmpty ? nil : try JSONEncoder().encode(pending)
      guard keychainWrite(account, data) else { throw CluefolkError.storageUnavailable }
    })
  }
  @discardableResult private func transferWork() -> Task<Void, Error> {
    let before = storageWork
    let transfers = storageTransfers
    let task = Task { @MainActor in
      await before?.value
      guard let transfers else { throw CluefolkError.storageUnavailable }
      try await transfers.finish { work in
        if let target = work.target {
          try await SecureDraftStore.shared.move(from: work.source, to: target)
          try await SecureImageStore.shared.move(from: work.source, to: target)
        } else {
          try await SecureDraftStore.shared.clear(namespace: work.source)
          try await SecureImageStore.shared.clear(namespace: work.source)
        }
      }
    }
    storageWork = Task { _ = try? await task.value }
    return task
  }
  /// Native reads/writes share the same queue as moves and logout deletions.
  /// A deletion cannot finish before an older write recreates its namespace.
  private func accountDataWork(generation expected: UUID, _ work: @escaping @Sendable () async throws -> Data?) -> Task<Data?, Error> {
    let before = transferWork()
    let task = Task { @MainActor in
      try await before.value
      guard generation == expected else { throw CluefolkError.accountChanged }
      return try await work()
    }
    storageWork = Task { _ = try? await task.value }
    return task
  }
  private func revoke(_ token: String, at apiURL: URL) {
    Task { _ = try? await request("/sessions/logout", token: token, at: apiURL) }
  }
  /// Receipts outlive the login HTTP response. Every new verified session can
  /// recover them, including after anonymous fallback replaced the old session.
  private func loadLocalMerges(_ issued: StoredSession, at apiURL: URL, generation expected: UUID) async throws -> [String] {
    guard issued.kind == "verified" else { return [] }
    var sources: Set<String> = []
    var cursor = ""
    var seen: Set<String> = []
    repeat {
      guard generation == expected else { throw CluefolkError.accountChanged }
      let path = "/sessions/merges" + (cursor.isEmpty ? "" : "?cursor=" + cursor)
      let page = try LocalMergePage(try await request(path, method: "GET", token: issued.token, at: apiURL))
      guard !page.sources.contains(issued.playerId), page.next.isEmpty || seen.insert(page.next).inserted
      else { throw CluefolkError.invalidResponse }
      sources.formUnion(page.sources)
      cursor = page.next
    } while !cursor.isEmpty
    return sources.sorted()
  }
  /// A session that is not about to expire.
  private var usableSession: StoredSession? {
    guard let session, session.expiresAt > Date().addingTimeInterval(30) else { return nil }
    return session
  }
  private func ensureSession(askProvider: Bool = true) async throws {
    if let session = usableSession {
      if session.expiresAt < Date().addingTimeInterval(7 * 86_400) { refreshSession(session) }
      return
    }
    if let sessionCreation { return try await sessionCreation.value }
    if let login { return try await login.task.value }
    let expected = generation
    let attempt = signIns.begin()
    let task = Task { @MainActor in try await self.createSession(generation: expected, attempt: attempt, askProvider: askProvider) }
    sessionCreation = task
    defer { if generation == expected { sessionCreation = nil } }
    try await task.value
  }
  /// open/openChat: an anonymous or missing session asks the identity provider once and turns
  /// verified with its token; without one support continues anonymously at once.
  private func prepareSession() async throws {
    if let login { return try await login.task.value }
    if let sessionCreation { return try await sessionCreation.value }
    if usableSession == nil { return try await ensureSession() }
    guard provider != nil, usableSession?.kind != "verified" else { return try await ensureSession() }
    let expected = generation
    let attempt = signIns.begin()
    if let token = await providerToken(), generation == expected {
      do { return try await signIn(token, closing: false, attempt: attempt) } catch CluefolkError.accountChanged {
        throw CluefolkError.accountChanged
      } catch {}
    }
    guard generation == expected, signIns.contains(attempt) else { throw CluefolkError.accountChanged }
    eventListener?.onCluefolkError("IDENTITY_UNAVAILABLE")
    try await ensureSession(askProvider: false)
  }
  /// A new session when there is none: verified when the provider gives a token, otherwise
  /// (or when the game's backend is down) anonymous.
  private func createSession(generation expected: UUID, attempt: UUID, askProvider: Bool) async throws {
    guard generation == expected, signIns.contains(attempt) else { throw CluefolkError.accountChanged }
    guard let apiURL = options?.apiURL else { throw CluefolkError.notReady }
    var body = try await sessionBody()
    let previous = session
    if askProvider, provider != nil {
      if let token = await providerToken(), generation == expected, signIns.contains(attempt) {
        do {
          var issued = try await issueSession("/sessions", body: body.merging(["identityToken": token]) { $1 }, at: apiURL)
          do { issued.mergeSources = try await loadLocalMerges(issued.stored, at: apiURL, generation: expected) }
          catch { revoke(issued.stored.token, at: apiURL); throw error }
          guard generation == expected, signIns.contains(attempt) else {
            revoke(issued.stored.token, at: apiURL)
            throw CluefolkError.accountChanged
          }
          try adopt(issued, replacing: previous, newGeneration: false, closing: false)
          return await settle(issued)
        } catch CluefolkError.accountChanged {
          throw CluefolkError.accountChanged
        } catch {}
      }
      guard generation == expected, signIns.contains(attempt) else { throw CluefolkError.accountChanged }
      eventListener?.onCluefolkError("IDENTITY_UNAVAILABLE")
    }
    // The game's player ID wins over the last account's; one the game cleared sends none.
    let claimed = gamePlayerId ?? lastVerifiedExternalId ?? ""
    if !claimed.isEmpty { body["claimedExternalId"] = claimed }
    guard generation == expected, signIns.contains(attempt) else { throw CluefolkError.accountChanged }
    let issued = try await issueSession("/sessions/anonymous", body: body, at: apiURL)
    guard generation == expected, signIns.contains(attempt) else {
      revoke(issued.stored.token, at: apiURL)
      throw CluefolkError.accountChanged
    }
    try adopt(issued, replacing: previous, newGeneration: false, closing: false)
    await settle(issued)
  }
  /// Asks the game's identity provider once: its token, or nil when it fails, returns none or
  /// does not answer within 15 seconds.
  private func providerToken() async -> String? {
    guard let provider else { return nil }
    let revision = providerRevision
    let token: String? = await withCheckedContinuation { continuation in
      let waiter = IdentityWaiter(continuation)
      provider { token, error in
        Task { @MainActor in waiter.finish(error == nil ? token : nil) }
      }
    }
    return providerRevision == revision ? token : nil
  }
  /// The install secret identifies this device's anonymous player and survives logout.
  private func sessionBody() async throws -> [String: Any] {
    guard let options else { throw CluefolkError.notReady }
    if installSecret == nil {
      let account = Self.installAccount(options)
      let value = await Task.detached(priority: .utility) { Self.readInstallSecret(account) }.value
      guard self.options === options else { throw CluefolkError.accountChanged }
      installSecret = value
    }
    guard let installSecret else { throw CluefolkError.invalidResponse }
    return ["projectId": options.projectId, "installSecret": installSecret]
  }
  /// Slides the 30-day native session so support keeps working while the game backend is down.
  private func refreshSession(_ current: StoredSession) {
    guard !sessionRefreshing, let apiURL = options?.apiURL else { return }
    sessionRefreshing = true
    let expected = generation
    let revision = accountData.revision
    Task {
      guard generation == expected, accountData.revision == revision else { return }
      var expiresAt: Date?
      var revoked = false
      do {
        let result = try await request("/sessions/refresh", token: current.token, at: apiURL)
        expiresAt = (result["sessionExpiresAt"] as? String).flatMap(Self.parseDate)
      } catch CluefolkError.requestFailed(401) { revoked = true } catch {}
      guard generation == expected, accountData.revision == revision else { return }
      sessionRefreshing = false
      if revoked { return dropSession(current.token) }
      guard let expiresAt, session?.token == current.token else { return }
      session?.expiresAt = expiresAt
      try? persist(session, lastVerifiedExternalId)
    }
  }
  private func dropSession(_ token: String) {
    guard session?.token == token else { return }
    session = nil
    try? persist(nil, lastVerifiedExternalId)
  }
  /// Opens the support home screen. Objective-C: `openFrom:`.
  @objc public func open(from controller: UIViewController) {
    show(["screen": "home"], from: controller)
  }
  /// Opens the player's chat: the active conversation, or a new message when there is none.
  /// `category` (a category key of your project, such as "purchase") preselects the category
  /// of a new conversation and is ignored while one is active; `message` (at most 2,000
  /// characters) prefills an empty message box. Invalid values report `INVALID_ARGUMENT`.
  /// Objective-C: `openChatWithCategory:message:from:`.
  @objc public func openChat(category: String? = nil, message: String? = nil, from controller: UIViewController) {
    guard requireReady() else { return }
    guard let target = Self.chatNavigation(category: category, message: message) else {
      eventListener?.onCluefolkError("INVALID_ARGUMENT")
      return
    }
    show(target, from: controller)
  }
  /// The chat navigation for bridge v3; nil when a value breaks the contract. Empty values are left out.
  nonisolated static func chatNavigation(category: String?, message: String?) -> [String: String]? {
    var target = ["screen": "chat"]
    if let category, !category.isEmpty {
      guard category.range(of: "\\A[a-z][a-z0-9_]{0,49}\\z", options: .regularExpression) != nil else { return nil }
      target["category"] = category
    }
    if let message, !message.isEmpty {
      guard message.utf16.count <= 2000 else { return nil }
      target["message"] = message
    }
    return target
  }
  private func show(_ target: [String: String], from controller: UIViewController) {
    guard requireReady() else { return }
    navigation = target
    if let support { support.navigate(target); return }
    guard opening == nil else { return }
    let requestId = UUID()
    opening = requestId
    Task { [weak controller] in
      do {
        try await prepareSession()
        // A sign-in that replaces the account, logout and shutdown clear `opening`.
        guard opening == requestId, support == nil, let options else { return }
        opening = nil
        guard let controller, SupportController.canPresent(from: controller)
        else { eventListener?.onCluefolkError("NO_PRESENTING_CONTROLLER"); return }
        if logo == nil { logo = Self.gameIcon(named: options.logoImageName) }
        let view = SupportController(
          sdk: self, apiURL: options.apiURL,
          game: SupportController.orientations(of: controller, free: freeRotation))
        view.modalPresentationStyle = .fullScreen
        supportOpened = false
        support = view
        controller.present(view, animated: true)
      } catch {
        guard opening == requestId else { return }
        opening = nil
        emitError(error)
      }
    }
  }
  @objc public func close() {
    pendingPush = nil
    closeSupport()
  }
  private func closeSupport() {
    opening = nil
    guard let support else { return }
    finishSupport(support, dismiss: true)
  }
  fileprivate func isPresenting(_ view: SupportController) -> Bool { support === view }
  fileprivate func supportShown(_ view: SupportController) {
    guard support === view, !supportOpened else { return }
    supportOpened = true
    eventListener?.onCluefolkOpened()
  }
  fileprivate func supportDismissed(_ view: SupportController) {
    finishSupport(view, dismiss: false)
  }
  private func finishSupport(_ view: SupportController, dismiss: Bool) {
    guard support === view else { return }
    support = nil
    let opened = supportOpened
    supportOpened = false
    view.tearDown()
    if dismiss { view.dismiss(animated: true) }
    if opened { eventListener?.onCluefolkClosed() }
  }
  fileprivate func supportTerminated(_ view: SupportController) {
    guard support === view else { return }
    close()
    eventListener?.onCluefolkError("WEB_CONTENT_TERMINATED")
  }
  @objc public func setLanguage(_ value: String) {
    guard value.range(of: "^[A-Za-z]{2,8}(-[A-Za-z0-9]{1,8})*$", options: .regularExpression) != nil,
      value.count <= 64 else { eventListener?.onCluefolkError("INVALID_LANGUAGE"); return }
    language = value
    metadata["language"] = value
    support?.setLanguage(value)
  }
  /// The game's own player ID. Staff see it as unverified on an anonymous player; verified
  /// players are identified by their identity token instead. nil or blank clears it.
  /// Kept in memory until logout and sent with the anonymous session; it never opens one.
  @objc public func setPlayerId(_ playerId: String?) {
    guard let value = Self.normalizedPlayerId(playerId) else {
      eventListener?.onCluefolkError("INVALID_ARGUMENT")
      return
    }
    gamePlayerId = value
    syncGamePlayerId()
  }
  /// The player ID as the server stores it: trimmed, empty when cleared. nil when the
  /// server would reject it: over 256 characters or a line break or NUL inside.
  nonisolated static func normalizedPlayerId(_ value: String?) -> String? {
    let trimmed = (value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    let forbidden: Set<Unicode.Scalar> = ["\r", "\n", "\0"]
    guard trimmed.unicodeScalars.count <= 256, !trimmed.unicodeScalars.contains(where: forbidden.contains)
    else { return nil }
    return trimmed
  }
  /// Brings an existing anonymous session's unverified ID in line with the game's player ID.
  private func syncGamePlayerId() {
    guard isReady, !gamePlayerIdSyncing, let claimed = gamePlayerId, let current = session,
      let apiURL = options?.apiURL,
      current.kind == "anonymous", current.claimedExternalId != claimed, current.expiresAt > Date()
    else { return }
    gamePlayerIdSyncing = true
    let expected = generation
    let revision = accountData.revision
    Task {
      guard generation == expected, accountData.revision == revision else { return }
      var failure: Error?
      do {
        let result = try await request(
          "/players/me", method: "PATCH", token: current.token, body: ["claimedExternalId": claimed], at: apiURL)
        guard generation == expected, accountData.revision == revision else { return }
        if session?.token == current.token {
          session?.claimedExternalId = result["claimedExternalId"] as? String ?? claimed
          try? persist(session, lastVerifiedExternalId)
        }
      } catch {
        guard generation == expected, accountData.revision == revision else { return }
        failure = error
      }
      gamePlayerIdSyncing = false
      if let failure {
        if case CluefolkError.requestFailed(401) = failure {
          dropSession(current.token)  // The next anonymous session takes the ID with it.
        } else if case CluefolkError.requestFailed(409) = failure {
          // PLAYER_VERIFIED: the player has signed in; the unverified ID no longer applies.
        } else {
          emitError(failure)
        }
      }
      // Only a newer ID or session is sent again; a failed one waits for the next.
      if gamePlayerId != claimed || session?.token != current.token { syncGamePlayerId() }
    }
  }
  @objc private func applicationStateChanged(_ notification: Notification? = nil) {
    unreadPolling?.cancel()
    unreadPolling = nil
    guard notification?.name != UIApplication.willResignActiveNotification,
      isReady, UIApplication.shared.applicationState == .active else { return }
    consumePendingPush()
    unreadPolling = Task {
      while !Task.isCancelled {
        if unreadObservedAt == nil || ProcessInfo.processInfo.systemUptime - (unreadObservedAt ?? 0) >= 30 {
          refreshUnreadCount()
        }
        consumePendingPush()
        do { try await Task.sleep(nanoseconds: 30_000_000_000) } catch { return }
      }
    }
  }
  @objc public func refreshUnreadCount() {
    guard isReady, session != nil, !unreadRefreshing else { return }
    unreadRefreshing = true
    let expected = generation
    let revision = accountData.revision
    getUnreadCount { [weak self] count, error in
      guard let self, generation == expected, accountData.revision == revision else { return }
      unreadRefreshing = false
      if error == nil { notifyUnreadChanged(count) }
    }
  }
  private func notifyUnreadChanged(_ count: Int) {
    guard count >= 0 else { return }
    unreadObservedAt = ProcessInfo.processInfo.systemUptime
    guard unreadCount != count else { return }
    unreadCount = count
    eventListener?.onCluefolkUnreadChanged(count)
  }
  @discardableResult @objc public func handlePush(_ data: [String: Any]) -> Bool {
    guard data["origin"] as? String == "cluefolk" else { return false }
    if matchesPush(data) { refreshUnreadCount() }
    return true
  }
  @discardableResult @objc public func openFromPush(_ data: [String: Any], from controller: UIViewController) -> Bool {
    guard data["origin"] as? String == "cluefolk" else { return false }
    pendingPush = data
    pushController = controller
    consumePendingPush()
    return true
  }
  private func matchesPush(_ data: [String: Any]) -> Bool {
    guard let options, let playerId = session?.playerId, !playerId.isEmpty else { return false }
    return data["playerId"] as? String == playerId && data["projectId"] as? String == options.projectId
  }
  private func consumePendingPush() {
    guard isReady, let playerId = session?.playerId, !playerId.isEmpty, let data = pendingPush,
      UIApplication.shared.applicationState == .active, let controller = pushController,
      controller.viewIfLoaded?.window != nil else { return }
    pendingPush = nil
    guard matchesPush(data) else { return }
    openChat(from: controller)
  }
  /// The theme shipped with the build, made by `AppearanceBuilder`; nil restores the default.
  /// Applies on the next open, including how support turns. Kept until `shutdown()`.
  @objc public func setAppearance(_ appearance: Appearance?) {
    self.appearance = appearance
  }

  /// JSON for the values, or `invalidArgument` when they are not JSON values.
  private static func json(_ values: [String: Any]) throws -> Data {
    guard JSONSerialization.isValidJSONObject(values),
      let data = try? JSONSerialization.data(withJSONObject: values)
    else { throw CluefolkError.invalidArgument }
    return data
  }
  /// Sent with the next new conversation; at most 16 KB of JSON. Throws `notReady` or `invalidArgument`.
  @objc public func setConversationContext(_ values: [String: Any]) throws {
    guard isReady else { throw CluefolkError.notReady }
    guard try Self.json(values).count <= 16_384 else { throw CluefolkError.invalidArgument }
    var merged = values
    merged["_cluefolk"] = metadata
    guard try Self.json(merged).count <= 16_384 else { throw CluefolkError.invalidArgument }
    context = values
  }
  /// At most 64 keys and 15,000 bytes of JSON. Throws `notReady` or `invalidArgument`.
  @objc public func setAttributes(_ values: [String: Any]) throws {
    guard isReady else { throw CluefolkError.notReady }
    var merged = attributes
    merged.merge(values) { _, new in new }
    let data = try Self.json(merged)
    guard Set(merged.keys).union(unset).count <= 64, data.count <= 15_000 else {
      throw CluefolkError.invalidArgument
    }
    attributes = merged
    unset.subtract(values.keys)
    scheduleAttributes()
  }
  /// Throws `notReady` or `invalidArgument` (more than 64 keys pending).
  @objc public func unsetAttributes(_ keys: [String]) throws {
    guard isReady else { throw CluefolkError.notReady }
    guard Set(keys).union(unset).union(attributes.keys).count <= 64 else {
      throw CluefolkError.invalidArgument
    }
    for key in keys {
      attributes.removeValue(forKey: key)
      unset.insert(key)
    }
    scheduleAttributes()
  }
  private func scheduleAttributes(delay: UInt64 = 300_000_000) {
    guard session != nil, attributeTask == nil, let apiURL = options?.apiURL,
      activeBatch != nil || !attributes.isEmpty || !unset.isEmpty
    else { return }
    let expected = generation
    let revision = accountData.revision
    attributeTask = Task {
      do { try await Task.sleep(nanoseconds: delay) } catch { return }
      guard generation == expected, accountData.revision == revision else { return }
      do { try await ensureSession() } catch {
        guard generation == expected, accountData.revision == revision else { return }
        attributeTask = nil
        emitError(error)
        return
      }
      guard generation == expected, accountData.revision == revision, let session else { return }
      if activeBatch == nil {
        attributeRevision = max(attributeRevision + 1, Int64(Date().timeIntervalSince1970 * 1000))
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var body: [String: Any] = [
          "observedAt": formatter.string(from: Date()), "revision": attributeRevision,
          "batchId": UUID().uuidString,
        ]
        if !attributes.isEmpty {
          body["attributes"] = attributes
          attributes = [:]
          activeBatch = ("/players/me/attributes", body)
        } else {
          body["keys"] = Array(unset)
          unset = []
          activeBatch = ("/players/me/attributes/unset", body)
        }
      }
      guard let batch = activeBatch else {
        attributeTask = nil
        return
      }
      do {
        _ = try await request(
          batch.path, method: batch.path.hasSuffix("/unset") ? "POST" : "PATCH",
          token: session.token, body: batch.body, at: apiURL)
        guard generation == expected, accountData.revision == revision else { return }
        activeBatch = nil
        attributeTask = nil
        scheduleAttributes()
      } catch {
        guard generation == expected, accountData.revision == revision else { return }
        if case CluefolkError.requestFailed(let status) = error {
          if status == 401 {
            dropSession(session.token)
            do { try await ensureSession() } catch {
              if generation == expected, accountData.revision == revision { emitError(error) }
            }
            guard generation == expected, accountData.revision == revision else { return }
          } else if (400..<500).contains(status) && status != 429 {
            activeBatch = nil
          }
        }
        attributeTask = nil
        emitError(error)
        // Keep the original revision and batch ID for transport retries.
        scheduleAttributes(delay: 5_000_000_000)
      }
    }
  }
  /// The player's unread replies; on failure 0 and a `CluefolkError` or `URLError`.
  @objc public func getUnreadCount(_ completion: @escaping (Int, NSError?) -> Void) {
    guard isReady, let apiURL = options?.apiURL else {
      completion(0, CluefolkError.notReady as NSError)
      return
    }
    let expected = generation
    let currentLifetime = lifetime
    Task {
      guard lifetime == currentLifetime else { return }
      do {
        guard generation == expected else { throw CluefolkError.accountChanged }
        let previousToken = session?.token
        try await ensureSession()
        guard generation == expected, let session else { throw CluefolkError.accountChanged }
        if session.token != previousToken, let unreadCount {
          if lifetime == currentLifetime { completion(unreadCount, nil) }
          return
        }
        let revision = accountData.revision
        let result = try await request("/unread-count", method: "GET", token: session.token, at: apiURL)
        guard generation == expected, accountData.revision == revision else { throw CluefolkError.accountChanged }
        let count = try Self.parseUnreadCount(result["count"])
        if lifetime == currentLifetime { completion(count, nil) }
      } catch {
        if lifetime == currentLifetime { completion(0, error as NSError) }
      }
    }
  }
  /// Ends the session and forgets the account, with its drafts and image copies on this
  /// device; other accounts' local data stays. The install secret stays too, so the next
  /// anonymous session continues this device's history.
  @objc public func logout() {
    guard requireReady(), let options else { return }
    let currentLifetime = lifetime
    let previous = session
    pendingPush = nil
    lastVerifiedExternalId = nil
    gamePlayerId = nil
    var storageError: Error?
    if let player = accountData.playerId ?? anonymousPlayerId {
      let namespace = Self.storageNamespace(options, player: player)
      do {
        guard let storageTransfers else { throw CluefolkError.storageUnavailable }
        try storageTransfers.purge(namespace)
        _ = transferWork()
      } catch {
        storageError = error
        storage {
          try? await SecureDraftStore.shared.clear(namespace: namespace)
          try? await SecureImageStore.shared.clear(namespace: namespace)
        }
      }
    }
    resetAccount()
    if let previous { revoke(previous.token, at: options.apiURL) }
    if let storageError, lifetime == currentLifetime { emitError(storageError) }
  }
  /// Stops the work bound to the current session: a new one (or none) follows.
  private func beginSession() {
    generation = UUID()
    signIns.cancel()
    sessionCreation?.cancel()
    sessionCreation = nil
    cancelAccountRequests()
  }
  private func cancelAccountRequests() {
    sessionRefreshing = false
    gamePlayerIdSyncing = false
    attributeTask?.cancel()
    attributeTask = nil
    unreadRefreshing = false
  }
  private func resetAccount(clearCredentials: Bool = true) {
    beginSession()
    let resetGeneration = generation
    login = nil
    anonymousPlayerId = nil
    accountData = SessionAccountData()
    session = nil
    unreadRefreshing = false
    initialHistory = nil
    historySyncId = UUID().uuidString
    historyEventCursor = nil
    let hadUnread = (unreadCount ?? 0) > 0
    unreadCount = nil
    unreadObservedAt = nil
    if clearCredentials { try? persist(nil, lastVerifiedExternalId) }
    closeSupport()
    if hadUnread, generation == resetGeneration { eventListener?.onCluefolkUnreadChanged(0) }
  }
  static func bridgeRequest(_ value: [String: Any]) -> (id: String, type: String, payload: [String: Any])? {
    guard Set(value.keys) == ["protocol", "version", "requestId", "type", "payload"],
      value["protocol"] as? String == BridgeProtocol.protocolName, value["version"] as? Int == BridgeProtocol.version,
      let id = value["requestId"] as? String, (1...128).contains(id.count),
      let type = value["type"] as? String, BridgeProtocol.nativeRequests.contains(type),
      let payload = value["payload"] as? [String: Any], validBridgePayload(type, payload)
    else { return nil }
    return (id, type, payload)
  }
  private static func validBridgePayload(_ type: String, _ payload: [String: Any]) -> Bool {
    let keys = Set(payload.keys)
    func string(_ name: String) -> String? {
      guard let value = payload[name] as? String, (1...128).contains(value.count) else { return nil }
      return value
    }
    func nonNegativeInteger(_ name: String) -> Bool {
      guard let number = payload[name] as? NSNumber,
        CFGetTypeID(number) != CFBooleanGetTypeID(), let value = number as? Int
      else { return false }
      return value >= 0
    }
    switch type {
    case BridgeProtocol.nativeReady, BridgeProtocol.nativeAuthRequired, BridgeProtocol.nativeClose:
      return keys.isEmpty
    case BridgeProtocol.nativeUnreadCountChanged:
      return keys == ["count"] && nonNegativeInteger("count")
    case BridgeProtocol.nativeHistoryPage:
      return keys == ["syncId", "index"] && string("syncId") != nil
        && nonNegativeInteger("index")
    case BridgeProtocol.nativeConversationCreated:
      return keys == ["conversationId"] && string("conversationId") != nil
    case BridgeProtocol.nativeConversationStatusChanged:
      return keys == ["conversationId", "status"] && string("conversationId") != nil
        && BridgeProtocol.conversationStatuses.contains(payload["status"] as? String ?? "")
    case BridgeProtocol.nativeMessageSent:
      return keys == ["conversationId", "messageId"] && string("conversationId") != nil && string("messageId") != nil
    case BridgeProtocol.nativeOpenUrl:
      return keys == ["url"] && externalURL(payload["url"]) != nil
    case BridgeProtocol.nativeDraftGet:
      return keys == ["key"] && string("key") != nil
    case BridgeProtocol.nativeDraftPut:
      return keys == ["key", "content"] && string("key") != nil
        && (payload["content"] is [String: Any] || payload["content"] is NSNull)
    case BridgeProtocol.nativeImagePut:
      return keys == ["id", "data"] && string("id").map(isImageId) == true && decodeImage(payload["data"]) != nil
    case BridgeProtocol.nativeImageGet:
      return keys == ["id"] && string("id").map(isImageId) == true
    default:
      return false
    }
  }
  /// native.openUrl: an http or https link with a host and no user info, at most 2,048
  /// characters, without spaces or control characters. Anything else is refused.
  nonisolated static func externalURL(_ value: Any?) -> URL? {
    guard let text = value as? String, (1...2048).contains(text.utf16.count),
      text.hasPrefix("https://") || text.hasPrefix("http://"),
      !text.unicodeScalars.contains(where: { $0.value <= 0x20 || (0x7F...0x9F).contains($0.value) || $0.properties.isWhitespace }),
      let url = URL(string: text), let scheme = url.scheme, scheme == "https" || scheme == "http",
      let host = url.host, !host.isEmpty, url.user == nil, url.password == nil
    else { return nil }
    return url
  }
  private static func bridgeError(_ requestId: String, code: String = "INVALID_BRIDGE_MESSAGE") -> [String: Any] {
    [
      "protocol": BridgeProtocol.protocolName, "version": BridgeProtocol.version, "requestId": requestId,
      "type": BridgeProtocol.sdkError, "payload": ["code": code],
    ]
  }
  func bootstrapPayload(code: String, apiURL: URL, session: StoredSession) -> [String: Any] {
    var combined = context
    combined["_cluefolk"] = metadata
    var result: [String: Any] = [
      "code": code, "apiBaseUrl": Self.origin(apiURL), "context": combined, "language": language,
      "navigation": navigation, "unreadCount": unreadCount as Any? ?? NSNull(), "historySyncId": historySyncId,
      "historyPageCount": initialHistory == nil ? 0 : 1,
      "player": [
        "kind": session.kind, "externalUserId": session.externalUserId as Any? ?? NSNull(),
        "claimedExternalId": session.claimedExternalId,
      ],
    ]
    if let appearance { result["appearance"] = appearance.json }
    if let logo { result["logo"] = logo }
    if let historyEventCursor { result["eventCursor"] = historyEventCursor }
    return result
  }
  fileprivate func handle(_ value: [String: Any], from view: WKWebView) async throws -> [String: Any] {
    guard let message = Self.bridgeRequest(value) else {
      let requestId = (value["requestId"] as? String).flatMap { (1...128).contains($0.count) ? $0 : nil }
      return Self.bridgeError(requestId ?? UUID().uuidString)
    }
    let payload = message.payload
    var result: [String: Any] = [:]
    var responseType = BridgeProtocol.sdkAck
    do {
      guard let screen = support, screen.webView === view else { throw CluefolkError.accountChanged }
      let expected = generation
      switch message.type {
      case BridgeProtocol.nativeReady, BridgeProtocol.nativeAuthRequired:
        guard let apiURL = options?.apiURL else { throw CluefolkError.notReady }
        if message.type == BridgeProtocol.nativeReady { screen.widgetStarted() }
        try await ensureSession()
        guard generation == expected, support?.webView === view, var credential = session
        else { throw CluefolkError.accountChanged }
        do {
          result = try await request("/sessions/bootstrap", token: credential.token, at: apiURL)
        } catch CluefolkError.requestFailed(401) {
          dropSession(credential.token)
          try await ensureSession()
          guard generation == expected, support?.webView === view, let renewed = session
          else { throw CluefolkError.accountChanged }
          credential = renewed
          result = try await request("/sessions/bootstrap", token: credential.token, at: apiURL)
        }
        guard generation == expected, support?.webView === view, let active = session, active.token == credential.token
        else { throw CluefolkError.accountChanged }
        guard let code = result["bootstrapCode"] as? String, !code.isEmpty
        else { throw CluefolkError.invalidResponse }
        result = bootstrapPayload(code: code, apiURL: apiURL, session: active)
        responseType = BridgeProtocol.sdkBootstrap
      case BridgeProtocol.nativeDraftGet, BridgeProtocol.nativeDraftPut:
        guard let options, let player = session?.playerId,
          let key = payload["key"] as? String, key == "new" || UUID(uuidString: key) != nil else { throw CluefolkError.invalidResponse }
        let namespace = Self.storageNamespace(options, player: player)
        let revision = accountData.revision
        do {
          let put = message.type == BridgeProtocol.nativeDraftPut
          var serialized: Data?
          if put {
            if let content = payload["content"] as? [String: Any] {
              guard Set(content.keys).isSubset(of: Self.draftFields) else { throw CluefolkError.invalidResponse }
              serialized = try JSONSerialization.data(withJSONObject: content)
              guard serialized!.count <= 102_400 else { throw CluefolkError.invalidResponse }
            }
          }
          let content = serialized
          let data = try await accountDataWork(generation: expected) {
            if put {
              try await SecureDraftStore.shared.write(namespace: namespace, key: key, content: content)
              return nil
            }
            return try await SecureDraftStore.shared.read(namespace: namespace, key: key)
          }.value
          guard generation == expected, accountData.revision == revision, support?.webView === view
          else { throw CluefolkError.accountChanged }
          if !put, let data {
            result["content"] = try JSONSerialization.jsonObject(with: data)
          } else if !put { result["content"] = NSNull() }
        } catch CluefolkError.accountChanged {
          throw CluefolkError.accountChanged
        } catch {
          responseType = BridgeProtocol.sdkError
          result = ["code": "DRAFT_STORAGE_UNAVAILABLE"]
        }
      case BridgeProtocol.nativeImagePut, BridgeProtocol.nativeImageGet:
        (responseType, result) = try await image(message.type, payload, from: view, generation: expected)
      case BridgeProtocol.nativeHistoryPage:
        guard payload["syncId"] as? String == historySyncId, payload["index"] as? Int == 0,
          let initialHistory else { throw CluefolkError.invalidResponse }
        result = initialHistory
      case BridgeProtocol.nativeClose: close()
      case BridgeProtocol.nativeUnreadCountChanged:
        guard let count = payload["count"] as? Int, count >= 0 else {
          throw CluefolkError.invalidResponse
        }
        notifyUnreadChanged(count)
      case BridgeProtocol.nativeConversationCreated:
        eventListener?.onCluefolkConversationCreated(try identifier(payload, "conversationId"))
      case BridgeProtocol.nativeConversationStatusChanged:
        guard let status = payload["status"] as? String,
          BridgeProtocol.conversationStatuses.contains(status) else { throw CluefolkError.invalidResponse }
        eventListener?.onCluefolkConversationStatusChanged(try identifier(payload, "conversationId"), status: status)
      case BridgeProtocol.nativeMessageSent:
        eventListener?.onCluefolkMessageSent(try identifier(payload, "conversationId"), messageId: try identifier(payload, "messageId"))
      case BridgeProtocol.nativeOpenUrl:
        // Outside the game, in the system browser; the support page itself never navigates away.
        guard let url = Self.externalURL(payload["url"]) else { throw CluefolkError.invalidResponse }
        UIApplication.shared.open(url, options: [:], completionHandler: nil)
      default: throw UnsupportedCommand()
      }
    } catch {
      responseType = BridgeProtocol.sdkError
      if case CluefolkError.invalidResponse = error {
        result = ["code": "INVALID_BRIDGE_MESSAGE"]
      } else if error is UnsupportedCommand {
        result = ["code": "UNSUPPORTED_COMMAND"]
      } else {
        result = ["code": Self.errorCode(error)]
      }
    }
    return [
      "protocol": BridgeProtocol.protocolName, "version": BridgeProtocol.version, "requestId": message.id,
      "type": responseType, "payload": result,
    ]
  }
  /// Drafts and image copies of one account: project, API origin and player.
  static func storageNamespace(_ options: CluefolkOptions, player: String) -> String {
    options.projectId + "/" + origin(options.apiURL) + "/" + player
  }
  /// native.imagePut / native.imageGet: the player's own sent images, kept as encrypted
  /// previews on this device and bound to the current account.
  private func image(
    _ type: String, _ payload: [String: Any], from view: WKWebView, generation expected: UUID
  ) async throws -> (String, [String: Any]) {
    guard isReady, let options, let player = session?.playerId else {
      return (BridgeProtocol.sdkError, ["code": "NOT_AUTHENTICATED"])
    }
    let put = type == BridgeProtocol.nativeImagePut
    guard Set(payload.keys) == (put ? ["id", "data"] : ["id"]), let id = payload["id"] as? String,
      Self.isImageId(id) else { throw CluefolkError.invalidResponse }
    let upload = put ? Self.decodeImage(payload["data"]) : nil
    if put && upload == nil { throw CluefolkError.invalidResponse }
    let namespace = Self.storageNamespace(options, player: player)
    let revision = accountData.revision
    var stored: Data?
    var failed = false
    do {
      stored = try await accountDataWork(generation: expected) {
        if let upload {
          try await SecureImageStore.shared.write(namespace: namespace, id: id, data: upload)
          return nil
        }
        return try await SecureImageStore.shared.read(namespace: namespace, id: id)
      }.value
    } catch { failed = true }
    // A reply for a previous account or page is dropped.
    guard generation == expected, accountData.revision == revision, support?.webView === view
    else { throw CluefolkError.accountChanged }
    if failed { return (BridgeProtocol.sdkError, ["code": "IMAGE_STORAGE_UNAVAILABLE"]) }
    if put { return (BridgeProtocol.sdkAck, [:]) }
    return (BridgeProtocol.sdkAck, ["data": stored.map { $0.base64EncodedString() as Any } ?? NSNull()])
  }
  /// The attachment ID: a lowercase UUID.
  nonisolated static func isImageId(_ id: String) -> Bool { SecureImageStore.isImageId(id) }
  /// A JPEG preview: standard base64 (padding optional) of at most 120,000 characters,
  /// decoding to at most 90,000 bytes that start with FF D8 FF.
  nonisolated static func decodeImage(_ value: Any?) -> Data? {
    guard let text = value as? String, text.utf8.count <= 120_000 else { return nil }
    let padding = text.utf8.reversed().prefix { $0 == UInt8(ascii: "=") }.count
    let digits = text.utf8.dropLast(padding)
    let alphabet = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".utf8)
    guard !digits.isEmpty, padding <= 2, digits.count % 4 != 1, digits.allSatisfy(alphabet.contains),
      let data = Data(base64Encoded: String(decoding: digits, as: UTF8.self) + String(repeating: "=", count: (4 - digits.count % 4) % 4)),
      SecureImageStore.isJPEG(data)
    else { return nil }
    return data
  }
  private func identifier(_ payload: [String: Any], _ key: String) throws -> String {
    guard let value = payload[key] as? String, (1...128).contains(value.count) else { throw CluefolkError.invalidResponse }
    return value
  }
  private func request(
    _ path: String, method: String = "POST", token: String? = nil, body: [String: Any]? = nil,
    at apiURL: URL
  ) async throws -> [String: Any] {
    guard let url = URL(string: Self.origin(apiURL) + "/v1/sdk" + path) else {
      throw CluefolkError.invalidConfiguration
    }
    var request = URLRequest(url: url)
    request.httpMethod = method
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    if let token { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
    if let body { request.httpBody = try JSONSerialization.data(withJSONObject: body) }
    let (bytes, response) = try await network.bytes(for: request)
    let task = bytes.task
    guard let http = response as? HTTPURLResponse else {
      task.cancel()
      throw CluefolkError.invalidResponse
    }
    guard response.expectedContentLength <= Int64(Self.maxResponseBytes) else {
      task.cancel()
      throw CluefolkError.invalidResponse
    }
    let data: Data
    do {
      data = try await Self.boundedResponseData(bytes)
    } catch {
      task.cancel()
      throw error
    }
    guard (200..<300).contains(http.statusCode) else {
      let failure = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
      if http.statusCode == 403, (failure?["error"] as? [String: Any])?["code"] as? String == "IDENTITY_REQUIRED" {
        throw CluefolkError.identityRequired
      }
      throw CluefolkError.requestFailed(http.statusCode)
    }
    guard let result = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    else { throw CluefolkError.invalidResponse }
    return result
  }
  nonisolated static func boundedResponseData<S: AsyncSequence>(
    _ bytes: S, limit: Int = maxResponseBytes
  ) async throws -> Data where S.Element == UInt8 {
    var data = Data()
    data.reserveCapacity(min(limit, 65_536))
    for try await byte in bytes {
      guard data.count < limit else { throw CluefolkError.invalidResponse }
      data.append(byte)
    }
    return data
  }
  private func emitError(_ error: Error) { eventListener?.onCluefolkError(Self.errorCode(error)) }
  private static func errorCode(_ error: Error) -> String {
    if let error = error as? CluefolkError { return error.sdkCode }
    if error is URLError { return "NETWORK_UNAVAILABLE" }
    return "SUPPORT_UNAVAILABLE"
  }
  private func requireReady() -> Bool {
    guard isReady else {
      eventListener?.onCluefolkError("NOT_READY")
      return false
    }
    return true
  }
  nonisolated private static func parseDate(_ string: String) -> Date? {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f.date(from: string) ?? ISO8601DateFormatter().date(from: string)
  }
  /// 32 random bytes, base64url without padding (43 characters).
  nonisolated static func makeInstallSecret() -> String? {
    var bytes = [UInt8](repeating: 0, count: 32)
    guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { return nil }
    return Data(bytes).base64EncodedString().replacingOccurrences(of: "+", with: "-")
      .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
  }
  private static func installAccount(_ options: CluefolkOptions) -> String {
    let binding = [options.projectId, origin(options.apiURL)].joined(separator: "\n")
    return "install-" + SHA256.hash(data: Data(binding.utf8)).map { String(format: "%02x", $0) }.joined()
  }
  nonisolated private static func keychainQuery(_ account: String) -> [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "com.cluefolk.sdk",
      kSecAttrAccount as String: account,
    ]
  }
  nonisolated private static func keychainRead(_ account: String) -> (status: OSStatus, data: Data?) {
    var q = keychainQuery(account)
    q[kSecReturnData as String] = true
    q[kSecMatchLimit as String] = kSecMatchLimitOne
    var result: CFTypeRef?
    let status = SecItemCopyMatching(q as CFDictionary, &result)
    return (status, result as? Data)
  }
  nonisolated private static func keychainWrite(_ account: String, _ data: Data?) -> Bool {
    let query = keychainQuery(account)
    return KeychainValue.write(data, update: { value in
      SecItemUpdate(query as CFDictionary, [kSecValueData as String: value] as CFDictionary)
    }, insert: { value in
      var insert = query
      insert[kSecValueData as String] = value
      insert[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
      return SecItemAdd(insert as CFDictionary, nil)
    }, remove: { SecItemDelete(query as CFDictionary) })
  }
  nonisolated private static func readInstallSecret(_ account: String) -> String? {
    let stored = keychainRead(account)
    if let data = stored.data, let value = String(data: data, encoding: .utf8), value.count == 43 { return value }
    // Only a confirmed miss creates a secret: a locked Keychain must not replace this device's player.
    guard stored.status == errSecItemNotFound || stored.status == errSecSuccess, let value = makeInstallSecret(),
      keychainWrite(account, Data(value.utf8))
    else { return nil }
    return value
  }
  private func persist(_ session: StoredSession?, _ lastVerified: String?) throws {
    guard let options else { throw CluefolkError.notReady }
    var data: Data?
    if session != nil || lastVerified != nil {
      data = try JSONEncoder().encode(StoredAccount(
        project: options.projectId, apiOrigin: Self.origin(options.apiURL),
        session: session, lastVerifiedExternalId: lastVerified))
    }
    guard Self.keychainWrite("native-session", data) else { throw CluefolkError.storageUnavailable }
  }
  nonisolated private static func readAccount() -> StoredAccount? {
    guard let data = keychainRead("native-session").data else { return nil }
    return try? JSONDecoder().decode(StoredAccount.self, from: data)
  }
}

@MainActor
final class SupportController: UIViewController, WKNavigationDelegate,
  WKScriptMessageHandlerWithReply
{
  let sdk: Cluefolk
  let url = WidgetSchemeHandler.entry
  /// Serves the widget built into the SDK for the API origin of the options.
  private let widget: WidgetSchemeHandler
  private(set) var webView: WKWebView!
  /// A native way out while the support page has not started (no native.ready within
  /// `readyTimeout` seconds after presenting); the page has its own close button once it runs.
  private(set) var closeButton: UIButton!
  var readyTimeout: TimeInterval = 15
  private var started = false
  private var readyTimer: Task<Void, Never>?
  /// The game's orientations and its current one: support turns the way the
  /// game does — landscape, portrait or both.
  private let game: (mask: UIInterfaceOrientationMask, current: UIInterfaceOrientation)
  init(
    sdk: Cluefolk, apiURL: URL,
    game: (mask: UIInterfaceOrientationMask, current: UIInterfaceOrientation) = (.all, .portrait)
  ) {
    self.sdk = sdk
    self.game = game
    widget = WidgetSchemeHandler(apiURL: apiURL)
    super.init(nibName: nil, bundle: nil)
  }
  override var supportedInterfaceOrientations: UIInterfaceOrientationMask { game.mask }
  override var preferredInterfaceOrientationForPresentation: UIInterfaceOrientation { game.current }
  /// The orientations of the game's window: what the app allows for it, what its root
  /// screen supports and the current one.
  static func orientations(of controller: UIViewController, free: Bool = false)
    -> (mask: UIInterfaceOrientationMask, current: UIInterfaceOrientation)
  {
    let window = controller.view.window
    return orientations(
      app: window.map { UIApplication.shared.supportedInterfaceOrientations(for: $0) } ?? .all,
      game: (window?.rootViewController ?? controller).supportedInterfaceOrientations,
      now: window?.windowScene?.interfaceOrientation ?? .unknown, free: free)
  }
  /// By default what the app allows and the game supports; with free rotation everything
  /// the app allows. The start orientation is the current one when allowed, and always one of them.
  static func orientations(
    app: UIInterfaceOrientationMask, game: UIInterfaceOrientationMask, now: UIInterfaceOrientation,
    free: Bool
  ) -> (mask: UIInterfaceOrientationMask, current: UIInterfaceOrientation) {
    let both = app.intersection(game)
    let mask = free || both.isEmpty ? app : both
    let order: [(UIInterfaceOrientation, UIInterfaceOrientationMask)] = [
      (.portrait, .portrait), (.landscapeRight, .landscapeRight),
      (.landscapeLeft, .landscapeLeft), (.portraitUpsideDown, .portraitUpsideDown),
    ]
    let current =
      order.first { $0.0 == now && mask.contains($0.1) }?.0
      ?? order.first { mask.contains($0.1) }?.0 ?? .portrait
    return (mask, current)
  }
  required init?(coder: NSCoder) { nil }
  override func loadView() {
    let config = WKWebViewConfiguration()
    config.websiteDataStore = .nonPersistent()
    config.preferences.javaScriptCanOpenWindowsAutomatically = false
    config.setURLSchemeHandler(widget, forURLScheme: WidgetSchemeHandler.scheme)
    config.userContentController.addScriptMessageHandler(
      self, contentWorld: .page, name: "cluefolk")
    let container = UIView()
    container.backgroundColor = .systemBackground
    webView = WKWebView(frame: container.bounds, configuration: config)
    webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    webView.navigationDelegate = self
    if #available(iOS 16.4, *) { webView.isInspectable = false }
    container.addSubview(webView)
    let close = UIButton(type: .close)
    close.isHidden = true
    close.translatesAutoresizingMaskIntoConstraints = false
    close.addTarget(self, action: #selector(closeTapped), for: .touchUpInside)
    container.addSubview(close)
    NSLayoutConstraint.activate([
      close.topAnchor.constraint(equalTo: container.safeAreaLayoutGuide.topAnchor, constant: 12),
      close.trailingAnchor.constraint(equalTo: container.safeAreaLayoutGuide.trailingAnchor, constant: -16),
      close.widthAnchor.constraint(greaterThanOrEqualToConstant: 44),
      close.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
    ])
    closeButton = close
    view = container
    webView.load(URLRequest(url: url))
  }
  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    startReadyTimer()
    sdk.supportShown(self)
  }
  override func viewDidDisappear(_ animated: Bool) {
    super.viewDidDisappear(animated)
    if isBeingDismissed || presentingViewController == nil { sdk.supportDismissed(self) }
  }
  static func canPresent(from controller: UIViewController) -> Bool {
    controller.viewIfLoaded?.window != nil && controller.presentedViewController == nil &&
      !controller.isBeingPresented && !controller.isBeingDismissed
  }
  /// Shows the native close button unless the page sends native.ready in time.
  func startReadyTimer() {
    guard !started, readyTimer == nil else { return }
    let delay = UInt64(max(readyTimeout, 0) * 1_000_000_000)
    readyTimer = Task { [weak self] in
      try? await Task.sleep(nanoseconds: delay)
      guard let self, !Task.isCancelled, !self.started else { return }
      self.loadViewIfNeeded()
      self.closeButton.isHidden = false
    }
  }
  /// native.ready: the page runs and shows its own close button.
  func widgetStarted() {
    started = true
    readyTimer?.cancel()
    closeButton?.isHidden = true
  }
  @objc private func closeTapped() {
    if sdk.isPresenting(self) { sdk.close() } else { dismiss(animated: true) }
  }
  func tearDown() {
    readyTimer?.cancel()
    guard let webView else { return }
    webView.configuration.userContentController.removeScriptMessageHandler(
      forName: "cluefolk", contentWorld: .page)
    webView.navigationDelegate = nil
    webView.stopLoading()
  }
  func navigate(_ target: [String: String]) { dispatch("cluefolk:navigate", target) }
  func setLanguage(_ language: String) { dispatch("cluefolk:language", language) }
  private func dispatch(_ name: String, _ value: Any) {
    guard let webView else { return }
    webView.callAsyncJavaScript("window.dispatchEvent(new CustomEvent(name, {detail: value}))",
      arguments: ["name": name, "value": value], in: nil, in: .page, completionHandler: nil)
  }
  func webView(
    _ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
    decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
  ) {
    guard action.targetFrame?.isMainFrame == true, let destination = action.request.url,
      Cluefolk.origin(destination) == Cluefolk.origin(url), destination.user == nil
    else {
      decisionHandler(.cancel)
      return
    }
    decisionHandler(.allow)
  }
  func userContentController(
    _ userContentController: WKUserContentController, didReceive message: WKScriptMessage,
    replyHandler: @escaping (Any?, String?) -> Void
  ) {
    guard message.frameInfo.isMainFrame, message.webView === webView,
      message.frameInfo.securityOrigin.protocol == url.scheme,
      message.frameInfo.securityOrigin.host == url.host,
      (message.frameInfo.securityOrigin.port == 0
        ? (message.frameInfo.securityOrigin.protocol == "https" ? 443 : 80)
        : message.frameInfo.securityOrigin.port)
        == (url.port ?? (url.scheme == "https" ? 443 : 80)),
      let body = message.body as? [String: Any],
      let raw = try? JSONSerialization.data(withJSONObject: body), raw.count <= 131_072
    else {
      replyHandler(nil, "UNTRUSTED_BRIDGE")
      return
    }
    Task {
      do {
        let result = try await sdk.handle(body, from: webView)
        replyHandler(result, nil)
      } catch { replyHandler(nil, "SUPPORT_UNAVAILABLE") }
    }
  }
  func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
    sdk.supportTerminated(self)
  }
}
