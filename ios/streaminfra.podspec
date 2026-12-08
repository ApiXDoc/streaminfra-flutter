Pod::Spec.new do |s|
  s.name             = 'streaminfra'
  s.version          = '0.2.0'
  s.summary          = 'Live video + chat client for StreamInfra'
  s.description      = 'Broadcast from iOS (camera+mic → /ingest), watch streams, chat, presence, 1:1 WebRTC calls.'
  s.homepage         = 'https://github.com/ApiXDoc/streaminfra-flutter'
  s.license          = { :type => 'MIT' }
  s.author           = { 'StreamInfra' => 'dev@streaminfra' }
  s.source           = { :path => '.' }
  s.source_files     = 'Classes/**/*'
  s.dependency       'Flutter'
  s.platform         = :ios, '13.0'
  s.swift_version    = '5.0'
end
