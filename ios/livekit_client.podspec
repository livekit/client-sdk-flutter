Pod::Spec.new do |s|
  s.name                = 'livekit_client'
  s.version             = '2.15.0'
  s.summary             = 'Open source platform for real-time audio and video.'
  s.description         = 'Open source platform for real-time audio and video.'
  s.homepage            = 'https://livekit.io/'
  s.license             = { :file => '../LICENSE' }
  s.author              = { 'LiveKit' => 'contact@livekit.io' }
  s.source              = { :path => '.' }
  s.source_files        = 'Classes/**/*'
  s.public_header_files = 'Classes/**/*.h'
  s.platform            = :ios, '13.0'
  # Flutter.framework does not contain a i386 slice.
  s.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES', 'EXCLUDED_ARCHS[sdk=iphonesimulator*]' => 'i386' }
  s.swift_version       = '5.0'
  s.static_framework    = true
  # What the SDK collects, for the app's privacy report (the same file for iOS and macOS).
  s.resource_bundles    = { 'livekit_client_privacy' => ['livekit_client/Sources/livekit_client/Resources/PrivacyInfo.xcprivacy'] }

  s.dependency 'Flutter'
  # CocoaPods trunk has been read-only since 2026-12-02, so 150.7871.09 is the
  # last WebRTC-SDK release on it. With Swift Package Manager, WebRTC comes
  # from flutter_webrtc's Package.swift instead.
  s.dependency 'WebRTC-SDK', '150.7871.09'
  s.dependency 'flutter_webrtc'
end
