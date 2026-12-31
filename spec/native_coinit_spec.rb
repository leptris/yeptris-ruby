# yeptris-ruby#336: the leptris bridge vendors this same native ext, so
# both gems can co-initialize in one process. The second init
# re-ran rb_define_const(AVAILABLE) and warned "already initialized
# constant" — which moxml treated as an adapter load failure and fell
# back to nokogiri. The init is idempotent now; this spec loads a
# SECOND COPY of the built ext (a differently-named file is a fresh
# dlopen, the same situation as the leptris bridge's vendored .so) and
# requires the load to be warning-free. The copy is named for another
# minor's exported Init_yeptris_native_<minor> stub — the bundle no
# longer exports an unversioned Init_native body (that shared symbol
# was preempted across gems on glibc; serialbench 2026-12-31), and an
# unversioned `native.<ext>` feature is forbidden anyway.
require "fileutils"
require "rbconfig"
require "tmpdir"

RSpec.describe "native co-initialization" do
  it "loads a second copy of the ext without re-defining AVAILABLE" do
    ext = $LOADED_FEATURES.grep(
      %r{yeptris/(?:3\.\d+/)?(?:yeptris_)?native(?:_\d+_\d+)?\.(?:so|bundle|dll)$}
    ).first
    skip "no prebuilt native ext loaded in this environment" unless ext

    minor = RUBY_VERSION[/\A\d+\.\d+/].tr(".", "_")
    other = (%w[3_0 3_1 3_2 3_3 3_4 4_0 4_1] - [minor]).first
    feature = "yeptris_native_#{other}"

    Dir.mktmpdir do |dir|
      copy = File.join(dir, "#{feature}.#{RbConfig::CONFIG['DLEXT']}")
      FileUtils.cp(ext, copy)
      script = <<~RUBY
        require "yeptris"
        require "#{feature}"
        abort "MISSING" unless Yeptris::Native::AVAILABLE
        puts "COINIT-OK"
      RUBY
      lib = File.expand_path("../lib", __dir__)
      out = IO.popen([RbConfig.ruby, "-I", lib, "-I", dir, "-e", script],
                     err: [:child, :out], &:read)
      expect(out).to include("COINIT-OK")
      expect(out).not_to include("already initialized constant")
    end
  end
end
