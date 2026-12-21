Pod::Spec.new do |s|
  s.name = 'media_downloads'
  s.version = '0.0.4'
  s.summary = 'Offline media downloads, system clock and persistent FairPlay storage.'
  s.homepage = 'https://github.com/AlexSeednov/media_downloads'
  s.author = 'AlexSeednov'
  s.license = { :type => 'MIT', :file => '../LICENSE' }
  s.source = { :path => '.' }
  s.source_files = 'Classes/**/*.swift'
  s.resource_bundles = { 'media_downloads_privacy' => ['Resources/PrivacyInfo.xcprivacy'] }
  s.dependency 'Flutter'
  s.dependency 'flutter_downloader'
  s.platform = :ios, '15.0'
  s.swift_version = '5.0'
  s.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES' }
  s.test_spec 'StorageTests' do |tests|
    tests.source_files = 'Tests/**/*.swift'
  end
end
