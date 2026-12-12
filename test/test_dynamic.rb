require "test_helper"

class TestDynamic < Test::Unit::TestCase
  def setup
    @tmp = File.realpath(Dir.mktmpdir)
    @gem = SpinelMrbgem::Rubygem.new(Fixtures.lively_spec)
    @classes = @gem.classes
  end

  def teardown
    FileUtils.rm_rf(@tmp)
  end

  def test_the_bridge_requires_the_feature_and_looks_each_class_up_by_its_path
    ruby = SpinelMrbgem::Dynamic.bridge(@classes, "lively", "/spinel/fluxpinel", ["/g/lib"])
    assert_include ruby, %(require_relative "/spinel/fluxpinel/kernel/fluxpinel"\n)
    assert_include ruby, "  ffi_func :sx_picoruby_run, [:str], :int\n"
    assert_include ruby, "  def self.main(args)\n    SpinelMrbgemPicoRuby.sx_picoruby_run(args[0])\n"
    assert_include ruby, %(  @slots = {"Lively" => 0, "Lively::Greeter" => 1}\n)
    assert_include ruby, %(  def self.start\n    Fluxpinel.eval(#{SpinelMrbgem::Dynamic::SUPPLEMENT.inspect})\n    Fluxpinel.eval("$LOAD_PATH.unshift(*[\\"/g/lib\\"])")\n)
    assert_include ruby, %(    Fluxpinel.eval("require \\"lively\\"")\n    @classes[0] = Fluxpinel.eval("Lively")\n    @classes[1] = Fluxpinel.eval("Lively::Greeter")\n)
    assert_include ruby, "  #: () -> untyped\n  def self.it = SpinelMrbgemBridge\n"
    assert_include ruby, "SpinelMrbgemBridge.yield_to(b, x)"
    assert_include ruby, %(  def self.dispatch(recv, name, args, kw, blk) = Fluxpinel.call(@send, "call", [recv, name, args, kw, blk])\n)
    assert_nothing_raised { RubyVM::InstructionSequence.compile(ruby) }
  end

  def test_the_tables_hold_the_methods_of_each_class_and_none_for_an_exception
    c = SpinelMrbgem::Dynamic.tables(@classes, @gem.members)
    assert_include c, %(static const char *const sx_i2[] = { "copies", "each_char_of", "fail!", "label", "name", "note", "recite", "say_bye", "say_hello", "table", "tidy", "twin", NULL };)
    assert_include c, "static const char *const sx_i1[] = { NULL };"
    assert_include c, "static const char *const *const sx_inst[SX_N] = { sx_i0, sx_i1, sx_i2 };"
    assert_include c, "static const char *const *const sx_sing[SX_N] = { sx_s0, sx_s1, sx_s2 };"
  end

  def test_the_binding_starts_the_proxies_and_ends_them_with_the_gem
    c = SpinelMrbgem::Dynamic.binding_c("lively")
    assert_include c, "void mrbc_lively_init(mrbc_vm *vm) {\n  sx_proxy_init(vm);\n}"
    assert_include c, "void mrb_picoruby_lively_gem_init(mrb_state *mrb) {\n  sx_proxy_init(mrb);\n}"
    assert_include c, "void mrb_picoruby_lively_gem_final(mrb_state *mrb) {\n  (void)mrb;\n  sx_proxy_final();\n}"
  end

  def test_picoruby_main_runs_under_fluxpinel_main
    c = SpinelMrbgem::Dynamic.main_c("/p/tools/picoruby/picoruby.c")
    assert_include c, %(#define main sx_picoruby_main\n#include "/p/tools/picoruby/picoruby.c"\n#undef main\n)
    assert_include c, %(char *argv[] = { "picoruby", path ? strdup(path) : NULL, NULL };)
    args = SpinelMrbgem::Dynamic.make_args(Fixtures.spinel_root(File.join(@tmp, "spinel")), "/k.rb", "/h")
    assert_include args, "KERNEL_ENTRIES=SpinelMrbgemBridge.it,SpinelMrbgemBridge.main"
    assert_empty args.grep(/\AKERNEL_MAIN=/)
  end

  def test_the_binary_starts_fluxpinel_with_mutable_literals_and_the_bridge_main
    c = SpinelMrbgem::Dynamic.main_c("/p/tools/picoruby/picoruby.c")
    assert_include c, %(int sx_main(int argc, char **argv) {\n#else\nint __real_main(int argc, char **argv);\n#define SX_FLUXPINEL_MAIN __real_main\nint __wrap_main(int argc, char **argv) {\n#endif\n)
    assert_include c, %(  with[1] = "--disable=frozen-string-literal";\n  with[2] = "-e";\n  with[3] = "SpinelMrbgemBridge.main(ARGV)";\n  with[4] = "--";\n)
    assert_include c, "  return SX_FLUXPINEL_MAIN(argc + 4, with);\n"
    assert_equal ["-Wl,-e,_sx_main"], SpinelMrbgem::Dynamic.entry_flags("arm64-darwin25")
    assert_equal ["-Wl,--wrap=main"], SpinelMrbgem::Dynamic.entry_flags("x86_64-linux")
  end

  def test_the_supplement_defines_nothing_in_a_ruby_that_has_the_methods
    own = "[UnboundMethod, Method, Module, Hash].map { _1.instance_methods(false) + _1.private_instance_methods(false) }"
    script = "before = #{own}\n#{SpinelMrbgem::Dynamic::SUPPLEMENT}\np before == #{own}\n"
    out, status = Open3.capture2e(RbConfig.ruby, "-e", script)
    assert_equal [true, "true\n"], [status.success?, out]
  end

  def test_proxy_c_of_a_dynamic_gem_reaches_the_script_through_the_bridge
    c = SpinelMrbgem::Proxy.render(SpinelMrbgem::Dynamic::Lib.new(name: "lively", classes: @classes), members: @gem.members)
    assert_include c, %(#include "kernel.h")
    assert_include c, "sx_bridge = sp_SpinelMrbgemBridge_s_it();"
    assert_include c, %(sx_b("start", 0, NULL);)
    assert_include c, %(out = sx_b("dispatch", 5, x);)
    assert_include c, %(mrb_define_class_method(mrb, sx_vm[i], "method_missing", sx_missing, MRB_ARGS_ANY());)
    assert_include c, %(mrb_define_method(mrb, sx_vm[i], "respond_to_missing?", sx_respond, MRB_ARGS_ARG(1, 1));)
    assert_include c, %(mrbc_define_method(vm, sx_vm[i], "method_missing", sx_missing);)
    assert_include c, "int raised = fx_kernel_init_try(body, ctx, cls, msg);"
    assert_not_include c, "sp_ext_methods"
    assert_not_include c, "sx_cls_id"
    assert_not_include c, "#define SX_MAIL"
  end

  def test_the_gem_holds_whole_gems_the_build_info_and_a_rake_file
    spinel = Fixtures.spinel_root(File.join(@tmp, "spinel"))
    dir = SpinelMrbgem::Dynamic.write(@gem, "lively", @tmp, license: "MIT", spinel:)
    assert_equal File.join(@tmp, "picoruby-lively"), dir
    assert_equal %w[hello bye], File.read(File.join(dir, "kernel/load_path/0/config/words.txt")).split
    assert File.file?(File.join(dir, "kernel/load_path/0/lib/lively/format.rb"))
    info = JSON.parse(File.read(File.join(dir, "dynamic.json")))
    assert_equal ["lively", ["kernel/load_path/0/lib"]], [info["feature"], info["includes"]]
    assert_equal [["Lively", "module", nil], ["Lively::Error", "exception", "StandardError"], ["Lively::Greeter", "class", nil]], info["classes"]
    rake = File.read(File.join(dir, "mrbgem.rake"))
    assert_include rake, %(MRuby::Gem::Specification.new("picoruby-lively") do |spec|)
    assert_include rake, %(SpinelMrbgem::Dynamic.setup(spec, dir: __dir__, name: "lively"))
    assert_nothing_raised { RubyVM::InstructionSequence.compile(rake) }
    assert File.file?(File.join(dir, "spinel_mrbgem", "spinel_mrbgem", "dynamic.rb"))
  end
end
