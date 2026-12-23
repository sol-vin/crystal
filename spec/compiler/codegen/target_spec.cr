require "spec"
require "compiler/requires"

private alias Target = Crystal::Codegen::Target

describe Crystal::Codegen::Target do
  it "parses incomplete triples" do
    target = Target.new("x86_64-linux-gnu")
    target.to_s.should eq("x86_64-unknown-linux-gnu")
    target.pointer_bit_width.should eq(64)
    target.linux?.should be_true
    target.unix?.should be_true
    target.gnu?.should be_true
  end

  it "normalizes triples" do
    Target.new("i686-unknown-linux-gnu").to_s.should eq("i386-unknown-linux-gnu")
    Target.new("amd64-unknown-openbsd").to_s.should eq("x86_64-unknown-openbsd")
    Target.new("arm64-apple-darwin20.2.0").to_s.should eq("aarch64-apple-darwin20.2.0")
    Target.new("x86_64-suse-linux").to_s.should eq("x86_64-suse-linux-gnu")
  end

  it "normalizes WASI triples" do
    target = Target.new("wasm32-wasi")
    target.environment.should eq("wasip1")
    target.os_name.should eq("wasi")

    target = Target.new("wasm32-wasip1")
    target.environment.should eq("wasip1")
    target.os_name.should eq("wasi")

    target = Target.new("wasm32-wasip2")
    target.environment.should eq("wasip2")
    target.os_name.should eq("wasi")
    target.object_extension.should eq(".wasm")
    target.executable_extension.should eq("")
  end

  it "parses Emscripten triples" do
    target = Target.new("wasm32-emscripten")
    target.to_s.should eq("wasm32-unknown-emscripten")
    target.pointer_bit_width.should eq(32)
    target.size_bit_width.should eq(32)
    target.wasm?.should be_true
    target.emscripten?.should be_true
    target.wasi?.should be_false
    target.unix?.should be_true
    target.musl?.should be_true
    target.os_name.should eq("emscripten")
    target.object_extension.should eq(".o")
    target.executable_extension.should eq(".js")

    target = Target.new("wasm32-unknown-emscripten")
    target.emscripten?.should be_true
    target.os_name.should eq("emscripten")
  end

  it "parses freebsd version" do
    Target.new("x86_64-unknown-linux-gnu").freebsd_version.should be_nil
    Target.new("x86_64-unknown-freebsd8.0").freebsd_version.should eq(8)
    Target.new("x86_64-unknown-freebsd11.0").freebsd_version.should eq(11)
  end

  it "parses Android triples and API levels" do
    t_arm = Target.new("aarch64-linux-android29")
    t_arm.android?.should be_true
    t_arm.linux?.should be_true
    t_arm.unix?.should be_true
    t_arm.android_api_level.should eq(29)

    t_x64_short = Target.new("x86_64-unknown-android34")
    t_x64_short.android?.should be_true
    t_x64_short.unix?.should be_true
    t_x64_short.android_api_level.should eq(34)

    t_unversioned = Target.new("aarch64-linux-android")
    t_unversioned.android?.should be_true
    t_unversioned.android_api_level.should be_nil
  end
end

