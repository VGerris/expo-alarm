require 'json'

package = JSON.parse(File.read(File.join(__dir__, '..', 'package.json')))

Pod::Spec.new do |s|
  s.name           = 'ExpoAlarm'
  s.version        = package['version']
  s.summary        = package['description']
  s.description    = package['description']
  s.license        = package['license']
  s.author         = package['author']
  s.homepage       = package['homepage']
  s.platforms      = {
    :ios => '15.1',
    :tvos => '15.1'
  }
  s.swift_version  = '5.4'
  s.source         = { git: 'https://github.com/VGerris/expo-alarm' }
  s.static_framework = true

  s.dependency 'ExpoModulesCore'

  # AlarmKit is iOS 26+; weak-link so the binary still loads on older iOS.
  s.weak_frameworks = 'AlarmKit'

  # Swift/Objective-C compatibility
  s.pod_target_xcconfig = {
    'DEFINES_MODULE' => 'YES',
  }

  s.source_files = "**/*.{h,m,mm,swift,hpp,cpp}"

  # Bundle alarm sound file for notification sounds
  s.resource_bundles = {
    'ExpoAlarmResources' => ['Resources/**/*.mp3']
  }
  s.prepare_command = 'mkdir -p Resources'
end
