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
end