module Crystal
  describe Compiler do
    it "selects the appropriate WebAssembly linker" do
      compiler = Compiler.new
      compiler.cross_compile = true

      program = Program.new
      program.codegen_target = Codegen::Target.new("wasm32-unknown-emscripten")
      linker, cmd, _ = compiler.linker_command(program, ["app.o"], "app.js", nil)
      linker.should eq("emcc")
      cmd.should contain("-sSTACK_SIZE=8388608")
      cmd.should contain("-sWARN_ON_UNDEFINED_SYMBOLS=0")
      cmd.should contain("--profiling-funcs")
      cmd.should contain("-sBINARYEN_EXTRA_PASSES=--asyncify,--pass-arg=asyncify-ignore-imports,--pass-arg=asyncify-removelist@__crystal_wasm_fiber_trampoline,--pass-arg=asyncify-removelist@GC_*,--pass-arg=asyncify-removelist@platform_get_mem,-O1")
      cmd.should_not contain("--spill-pointers")
      cmd.should_not contain("-sASYNCIFY=1")
      {% unless LibLLVM::IS_LT_240 %}
        cmd.should contain("-fwasm-exceptions")
        cmd.should contain("-sWASM_LEGACY_EXCEPTIONS=1")
      {% end %}

      compiler_side = Compiler.new
      compiler_side.cross_compile = true
      compiler_side.link_flags = "-sSIDE_MODULE=2"
      _, cmd_side, _ = compiler_side.linker_command(program, ["app.o"], "app.wasm", nil)
      cmd_side.should_not contain("BINARYEN_EXTRA_PASSES")

      compiler_no_asyncify = Compiler.new
      compiler_no_asyncify.cross_compile = true
      compiler_no_asyncify.link_flags = "-sASYNCIFY=0"
      _, cmd_no_asyncify, _ = compiler_no_asyncify.linker_command(program, ["app.o"], "app.js", nil)
      cmd_no_asyncify.should_not contain("BINARYEN_EXTRA_PASSES")
      cmd_no_asyncify.should_not contain("-sWASM_LEGACY_EXCEPTIONS=1")

      compiler_no_debug = Compiler.new
      compiler_no_debug.cross_compile = true
      compiler_no_debug.debug = Debug::None
      _, cmd_no_debug, _ = compiler_no_debug.linker_command(program, ["app.o"], "app.js", nil)
      cmd_no_debug.should contain("--asyncify,")
      cmd_no_debug.should contain(",-O1,--strip-debug")

      compiler_o3 = Compiler.new
      compiler_o3.cross_compile = true
      compiler_o3.link_flags = "-O3 -sALLOW_MEMORY_GROWTH=1"
      _, cmd_o3, _ = compiler_o3.linker_command(program, ["app.o"], "app.js", nil)
      cmd_o3.should_not match(/(?:^|\s)-O3(?:\s|$)/)
      cmd_o3.should contain("--asyncify,--pass-arg=asyncify-ignore-imports,--pass-arg=asyncify-removelist@__crystal_wasm_fiber_trampoline,--pass-arg=asyncify-removelist@GC_*,--pass-arg=asyncify-removelist@platform_get_mem,-O3")
      cmd_o3.should contain("-sALLOW_MEMORY_GROWTH=1")

      tmp_dir = File.join(Dir.tempdir, "crystal_wasm_removelist_spec_#{Process.pid}")
      Dir.mkdir_p(tmp_dir)
      begin
        _, cmd_with_dir, _ = compiler_o3.linker_command(program, ["app.o"], "app.js", tmp_dir, expand: true)
        removelist_path = File.join(tmp_dir, "asyncify_removelist.txt").gsub('\\', '/')
        cmd_with_dir.should contain("--pass-arg=asyncify-removelist@@#{removelist_path}")
        File.read(removelist_path).lines.should eq(["__crystal_wasm_fiber_trampoline", "GC_*", "platform_get_mem"])
      ensure
        FileUtils.rm_rf(tmp_dir)
      end

      program = Program.new
      program.codegen_target = Codegen::Target.new("wasm32-unknown-emscripten")
      program.flags << "gc_none"
      _, cmd, _ = compiler.linker_command(program, ["app.o"], "app.js", nil)
      cmd.should contain("-sBINARYEN_EXTRA_PASSES=--asyncify,--pass-arg=asyncify-ignore-imports,--pass-arg=asyncify-removelist@__crystal_wasm_fiber_trampoline,-O1")
      cmd.should_not contain("--spill-pointers")
      cmd.should_not contain("GC_*")

      program = Program.new
      program.codegen_target = Codegen::Target.new("wasm32-wasip1")
      linker, _, _ = compiler.linker_command(program, ["app.wasm"], "app", nil)
      linker.should eq("wasm-ld")

      program = Program.new
      program.codegen_target = Codegen::Target.new("wasm32-wasip2")
      linker, _, _ = compiler.linker_command(program, ["app.wasm"], "app", nil)
      linker.should eq("wasm-component-ld")
    end

    it "injects 16KB page alignment and --eh-frame-hdr linker flags for Android targets" do
      compiler = Compiler.new
      compiler.cross_compile = true
      compiler.link_flags = "-shared"

      program = Program.new
      program.codegen_target = Codegen::Target.new("aarch64-linux-android29")
      _, cmd, _ = compiler.linker_command(program, ["game.o"], "libgame.so", nil)
      cmd.should contain("-Wl,-z,max-page-size=16384")
      cmd.should contain("-Wl,-z,common-page-size=16384")
      cmd.should contain("-Wl,--eh-frame-hdr")
    end

    it "eliminates @ from Crystal.safe_mangling on ELF/Android targets to avoid ld.lld -shared symbol-version errors" do
      program = Program.new
      program.codegen_target = Codegen::Target.new("aarch64-linux-android29")

      mangled = Crystal.safe_mangling(program, "~procProc(Int32, Bool)~C:/Users/dev@studio/src/main.cr:42")
      mangled.should_not contain("@")
      mangled.should eq("~procProc(Int32, Bool)~C:/Users/dev~studio/src/main.cr:42")
    end

    {% if !LibLLVM::IS_LT_240 && LibLLVM::BUILT_TARGETS.includes?(:webassembly) %}
      it "toggles legacy vs standard WebAssembly EH cleanly across WASI and Emscripten targets and breaks catchpad dominance on Emscripten" do
        wasi_target = Codegen::Target.new("wasm32-wasip1")
        wasi_tm = wasi_target.to_target_machine

        em_target = Codegen::Target.new("wasm32-unknown-emscripten")
        em_tm = em_target.to_target_machine

        program = Program.new
        program.codegen_target = em_target
        program.target_machine = em_tm
        program.flags.concat(%w(wasm wasm32 emscripten unix musl without_mt))
        program.define_crystal_constants

        source = <<-CRYSTAL
          class Exception
          end

          @[Raises]
          fun __crystal_raise(ex : Void*) : NoReturn
            while true
            end
          end

          lib LibTest
            @[Raises]
            fun might_fail : Void
            fun on_rescue : Void
            fun on_ensure : Void
          end

          fun test_entry : Void
            begin
              LibTest.might_fail
            rescue
              LibTest.on_rescue
            ensure
              LibTest.on_ensure
            end
          end
          CRYSTAL

        node = program.normalize(Parser.parse(source))
        node = program.semantic(node)
        mod = program.codegen(node, single_module: true)[""].mod
        mod.target = em_tm.triple
        mod.verify
        ir = mod.to_s
        ir.should contain("@__crystal_wasm_eh_false = internal global ptr null")
        ir.should contain("load volatile ptr, ptr @__crystal_wasm_eh_false")

        tmp_obj = File.tempname("em_eh", ".o")
        begin
          em_tm.emit_obj_to_file(mod, tmp_obj)
          File.size(tmp_obj).should be > 0
        ensure
          File.delete?(tmp_obj)
        end
        wasi_tm.triple.should contain("wasip1")
      end
    {% end %}
  end
end
