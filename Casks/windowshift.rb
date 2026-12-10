cask "windowshift" do
  version "0.2.3"
  sha256 "a220d5caf7104cd2367b7ce77ace1005d80e0091568961e674fdd84c83468c88"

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
