# Run: ruby tests/test_testflight_keychain.rb
# The real Fastfile is evaluated; all external commands and Apple actions are mocked.
require "tmpdir"
require "fileutils"
require "open3"

module UI
  def self.message(*) end
  def self.success(*) end
  def self.error(*) end
  def self.user_error!(message); raise(message); end
end

def default_platform(*) end
def platform(*); yield; end
def desc(*) end
def lane(name, &block); (@lanes ||= {})[name] = block; end
def app_store_connect_api_key(*); :fake; end
def sh(*) end
def set_info_plist_value(*) end
def cert(*); raise("unexpected cert request"); end
def get_provisioning_profile(*) end
def update_code_signing_settings(*) end
def lane_context; {profile: "dummy", ipa: "dummy.ipa"}; end
def upload_to_testflight(*); raise("unexpected upload"); end
module SharedValues
  SIGH_NAME = :profile
  IPA_OUTPUT_PATH = :ipa
end

def assert(condition, message)
  raise message unless condition
end

def build_app(*)
  assert(@default == @current_keychain, "temporary default missing during build")
  assert(@list == [@current_keychain, *@original_list], "temporary search list missing")
  if @failure == :build
    raise "mock build failed"
  elsif @failure == :signal
    Process.kill("TERM", Process.pid)
    sleep 0.1
    raise "TERM did not interrupt"
  end
  @builds += 1
end

# Overwrite the process-launch API before loading any code; deny unhandled commands.
def Open3.capture3(*args)
  $msam_test_command.call(*args)
end

def test_command(*args)
  assert(args.shift == "security", "unexpected external command")
  command = args.shift
  ok = Struct.new(:success?).new(true)
  case command
  when "list-keychains"
    if args == ["-d", "user"]
      return [@list.map { |path| "    \"#{path}\"\n" }.join, "", ok]
    end
    assert(args.shift(3) == ["-d", "user", "-s"], "unexpected list operation")
    @list = args
  when "default-keychain"
    assert(args.shift(3) == ["-d", "user", "-s"], "unexpected default operation")
    assert(args.length == 1, "unexpected default arguments")
    raise "mock restore failure" if @failure == :restore && args.first == LOGIN_KEYCHAIN_PATH
    @default = args.first
  when "create-keychain"
    @current_keychain = args.last
    raise "mock setup failed" if @failure == :setup
    File.write(@current_keychain, "mock data")
  when "find-identity"
    return ["Apple Distribution: SWART CYBER SECURITY SYSTEMS (PTY) LTD (QPSC76D8WL)\n", "", ok]
  when "find-certificate"
    return ["", "", ok]
  when "import", "set-keychain-settings", "unlock-keychain", "set-key-partition-list"
    # No real signing commands: deliberately do nothing.
  else
    raise "unexpected security command: #{command}"
  end
  ["", "", ok]
end

$msam_test_command = method(:test_command)
%w[ASC_KEY_ID ASC_ISSUER_ID ASC_KEY_PATH].each { |key| ENV[key] = "mock" }

Dir.mktmpdir("msam-lane-test-") do |scratch|
  load File.expand_path("../app/MultiSessionAIManager/fastlane/Fastfile", __dir__)
  %i[LOGIN_KEYCHAIN_PATH SIGNING_LOCK_PATH LOCAL_DISTRIBUTION_CERT LOCAL_DISTRIBUTION_KEY].each do |constant|
    Object.send(:remove_const, constant)
    Object.const_set(constant, File.join(scratch, constant.to_s))
  end
  [LOGIN_KEYCHAIN_PATH, LOCAL_DISTRIBUTION_CERT, LOCAL_DISTRIBUTION_KEY].each do |path|
    File.write(path, "mock data")
  end

  @original_list = [File.join(scratch, "Some Other.keychain-db"), LOGIN_KEYCHAIN_PATH]
  @builds = 0
  {success: nil, build: "mock build failed", setup: "mock setup failed",
   signal: "SIGTERM", restore: "Could not restore"}.each do |kind, expected|
    @failure = kind
    @default = File.join(scratch, "stale-MSAM.keychain-db")
    @list = @original_list.dup
    begin
      @lanes.fetch(:build_testflight).call
      assert(expected.nil?, "#{kind}: expected failure")
    rescue SignalException, RuntimeError => error
      assert(expected && error.message.include?(expected), "#{kind}: #{error.class}: #{error.message}")
    end
    assert(@default == LOGIN_KEYCHAIN_PATH, "#{kind}: login default was not restored") unless kind == :restore
    assert(@list == @original_list, "#{kind}: the search list was not restored")
    assert(!File.exist?(@current_keychain), "#{kind}: scratch keychain was not removed")
  end

  @failure = nil
  File.open(SIGNING_LOCK_PATH, File::RDWR) do |hold|
    assert(hold.flock(File::LOCK_EX | File::LOCK_NB), "could not acquire the test lock")
    begin
      @lanes.fetch(:build_testflight).call
      raise "second build was not blocked"
    rescue RuntimeError => error
      assert(error.message.include?("Another MSAM build"), error.message)
    end
  end
  assert(@builds == 2, "expected successful build and build with forced restore failure only")
end
puts "MSAM mocked TestFlight signing lane: 6 scenarios passed"
