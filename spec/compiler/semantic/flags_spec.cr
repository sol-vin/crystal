require "spec"
require "compiler/requires"

describe "Program#flags" do
  it "enables without_mt by default on WebAssembly targets" do
    program = Crystal::Program.new
    program.codegen_target = Crystal::Codegen::Target.new("wasm32-wasip1")
    program.has_flag?("wasm").should be_true
    program.has_flag?("wasi").should be_true
    program.has_flag?("without_mt").should be_true

    program = Crystal::Program.new
    program.codegen_target = Crystal::Codegen::Target.new("wasm32-unknown-emscripten")
    program.has_flag?("wasm").should be_true
    program.has_flag?("without_mt").should be_true
  end

  it "omits without_mt on WebAssembly targets when execution_context is requested" do
    program = Crystal::Program.new
    program.user_flags << "execution_context"
    program.codegen_target = Crystal::Codegen::Target.new("wasm32-unknown-emscripten")
    program.has_flag?("wasm").should be_true
    program.has_flag?("without_mt").should be_false
  end

  it "does not enable without_mt by default on native targets" do
    program = Crystal::Program.new
    program.codegen_target = Crystal::Codegen::Target.new("x86_64-unknown-linux-gnu")
    program.has_flag?("without_mt").should be_false
  end

  it "sets android, linux, unix, and android_api_<N> flags on Android targets" do
    program = Crystal::Program.new
    program.codegen_target = Crystal::Codegen::Target.new("aarch64-linux-android29")
    program.has_flag?("android").should be_true
    program.has_flag?("linux").should be_true
    program.has_flag?("unix").should be_true
    program.has_flag?("android_api_29").should be_true

    program_short = Crystal::Program.new
    program_short.codegen_target = Crystal::Codegen::Target.new("x86_64-unknown-android")
    program_short.has_flag?("android").should be_true
    program_short.has_flag?("linux").should be_true
    program_short.has_flag?("unix").should be_true
  end
end
