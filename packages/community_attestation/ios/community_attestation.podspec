Pod::Spec.new do |s|
  s.name = 'community_attestation'
  s.version = '0.1.0'
  s.summary = 'Community native session ownership boundary.'
  s.description = s.summary
  s.homepage = 'https://github.com/Fentanest/safetyreport-mobile'
  s.license = { :type => 'Proprietary' }
  s.author = { 'Fentanest' => 'Fentanest' }
  s.source = { :path => '.' }
  s.source_files = 'Classes/**/*.swift'
  s.dependency 'Flutter'
  s.dependency 'app_file_storage'
  s.platform = :ios, '15.0'
  s.swift_version = '5.0'
  s.static_framework = true
end
