
Pod::Spec.new do |s|

  s.name         = "VLLivePhotos"
  s.version      = "0.1"
  s.summary      = "VLLivePhotos"
  s.homepage     = "https://github.com/VLLivePhotos"
  s.license      = { :type => "MIT", :file => "LICENSE" }
  s.author       = { "TCBusinessKit" => "albert@duodianmeihao.com" }
  s.platform     = :ios, "15.0"
  s.ios.deployment_target = "15.0"
  s.source       = { :git => "https://github.com/albert@duodianmeihao.com/VLLivePhotos", :tag => "#{s.version}" }
  
  
  s.frameworks = "Foundation","UIKit"
  s.source_files  = "VLLivePhotos/**/*"

#

end

