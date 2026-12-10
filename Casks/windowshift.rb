cask "windowshift" do
  version "0.2.3"
  sha256 "18fc86a44aef211b145fa97aad69ed2bf9921b90538cdf59f1a6d219a2cc7cd3"

  url "https://github.com/lyu-xg/windowshift/releases/download/v#{version}/WindowShift-v#{version}-universal.zip"
  name "WindowShift"
  desc "Modifier-held window move/resize, keyboard layouts, and screen-edge snapping"
  homepage "https://github.com/lyu-xg/windowshift"

  livecheck do
    url :url
    strategy :github_latest
  end

  depends_on macos: :ventura

  app "WindowShift.app"

  zap trash: [
    "~/.config/windowshift",
    "~/Library/Caches/dev.windowshift.app",
    "~/Library/Preferences/dev.windowshift.app.plist",
  ]
end
