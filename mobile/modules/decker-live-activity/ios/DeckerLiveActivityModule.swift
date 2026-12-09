import ActivityKit
import ExpoModulesCore

public class DeckerLiveActivityModule: Module {
  public func definition() -> ModuleDefinition {
    Name("DeckerLiveActivity")

    Function("isSupported") { () -> Bool in
      guard #available(iOS 16.2, *) else { return false }
      return ActivityAuthorizationInfo().areActivitiesEnabled
    }

    AsyncFunction("start") { (macName: String, host: String, app: String) async throws in
      guard #available(iOS 16.2, *) else { return }
      let state = DeckerRemoteAttributes.ContentState(app: app, connected: true)
      let running = Activity<DeckerRemoteAttributes>.activities
      if let current = running.first, current.attributes.host == host, current.attributes.macName == macName {
        await current.update(ActivityContent(state: state, staleDate: nil))
        return
      }
      for activity in running {
        await activity.end(nil, dismissalPolicy: .immediate)
      }
      _ = try Activity.request(
        attributes: DeckerRemoteAttributes(macName: macName, host: host),
        content: ActivityContent(state: state, staleDate: nil),
        pushType: nil
      )
    }

    AsyncFunction("update") { (app: String, connected: Bool) async in
      guard #available(iOS 16.2, *) else { return }
      let state = DeckerRemoteAttributes.ContentState(app: app, connected: connected)
      for activity in Activity<DeckerRemoteAttributes>.activities {
        await activity.update(ActivityContent(state: state, staleDate: nil))
      }
    }

    AsyncFunction("end") { () async in
      guard #available(iOS 16.2, *) else { return }
      for activity in Activity<DeckerRemoteAttributes>.activities {
        await activity.end(nil, dismissalPolicy: .immediate)
      }
    }
  }
}
