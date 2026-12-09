import ActivityKit
import Foundation

// Must stay byte-for-byte identical to modules/decker-live-activity/ios/DeckerRemoteAttributes.swift:
// ActivityKit matches the app's and the widget's attribute types by name and Codable shape.
@available(iOS 16.1, *)
struct DeckerRemoteAttributes: ActivityAttributes {
  struct ContentState: Codable, Hashable {
    var app: String
    var connected: Bool
  }

  var macName: String
  /// Agent base URL, e.g. "http://192.168.1.20:4242".
  var host: String
}
