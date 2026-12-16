import Foundation
import WebKit

/// Pairs whatever shows the chat with the server's agent, so Agent mode works
/// without the WebUI's "Pair with llama-server" dialog.
///
/// An engine with the agent (on by default there) only lets a paired browser
/// use it, and pairs through a single-use link it prints to its output --
/// which nobody sees when the app runs the server. So the app launches the
/// server with an agent key of its own, and the key buys pairing codes
/// (`POST /agent/token`) for the chat it is about to open.
///
/// The agent runs commands on this Mac, so the key and the codes are secrets:
/// the key goes to the server through its environment, never its arguments,
/// and neither is logged or shown.
///
/// Everything here fails quietly into "not paired": an engine without the
/// agent has none of these routes, and the chat then opens as it always did.
@MainActor
enum AgentPairing {
  nonisolated static let keyVariable = "LLAMA_ARG_AGENT_KEY"

  /// One key per app run rather than per server start: the server restarts
  /// on most setting changes, and a new key would unpair every open chat.
  private static let generatedKey: String = {
    var generator = SystemRandomNumberGenerator()
    return (0..<4).map { _ in String(generator.next() as UInt64, radix: 16) }.joined()
  }()

  /// The agent key of the server process, or nil when it runs without an agent.
  private static var key: String?

  /// Web apps already handed a pairing link for `key`.
  private static var pairedApps: Set<String> = []

  /// Settles the agent key for a server about to launch, adding the app's own
  /// to `environment` unless the user's arguments or environment decide it.
  static func serverWillLaunch(arguments: [String], environment: inout [String: String]) {
    let newKey: String?
    switch launchKey(arguments: arguments, environment: environment) {
    case .none:
      newKey = nil
    case .user(let userKey):
      newKey = userKey
    case .generated:
      environment[keyVariable] = generatedKey
      newKey = generatedKey
    }
    if newKey != key { pairedApps = [] }
    key = newKey
  }

  enum LaunchKey: Equatable {
    /// The agent is turned off: nothing to pair with.
    case none
    /// The user set a key, which the app uses as it is.
    case user(String)
    case generated
  }

  /// Reads the launch the way llama.cpp does: arguments win over environment,
  /// and the last occurrence of a flag wins.
  nonisolated static func launchKey(arguments: [String], environment: [String: String]) -> LaunchKey {
    let off: Set<String> = ["off", "disabled", "false", "0"]
    var enabled = environment["LLAMA_ARG_NO_AGENT"] == nil && !off.contains(environment["LLAMA_ARG_AGENT"] ?? "")
    var userKey = environment[keyVariable]
    for (index, argument) in arguments.enumerated() {
      // llama.cpp reads `--agent_key` as `--agent-key`.
      switch argument.hasPrefix("--") ? argument.replacingOccurrences(of: "_", with: "-") : argument {
      case "--agent", "-ag": enabled = true
      case "--no-agent", "-no-ag": enabled = false
      case "--agent-key" where index + 1 < arguments.count: userKey = arguments[index + 1]
      default: break
      }
    }
    guard enabled else { return .none }
    // The server replaces an empty key with one of its own.
    if let userKey, !userKey.isEmpty { return .user(userKey) }
    return .generated
  }

  // MARK: - Pairing

  /// `url` with a pairing code for the WebUI to redeem as it loads, or nil
  /// when there is nothing to pair with.
  ///
  /// The WebUI swaps the code for the route `#/`, so a link that names a route
  /// of its own is left without one rather than losing its place.
  static func link(for url: URL) async -> URL? {
    guard url.fragment == nil, let code = await code() else { return nil }
    return pairingLink(url, code: code)
  }

  nonisolated static func pairingLink(_ url: URL, code: String) -> URL? {
    guard url.fragment == nil, var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
    else { return nil }
    components.fragment = "agent-pair=\(code)"
    return components.url
  }

  /// Whether the web app has yet to get a pairing link from this server.
  /// Handed, not redeemed: the app can't see what the web app did with it.
  static func needsPairing(app: String) -> Bool {
    key != nil && !pairedApps.contains(app)
  }

  static func didPair(app: String) {
    pairedApps.insert(app)
  }

  /// Pairs a web view the app owns, with no link: the app redeems a code
  /// itself and gives the store the cookie the server answers with. `origin`
  /// is where the web view loads the WebUI from, as the cookie belongs to
  /// that host.
  static func pair(_ store: WKHTTPCookieStore, origin: URL) async {
    guard let code = await code() else { return }
    var request = request("agent/auth")
    request.httpBody = Data(code.utf8)
    guard let (_, response) = try? await session.data(for: request),
      let response = response as? HTTPURLResponse, response.statusCode == 200,
      let headers = response.allHeaderFields as? [String: String]
    else { return }
    for cookie in HTTPCookie.cookies(withResponseHeaderFields: headers, for: origin) {
      await store.setCookie(cookie)
    }
  }

  /// A single-use pairing code, or nil: no agent, an older engine, a server
  /// that doesn't answer, or one that refuses (401 with another key, 429 with
  /// too many codes out).
  private static func code() async -> String? {
    // Only from a server this app is running: on a port someone else holds,
    // the request would hand them the key.
    guard let key, LlamaServer.shared.isRunning else { return nil }
    var request = request("agent/token")
    request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
    guard let (data, response) = try? await session.data(for: request),
      (response as? HTTPURLResponse)?.statusCode == 200,
      let token = (try? JSONDecoder().decode([String: String].self, from: data))?["token"],
      !token.isEmpty
    else { return nil }
    return token
  }

  /// Always loopback, like `LlamaServerAPI`: codes aren't tied to the address
  /// they were asked on, so one made here pairs a browser on any of them.
  private static func request(_ endpoint: String) -> URLRequest {
    var request = URLRequest(url: URL(string: "http://127.0.0.1:\(LlamaServer.port)/\(endpoint)")!)
    request.httpMethod = "POST"
    // Short, as opening the chat waits for it. A local server answers at once.
    request.timeoutInterval = 1
    return request
  }

  /// Keeps nothing: no cache, and no cookie jar to hold the web view's credential.
  private static let session: URLSession = {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.urlCache = nil
    configuration.httpCookieStorage = nil
    return URLSession(configuration: configuration)
  }()

  // MARK: - Logging

  /// The server prints a pairing link of its own until a browser pairs, and
  /// the app logs what the server prints. Its code pairs like any other.
  nonisolated static func redactingCodes(in output: String) -> String {
    output.replacingOccurrences(
      of: #"agent-pair=\S+"#, with: "agent-pair=<redacted>", options: .regularExpression)
  }
}
