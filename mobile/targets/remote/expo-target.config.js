/** @type {import('@bacons/apple-targets/app.plugin').Config} */
module.exports = {
  type: 'widget',
  name: 'DeckerRemote',
  displayName: 'Decker Remote',
  bundleIdentifier: '.remote',
  // Interactive Live Activity buttons (Button(intent:)) need iOS 17.
  deploymentTarget: '17.0',
  frameworks: ['SwiftUI', 'WidgetKit', 'ActivityKit', 'AppIntents'],
  colors: {
    $accent: '#d4a24c',
    $widgetBackground: '#120e0a',
  },
};
