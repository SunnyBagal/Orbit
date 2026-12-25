import CryptoKit
import Foundation
import Network

struct T3CodeToken: Codable, Equatable, Sendable {
  let value: String
  let expires: Date
}

/// Where the sign-in is kept, one per T3 environment. Probes use one in memory.
protocol T3CodeTokens: Sendable {
  /// Nil means there is none. Throws when the store can't be read just now.
  func read(_ environment: String) throws -> T3CodeToken?
  func save(_ token: T3CodeToken, for environment: String) throws
  /// Nil removes all of them.
  func remove(_ environment: String?) throws
}

/// The login keychain, never synced to other devices.
struct T3CodeKeychain: T3CodeTokens {
  struct Failure: Error { let status: OSStatus }

  private func query(_ environment: String?) -> [CFString: Any] {
    var query: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: "com.sunnybagal.orbit.t3code",
                                  kSecAttrSynchronizable: false]
    query[kSecAttrAccount] = environment
    return query
  }

  func read(_ environment: String) throws -> T3CodeToken? {
    var query = query(environment), item: CFTypeRef?
    query[kSecReturnData] = true
    let status = SecItemCopyMatching(query as CFDictionary, &item)
    if status == errSecItemNotFound { return nil }
    guard status == errSecSuccess, let data = item as? Data else { throw Failure(status: status) }
    return try? JSONDecoder().decode(T3CodeToken.self, from: data)
  }

  func save(_ token: T3CodeToken, for environment: String) throws {
    try remove(environment)
    var item = query(environment)
    item[kSecValueData] = try JSONEncoder().encode(token)
    item[kSecAttrLabel] = "Orbit: T3 Code"
    item[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
    let status = SecItemAdd(item as CFDictionary, nil)
    guard status == errSecSuccess else { throw Failure(status: status) }
  }

  func remove(_ environment: String?) throws {
    var query = query(environment)
    query[kSecMatchLimit] = kSecMatchLimitAll
    let status = SecItemDelete(query as CFDictionary)
    guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure(status: status) }
  }
}

/// Takes the browser's one visit at the end of a sign-in.
protocol T3CodeDoor: Sendable {
  /// Listens on 127.0.0.1 and gives the port. `answer` gets a request's first line; nil means "not found".
  func open(_ answer: @escaping @Sendable (String) -> String?) async throws -> UInt16
  func close()
}

/// Used once. All state stays on its queue.
final class T3CodeLoopback: T3CodeDoor, @unchecked Sendable {
  private let queue = DispatchQueue(label: "orbit.t3code.sign-in")
  private var listener: NWListener?
  private var visits: [ObjectIdentifier: NWConnection] = [:]

  func open(_ answer: @escaping @Sendable (String) -> String?) async throws -> UInt16 {
    let setup = NWParameters.tcp
    setup.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
    let listener = try NWListener(using: setup)
    return try await withCheckedThrowingContinuation { ready in
      queue.async {
        self.listener = listener
        listener.newConnectionHandler = { visit in
          // Silent strangers can't keep the browser out.
          if self.visits.count >= 8, let old = self.visits.first?.value { self.drop(old) }
          self.visits[ObjectIdentifier(visit)] = visit
          visit.start(queue: self.queue)
          self.read(visit, Data(), answer)
        }
        listener.stateUpdateHandler = { state in
          switch state {
          case .ready: ready.resume(returning: listener.port?.rawValue ?? 0)
          case .failed(let error): ready.resume(throwing: error)
          case .cancelled: ready.resume(throwing: CancellationError())
          default: return
          }
          listener.stateUpdateHandler = nil
        }
        listener.start(queue: self.queue)
      }
    }
  }

