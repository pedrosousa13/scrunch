cask "scrunch" do
  version "1.2.3"
  sha256 "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

  url "https://github.com/pedrosousa13/scrunch/releases/download/v#{version}/Scrunch-#{version}.dmg"
  name "Scrunch"
  desc "Image optimizer"
  homepage "https://github.com/pedrosousa13/scrunch"

  depends_on arch: :arm64
  depends_on macos: :tahoe

  # Sparkle updates the app in place (#4), so brew upgrade leaves it alone.
  auto_updates true

  app "Scrunch.app"
  # The scrunch command (#141), inside the app.
  binary "#{appdir}/Scrunch.app/Contents/Helpers/scrunch"

  # The broker of the scrunch command is a launch agent that the app registers (#141).
  uninstall launchctl: "89925R72N3.me.pedrosousa.scrunch.broker",
            quit:      "me.pedrosousa.scrunch"

  zap trash: [
    "~/Library/Application Scripts/me.pedrosousa.scrunch",
    "~/Library/Application Scripts/me.pedrosousa.scrunch.broker",
    "~/Library/Application Scripts/me.pedrosousa.scrunch.decoder",
    "~/Library/Containers/me.pedrosousa.scrunch",
    "~/Library/Containers/me.pedrosousa.scrunch.broker",
    "~/Library/Containers/me.pedrosousa.scrunch.decoder",
    "~/Library/Group Containers/89925R72N3.me.pedrosousa.scrunch",
  ]
end
