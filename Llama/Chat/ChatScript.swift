import WebKit
import os

/// A page script from `Chat/Scripts`: a function of one config object, run at document start.
enum ChatScript {
  private static let logger = Logger(subsystem: Logging.subsystem, category: "ChatScript")

  static func userScript(_ name: String, config: [String: Any]) -> WKUserScript {
    WKUserScript(source: source(name, config: config), injectionTime: .atDocumentStart, forMainFrameOnly: true)
  }

  private static func source(_ name: String, config: [String: Any]) -> String {
    guard let url = Bundle.main.url(forResource: name, withExtension: "js"),
      let function = try? String(contentsOf: url, encoding: .utf8),
      let json = try? JSONSerialization.data(withJSONObject: config),
      let argument = String(data: json, encoding: .utf8)
    else {
      logger.fault("Chat script \(name, privacy: .public).js is missing")
      return ""
    }
    let trimmed = function.trimmingCharacters(in: .whitespacesAndNewlines)
    return "(\n\(trimmed.hasSuffix(";") ? String(trimmed.dropLast()) : trimmed)\n)(\(argument));"
  }
}