  private func read(_ visit: NWConnection, _ sofar: Data, _ answer: @escaping @Sendable (String) -> String?) {
    visit.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { part, _, over, error in
      let data = sofar + (part ?? Data())
      guard data.range(of: Data("\r\n\r\n".utf8)) != nil else {
        if over || error != nil || data.count > 16_384 { return self.drop(visit) }
        return self.read(visit, data, answer)
      }
      let line = String(decoding: data.prefix { $0 != 13 }, as: UTF8.self)
      let page = answer(line), text = page ?? "Not found"
      let reply = "HTTP/1.1 \(page == nil ? "404 Not Found" : "200 OK")\r\nContent-Type: text/plain; charset=utf-8\r\n" +
        "Content-Length: \(text.utf8.count)\r\nCache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nConnection: close\r\n\r\n" + text
      self.visits[ObjectIdentifier(visit)] = nil // so closing the door doesn't cut this page off
      visit.send(content: Data(reply.utf8), completion: .contentProcessed { _ in visit.cancel() })
    }
  }

  private func drop(_ visit: NWConnection) {
    visits[ObjectIdentifier(visit)] = nil
    visit.cancel()
  }

  func close() {
    queue.async {
      self.listener?.cancel()
      self.listener = nil
      self.visits.values.forEach { $0.cancel() }
      self.visits = [:]
    }
  }
}

/// One sign-in: OAuth with PKCE, as T3's MCP endpoint asks for it.
struct T3CodeSignIn: Sendable {
  enum Outcome: Equatable, Sendable {
    case done, notRunning, denied
    case tooMuch // more than Read only was picked, so Orbit gave it back
    case tooMuchLeft // the same, but T3 didn't take it back, so it's still in T3's list
    case needsUpdate // T3 has no such sign-in yet
    case timedOut, failed
  }
  enum Visit: Equatable, Sendable { case code(String), denied }

  static let scope = "orchestration:read"
  let origin: String
  let verifier = Self.random(), state = Self.random()

  static func random() -> String {
    var source = SystemRandomNumberGenerator()
    return base64(Data((0..<32).map { _ in UInt8.random(in: .min ... .max, using: &source) }))
  }

  static func base64(_ data: Data) -> String {
    data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
      .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
  }

  var challenge: String { Self.base64(Data(SHA256.hash(data: Data(verifier.utf8)))) }

  static func form(_ fields: KeyValuePairs<String, String>) -> String {
    let plain = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
    return fields.map { $0.key + "=" + ($0.value.addingPercentEncoding(withAllowedCharacters: plain) ?? "") }.joined(separator: "&")
  }

  func post(_ path: String, _ fields: KeyValuePairs<String, String>) throws -> URLRequest {
    var request = try T3CodeWire.request(origin, path)
    request.httpMethod = "POST"
    request.httpBody = Data(Self.form(fields).utf8)
    request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
    return request
  }

  func register(_ back: String) throws -> URLRequest {
    var request = try T3CodeWire.request(origin, "/oauth/mcp/register")
    request.httpMethod = "POST"
    request.httpBody = try JSONSerialization.data(withJSONObject: [
      "client_name": "Soltro", "redirect_uris": [back], "token_endpoint_auth_method": "none"
    ] as [String: Any])
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    return request
  }

  func page(client: String, back: String) -> URL? {
    URL(string: origin + "/oauth/mcp/authorize?" + Self.form([
      "response_type": "code", "client_id": client, "redirect_uri": back, "state": state,
      "code_challenge": challenge, "code_challenge_method": "S256", "resource": origin + "/mcp"
    ]))
  }

  /// What a visit to the door says. Nil for any that isn't the end of this very sign-in.
  func visit(_ line: String) -> Visit? {
    let words = line.split(separator: " ")
    guard words.count == 3, words[0] == "GET", words[1].hasPrefix("/callback?"),
          let items = URLComponents(string: String(words[1]))?.queryItems else { return nil }
    func only(_ name: String) -> String? {
      let found = items.filter { $0.name == name }
      return found.count == 1 ? found[0].value : nil
    }
    guard only("state") == state, only("iss") == origin else { return nil }
    if let code = only("code"), !code.isEmpty { return .code(code) }
    return only("error") == nil ? nil : .denied
  }

  struct Client: Decodable { let client_id: String }

  struct Grant: Decodable {
    let access_token, token_type, scope: String
    let expires_in: Double

    /// Safe to put in a header.
    var usable: Bool {
      token_type.lowercased() == "bearer" && (1...8_192).contains(access_token.utf8.count) &&
        access_token.utf8.allSatisfy { (33...126).contains($0) } && expires_in > 0
    }
  }
}
