import AppIntents
import Foundation

/// Runs inside the widget extension when a Lock Screen / Dynamic Island button is tapped,
/// so it works even when the Decker app isn't running. The agent accepts media ids only.
struct DeckerRemoteIntent: AppIntent {
  static var title: LocalizedStringResource = "Decker remote button"
  static var isDiscoverable: Bool = false

  @Parameter(title: "Action") var action: String
  @Parameter(title: "Host") var host: String

  init() {}

  init(action: String, host: String) {
    self.action = action
    self.host = host
  }

  func perform() async throws -> some IntentResult {
    guard let url = URL(string: "\(host)/remote/\(action)") else { return .result() }
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.timeoutInterval = 4
    _ = try? await URLSession.shared.data(for: request)
    return .result()
  }
}
