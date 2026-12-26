Pod::Spec.new do |s|
  s.name           = 'ClearshotCamera'
  s.version        = '2.0.0'
  s.summary        = 'Native camera and live clean-up for Clearshot'
  s.author         = 'Clearshot'
  s.homepage       = 'https://github.com/rebecca002123/clearshot'
  s.license        = 'UNLICENSED'
  s.platforms      = { :ios => '15.1' }
  s.source         = { :git => '' }
  s.static_framework = true
  s.swift_version  = '5.9'
  s.dependency 'ExpoModulesCore'
  s.frameworks     = 'AVFoundation', 'AVKit', 'Metal', 'CoreImage', 'CoreVideo', 'Vision'
  s.source_files   = '*.swift'
  s.resource_bundles = { 'ClearshotShaders' => ['Shaders.metal'] }
  s.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES' }
end
