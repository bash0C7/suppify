require "fileutils"
require "json"
require "open3"
require "rbconfig"
require "shellwords"

module SpinelMrbgem
  module Dynamic
    module_function

    Lib = Data.define(:name, :classes)

    GEMS = {}

    # The Ruby that the bridge runs under Fluxpinel before it requires the gem: each method that
    # CRuby has and Fluxpinel lacks, defined only when calling it raises NoMethodError.
    SUPPLEMENT = <<~RUBY
      begin
        Object.instance_method(:to_s).dup
      rescue NoMethodError
        class UnboundMethod
          def dup = owner.instance_method(name)
        end
      end
      begin
        Object.new.method(:to_s).dup
      rescue NoMethodError
        class Method
          def dup = receiver.method(name)
        end
      end
      begin
        Module.new do
          def relay(*args) = args
          ruby2_keywords :relay
        end
      rescue NoMethodError
        class Module
          private def ruby2_keywords(*names) = nil
        end
      end
      begin
        {}.compact!
      rescue NoMethodError
        class Hash
          def compact! = reject! { |_, v| v.nil? }
        end
      end
    RUBY

    #: (Array[Klass], Hash[String, Array[Array[String]]]) -> String
    def tables(classes, members)
      lists = classes.each_with_index.flat_map do |k, i|
        inst, sing = k.kind == "exception" ? [[], []] : members.fetch(k.path, [[], []])
        [["i", i, inst], ["s", i, sing]]
      end
      defs = lists.map { |t, i, names| "static const char *const sx_#{t}#{i}[] = { #{[*names.map(&:inspect), 'NULL'].join(', ')} };\n" }.join
      rows = ->(t) { classes.each_index.map { "sx_#{t}#{_1}" }.join(", ") }
      "#{defs}static const char *const *const sx_inst[SX_N] = { #{rows.('i')} };\nstatic const char *const *const sx_sing[SX_N] = { #{rows.('s')} };"
    end

    #: (Array[Klass], String, String, Array[String]) -> String
    def bridge(classes, feature, fluxpinel, includes)
      exported = classes.reject { _1.kind == "exception" }.map(&:path)
      lookups = exported.each_with_index.map { |path, i| "    @classes[#{i}] = Fluxpinel.eval(#{path.inspect})\n" }.join
      <<~RUBY
        require_relative #{File.join(fluxpinel, "kernel", "fluxpinel").inspect}

        module SpinelMrbgemPicoRuby
          ffi_func :sx_picoruby_run, [:str], :int
        end

        class #{Proxy::BRIDGE}
          @objs = {}
          @next = 0
          @classes = {}
          @send = nil
          @slots = #{exported.each_with_index.to_h.inspect}

          #: () -> untyped
          def self.it = #{Proxy::BRIDGE}

          #: (Array[String]) -> nil
          def self.main(args)
            SpinelMrbgemPicoRuby.sx_picoruby_run(args[0])
            nil
          end

          def self.start
            Fluxpinel.eval(#{SUPPLEMENT.inspect})
            Fluxpinel.eval(#{"$LOAD_PATH.unshift(*#{includes.inspect})".inspect})
            @send = Fluxpinel.eval("->(r, n, a, k, b) { b ? r.public_send(n, *a, **k) { |*x| #{Proxy::BRIDGE}.yield_to(b, x) } : r.public_send(n, *a, **k) }")
            Fluxpinel.eval(#{"require #{feature.inspect}".inspect})
        #{lookups}    0
          end

          def self.klass(i) = @classes[i]

          #: (Proc, Array[untyped]) -> untyped
          def self.yield_to(b, x) = b.call(*x)

        #{Proxy::BOXES}
          def self.dispatch(recv, name, args, kw, blk) = Fluxpinel.call(@send, "call", [recv, name, args, kw, blk])

          def self.responds(recv, name) = Fluxpinel.call(recv, "respond_to?", [name])

          def self.kind_obj(v)
            cn = "\#{Fluxpinel.call(Fluxpinel.call(v, "class", []), "name", [])}"
            if cn == "Class" || cn == "Module"
              i = @slots["\#{Fluxpinel.call(v, "name", [])}"]
              return i ? 5 + i * 2 : 0
            end
            i = @slots[cn]
            return 4 + i * 2 if i
            kind(v)
          end
        end
      RUBY
    end

    #: (String) -> String
    def binding_c(name)
      <<~C
        #if defined(PICORB_VM_MRUBYC)
        #include <mrubyc.h>
        void sx_proxy_init(mrbc_vm *vm);
        void mrbc_#{name}_init(mrbc_vm *vm) {
          sx_proxy_init(vm);
        }
        #else
        #include <mruby.h>
        void sx_proxy_init(mrb_state *mrb);
        void sx_proxy_final(void);
        void mrb_picoruby_#{name}_gem_init(mrb_state *mrb) {
          sx_proxy_init(mrb);
        }

        void mrb_picoruby_#{name}_gem_final(mrb_state *mrb) {
          (void)mrb;
          sx_proxy_final();
        }
        #endif
      C
    end

    # Returns the C that renames PicoRuby's +main+ (the file +picoruby+) to the bridge's
    # +sx_picoruby_run+, and the binary's entry: it calls Fluxpinel's +main+ with
    # --disable=frozen-string-literal and -e that runs the bridge's +main+ with the command line.
    #: (String) -> String
    def main_c(picoruby)
      <<~C
        #include <stdlib.h>
        #include <string.h>
        #define main sx_picoruby_main
        #include #{picoruby.inspect}
        #undef main
        int sx_picoruby_run(const char *path) {
          char *argv[] = { "picoruby", path ? strdup(path) : NULL, NULL };
          return sx_picoruby_main(path ? 2 : 1, argv);
        }
        #ifdef __APPLE__
        int main(int argc, char **argv);
        #define SX_FLUXPINEL_MAIN main
        int sx_main(int argc, char **argv) {
        #else
        int __real_main(int argc, char **argv);
        #define SX_FLUXPINEL_MAIN __real_main
        int __wrap_main(int argc, char **argv) {
        #endif
          char **with = malloc(sizeof *with * (size_t)(argc + 5));
          with[0] = argv[0];
          with[1] = "--disable=frozen-string-literal";
          with[2] = "-e";
          with[3] = "#{Proxy::BRIDGE}.main(ARGV)";
          with[4] = "--";
          for (int i = 1; i <= argc; i++) with[i + 4] = argv[i];
          return SX_FLUXPINEL_MAIN(argc + 4, with);
        }
      C
    end

    # Returns the link flags that make the binary start at the entry of #main_c.
    #: (?String) -> Array[String]
    def entry_flags(platform = RUBY_PLATFORM)
      platform.include?("darwin") ? ["-Wl,-e,_sx_main"] : ["-Wl,--wrap=main"]
    end

    #: (Rubygem, String, String, ?license: String, ?spinel: Spinel) -> String
    def write(gem, name, out_dir, license: "MIT", spinel: Spinel.new)
      dir = File.join(out_dir, "picoruby-#{name}")
      FileUtils.rm_rf(dir)
      includes = []
      gem.dynamic_gems(File.join(spinel.root, "packages")).each_with_index do |(path, requires), i|
        FileUtils.mkdir_p(File.join(dir, "kernel", "load_path", i.to_s))
        FileUtils.cp_r("#{path}/.", File.join(dir, "kernel", "load_path", i.to_s))
        includes.concat(requires.map { File.join("kernel", "load_path", i.to_s, _1) })
      end
      Mrbgem.vendor_spinel_mrbgem(File.join(dir, "spinel_mrbgem"))
      FileUtils.mkdir_p([File.join(dir, "src"), File.join(dir, "mrblib")])
      FileUtils.touch([File.join(dir, "src", ".keep"), File.join(dir, "mrblib", "#{name}.rb")])
      info = { feature: gem.feature, includes:, members: gem.members,
               classes: gem.classes.map { [_1.path, _1.kind, _1.superclass] } }
      File.write(File.join(dir, "dynamic.json"), JSON.generate(info))
      File.write(File.join(dir, "mrbgem.rake"), rake(name, license))
      dir
    end

    #: (String, String) -> String
    def rake(name, license)
      <<~RUBY
        $LOAD_PATH.unshift(File.join(__dir__, "spinel_mrbgem")) unless $LOAD_PATH.include?(File.join(__dir__, "spinel_mrbgem"))
        require "spinel_mrbgem"
        MRuby::Gem::Specification.new(#{"picoruby-#{name}".inspect}) do |spec|
          spec.license = #{license.inspect}
          spec.author = "spinel-mrbgem"
          spec.summary = #{"#{name}: Ruby run by Fluxpinel".inspect}
          SpinelMrbgem::Dynamic.setup(spec, dir: __dir__, name: #{name.inspect})
        end
      RUBY
    end

    #: (untyped, dir: String, name: String, ?spinel: Spinel) -> void
    def setup(spec, dir:, name:, spinel: Spinel.new)
      build = spec.build
      other = GEMS[build.name] ||= spec.name
      raise Error, "#{other} and #{spec.name} are both --dynamic gems in build #{build.name}; a build links one Fluxpinel" if other != spec.name
      info = JSON.parse(File.read(File.join(dir, "dynamic.json")))
      classes = info["classes"].map { |path, kind, superclass| Klass.new(path:, kind:, superclass:) }
      gen = File.join(spec.build_dir, "gen")
      obj = File.join(spec.build_dir, "obj")
      src = File.join(gen, "src")
      kernel = File.join(gen, "#{name}_kernel.rb")
      host = File.join(gen, "host")
      FileUtils.mkdir_p(src)
      fx = File.join(spinel.root, "fluxpinel")
      File.write(kernel, bridge(classes, info["feature"], fx, info["includes"].map { File.join(dir, _1) }))
      args = make_args(spinel, kernel, host)
      make(fx, "#{host}/kernel.c", *args)
      File.write(File.join(src, "proxy.c"), Proxy.render(Lib.new(name:, classes:), members: info["members"]))
      File.write(File.join(src, "binding.c"), binding_c(name))
      spec.cc.define_rules(obj, src)
      spec.cc.defines.concat(kernel_defines(fx, host, args))
      spec.cc.include_paths.concat([host, File.join(spinel.root, "lib")])
      spec.objs.concat(%w[proxy binding].map { spec.objfile(File.join(obj, _1)) })
      relink(spec, fx, host, args, File.join(gen, "main"))
    end

    #: (Spinel, String, String) -> Array[String]
    def make_args(spinel, kernel, host)
      ["SPINEL=#{spinel.root}", "RUBY=#{RbConfig.ruby}", "HOST=#{host}", "KERNEL=#{kernel}",
       "KERNEL_ENTRIES=#{Proxy::BRIDGE}.it,#{Proxy::BRIDGE}.main"]
    end

    #: (String, *String) -> String
    def make(fx, *args)
      text, status = Open3.capture2e("make", "-C", fx, *args)
      raise Error, "make #{args.join(' ')} failed:\n#{text}" unless status.success?
      text
    end

    #: (String, String, Array[String]) -> Array[String]
    def kernel_defines(fx, host, args)
      line = make(fx, "-n", "#{host}/fluxpinel", *args).gsub("\\\n", " ").lines.find { _1.include?("src/main.c") } or
        raise Error, "make -n #{host}/fluxpinel printed no compile of src/main.c"
      sp = Shellwords.split(line).grep(/\A-DSP_/).map { _1.delete_prefix("-D") }
      kernel = File.read(File.join(host, "kernel_defines.h")).scan(/^#define (\w+)(?: (.*))?$/)
      sp + kernel.reject { _1.first == "SPINEL_EXT_KERNEL" }.map { |n, v| v ? "#{n}=#{v}" : n }
    end

    #: (untyped, String, String, Array[String], String) -> void
    def relink(spec, fx, host, args, dir)
      build = spec.build
      bin = build.gems["picoruby-bin-picoruby"] or raise Error, "--dynamic needs picoruby-bin-picoruby in the build"
      exe = build.exefile(File.join(build.build_dir, "bin", build.picoruby? ? "picoruby" : "femtoruby"))
      FileUtils.mkdir_p(dir)
      src = File.join(dir, "sx_main.c")
      File.write(src, main_c(File.join(bin.dir, "tools", "picoruby", "picoruby.c")))
      Rake::Task[exe].clear_actions if Rake::Task.task_defined?(exe)
      Rake::Task.define_task(exe => [build.libmruby_static]) do
        main = File.join(dir, "sx_main.o")
        bin.cc.run(main, src)
        all = isolate(main, build.libmruby_static, File.join(dir, "picoruby_all.o"))
        libs = [*build.linker.library_paths.map { "-L#{_1}" }, *build.linker.libraries.map { "-l#{_1}" },
                *build.linker.flags_after_libraries, *entry_flags]
        make(fx, "#{host}/fluxpinel", *args, "HOST_LIBS=#{[all, *libs].join(' ')}")
        FileUtils.mkdir_p(File.dirname(exe))
        FileUtils.cp(File.join(host, "fluxpinel"), exe)
      end
    end

    #: (String, String, String) -> String
    def isolate(object, prism, out)
      run = lambda do |*cmd|
        text, status = Open3.capture2e(*cmd)
        raise Error, "#{cmd.join(' ')} failed:\n#{text}" unless status.success?
        text
      end
      run.("ld", "-r", "-o", out, object, prism)
      defined = run.("nm", "-g", "--defined-only", out).lines.map(&:split).select { _1.length == 3 }
      if RUBY_PLATFORM.include?("darwin")
        keep = "#{out}.keep"
        File.write(keep, defined.reject { |_, type, name| type.downcase == "c" || name.start_with?("_pm_") }.map(&:last).join("\n"))
        run.("nmedit", "-s", keep, out)
      else
        run.("objcopy", "--wildcard", "--localize-symbol=pm_*", out)
      end
      out
    end
  end
end
