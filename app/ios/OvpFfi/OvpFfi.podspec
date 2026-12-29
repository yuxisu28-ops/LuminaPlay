Pod::Spec.new do |s|
  s.name             = 'OvpFfi'
  s.version          = '0.1.0'
  s.summary          = 'OVP Rust core static XCFramework for iOS'
  s.homepage         = 'https://example.invalid/ovp'
  s.license          = { :type => 'PolyForm-Noncommercial-1.0.0' }
  s.author           = { 'OVP' => 'dev@ovp.local' }
  s.source           = { :path => '.' }
  s.platform         = :ios, '15.0'
  s.vendored_frameworks = 'OvpFfi.xcframework'
  s.frameworks       = 'SystemConfiguration', 'Security'
  s.libraries        = 'resolv', 'c++'
  s.user_target_xcconfig = {
    'STRIP_STYLE' => 'non-global',
  }
end
