Pod::Spec.new do |s|
  s.name             = 'OvpFfi'
  s.version          = '0.1.0'
  s.summary          = 'OVP Rust core dynamic library for macOS'
  s.homepage         = 'https://example.invalid/ovp'
  s.license          = { :type => 'PolyForm-Noncommercial-1.0.0' }
  s.author           = { 'OVP' => 'dev@ovp.local' }
  s.source           = { :path => '.' }
  s.platform         = :osx, '12.0'
  s.vendored_libraries = 'libovp_ffi.dylib'
  s.preserve_paths   = 'libovp_ffi.dylib'
  s.frameworks       = 'SystemConfiguration', 'Security'
end
