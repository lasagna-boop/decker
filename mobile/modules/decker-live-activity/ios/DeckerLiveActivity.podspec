Pod::Spec.new do |s|
  s.name           = 'DeckerLiveActivity'
  s.version        = '1.0.0'
  s.summary        = 'Starts and updates the Decker Lock Screen / Dynamic Island remote.'
  s.author         = 'Decker'
  s.license        = 'MIT'
  s.homepage       = 'https://github.com/lasagna-boop/decker'
  s.platforms      = { :ios => '15.1' }
  s.source         = { git: '' }
  s.static_framework = true

  s.dependency 'ExpoModulesCore'

  s.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES' }
  s.source_files = '**/*.swift'
end
