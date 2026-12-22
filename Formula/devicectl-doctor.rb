class DevicectlDoctor < Formula
  desc "Says why an iPhone does not connect to Xcode or devicectl"
  homepage "https://github.com/miguelangelxramirez/devicectl-doctor"
  url "https://github.com/miguelangelxramirez/devicectl-doctor/archive/refs/tags/v0.1.0.tar.gz"
  sha256 "e0f68613cd1b71b19a781bf6cfcfa4bb7b066dc1e2c88eedd7f30003bf465545"
  license "MIT"

  depends_on xcode: ["15.0", :build]
  depends_on macos: :ventura

  def install
    system "swift", "build", "--disable-sandbox", "-c", "release"
    bin.install ".build/release/devicectl-doctor"
  end

  test do
    assert_match version.to_s, shell_output("#{bin}/devicectl-doctor --version")
    assert_match "Exit codes", shell_output("#{bin}/devicectl-doctor --help")
  end
end
