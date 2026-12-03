# The iOS native view of stork-live-react-native. React Native's autolinking finds this file; `pod install` does the rest.
# The avatar itself is drawn by the Swift package StorkLive (Metal), which this pod takes through Swift Package Manager.
require "json"

package = JSON.parse(File.read(File.join(__dir__, "package.json")))
storklive = "0.1.0"   # the tag of the Swift package this pod is built against

Pod::Spec.new do |s|
  s.name         = "stork-live-react-native"
  s.version      = package["version"]
  s.summary      = package["description"]
  s.homepage     = package["homepage"]
  s.license      = package["license"]
  s.authors      = { "Stork" => "https://www.stork.ai" }
  s.source       = { :git => "https://github.com/jupiterspins/stork-live.git", :tag => storklive }

  s.platforms     = { :ios => "16.0" }      # StorkLive needs iOS 16
  s.swift_version = "5.9"
  s.source_files  = "ios/**/*.{h,m,mm,swift}"
  s.frameworks    = "AVFoundation", "MetalKit"

  s.dependency "React-Core"

  unless defined?(spm_dependency)
    raise "stork-live-react-native: the native view needs React Native 0.75 or newer (its podspec takes the StorkLive Swift package with spm_dependency)"
  end
  spm_dependency(s,
    url: "https://github.com/jupiterspins/stork-live.git",
    requirement: { kind: "exactVersion", version: storklive },
    products: ["StorkLive"]
  )

  # React Native (seen in 0.88.1) builds a static pod that has a Swift package straight into the shared products folder, and then
  # corrects the app's reference to the pod's module map only when the pod's name is also its module's name. Ours has dashes
  # (module stork_live_react_native), so the app is left looking for the module map in the pod's old folder. Put it there.
  # Does nothing where the pod is built in its own folder (dynamic frameworks, or a React Native without that step).
  s.script_phase = {
    :name => "[stork-live-react-native] module map where the app looks for it",
    :execution_position => :after_compile,
    :always_out_of_date => "1",
    :script => <<~'SH'
      own="${PODS_CONFIGURATION_BUILD_DIR}/${PRODUCT_NAME}"
      if [ -n "${PODS_CONFIGURATION_BUILD_DIR}" ] && [ "${CONFIGURATION_BUILD_DIR}" != "$own" ]; then
        mkdir -p "$own"
        for f in "${PRODUCT_MODULE_NAME}.modulemap" "${PRODUCT_NAME}-umbrella.h"; do
          ln -sf "../$f" "$own/$f"
        done
      fi
      exit 0
    SH
  }
end
