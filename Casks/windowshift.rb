cask "windowshift" do
  version "0.2.4"
  sha256 "4a0f869281835bc0c10e866f93ac580b0948cabc7895f3b44567af09591042d0"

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
