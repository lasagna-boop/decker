import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

private enum Palette {
  static let amber = Color(red: 0.831, green: 0.635, blue: 0.298)
  static let cream = Color(red: 0.957, green: 0.894, blue: 0.776)
  static let creamDim = Color(red: 0.706, green: 0.627, blue: 0.510)
  static let ink = Color(red: 0.071, green: 0.055, blue: 0.039)
  static let key = Color(red: 0.165, green: 0.129, blue: 0.090)
  static let ember = Color(red: 0.878, green: 0.408, blue: 0.290)
}

private struct RemoteKey: View {
  let symbol: String
  let action: String
  let host: String
  var size: CGFloat = 44
  var prominent = false
  let label: String

  var body: some View {
    Button(intent: DeckerRemoteIntent(action: action, host: host)) {
      Image(systemName: symbol)
        .font(.system(size: prominent ? size * 0.42 : size * 0.36, weight: .semibold))
        .foregroundStyle(prominent ? Palette.ink : Palette.cream)
        .frame(width: size, height: size)
        .background(Circle().fill(prominent ? Palette.amber : Palette.key))
    }
    .buttonStyle(.plain)
    .accessibilityLabel(label)
  }
}

private struct StatusLine: View {
  let macName: String
  let state: DeckerRemoteAttributes.ContentState

  var body: some View {
    HStack(spacing: 6) {
      Circle()
        .fill(state.connected ? Palette.amber : Palette.ember)
        .frame(width: 6, height: 6)
      Text(macName)
        .font(.system(size: 13, weight: .semibold))
        .foregroundStyle(Palette.cream)
      if !state.app.isEmpty {
        Text("· \(state.app)")
          .font(.system(size: 13))
          .foregroundStyle(Palette.creamDim)
      }
    }
    .lineLimit(1)
  }
}

private struct TransportRow: View {
  let host: String
  var keySize: CGFloat = 44

  var body: some View {
    HStack(spacing: 0) {
      RemoteKey(symbol: "speaker.wave.1.fill", action: "volume-down", host: host, size: keySize, label: "Volume down")
      Spacer(minLength: 4)
      RemoteKey(symbol: "gobackward.5", action: "video-seek-back", host: host, size: keySize, label: "Back 5 seconds")
      Spacer(minLength: 4)
      RemoteKey(symbol: "playpause.fill", action: "video-play-pause", host: host, size: keySize + 10, prominent: true, label: "Play or pause")
      Spacer(minLength: 4)
      RemoteKey(symbol: "goforward.5", action: "video-seek-forward", host: host, size: keySize, label: "Forward 5 seconds")
      Spacer(minLength: 4)
      RemoteKey(symbol: "speaker.wave.3.fill", action: "volume-up", host: host, size: keySize, label: "Volume up")
    }
  }
}

struct DeckerRemoteLiveActivity: Widget {
  var body: some WidgetConfiguration {
    ActivityConfiguration(for: DeckerRemoteAttributes.self) { context in
      VStack(alignment: .leading, spacing: 12) {
        HStack {
          StatusLine(macName: context.attributes.macName, state: context.state)
          Spacer()
          Button(intent: DeckerRemoteIntent(action: "mute", host: context.attributes.host)) {
            Image(systemName: "speaker.slash.fill")
              .font(.system(size: 13, weight: .semibold))
              .foregroundStyle(Palette.creamDim)
              .frame(width: 30, height: 24)
          }
          .buttonStyle(.plain)
          .accessibilityLabel("Mute")
        }
        TransportRow(host: context.attributes.host)
      }
      .padding(.horizontal, 18)
      .padding(.vertical, 14)
      .activityBackgroundTint(Palette.ink.opacity(0.92))
      .activitySystemActionForegroundColor(Palette.cream)
    } dynamicIsland: { context in
      DynamicIsland {
        DynamicIslandExpandedRegion(.center) {
          StatusLine(macName: context.attributes.macName, state: context.state)
        }
        DynamicIslandExpandedRegion(.bottom) {
          TransportRow(host: context.attributes.host, keySize: 40)
            .padding(.top, 6)
        }
      } compactLeading: {
        Image(systemName: "playpause.fill")
          .foregroundStyle(Palette.amber)
      } compactTrailing: {
        Circle()
          .fill(context.state.connected ? Palette.amber : Palette.ember)
          .frame(width: 8, height: 8)
      } minimal: {
        Image(systemName: "playpause.fill")
          .foregroundStyle(Palette.amber)
      }
      .keylineTint(Palette.amber)
    }
  }
}
