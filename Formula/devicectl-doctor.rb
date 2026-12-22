class DevicectlDoctor < Formula
  desc "Says why an iPhone does not connect to Xcode or devicectl"
  homepage "https://github.com/OWNER/devicectl-doctor"
  url "REPLACE_WITH_TARBALL_URL"
  sha256 "REPLACE_WITH_SHA256"
  license "MIT"

  depends_on macos: :ventura
  uses_from_macos "swift" => :build

  def install
    system "swift", "build", "--disable-sandbox", "-c", "release"
    bin.install ".build/release/devicectl-doctor"
  end

  test do
    assert_match version.to_s, shell_output("#{bin}/devicectl-doctor --version")
    assert_match "Exit codes", shell_output("#{bin}/devicectl-doctor --help")
  end
end
