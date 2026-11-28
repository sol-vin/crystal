module Crystal::System::Fiber
  def self.allocate_stack(stack_size, protect) : Void*
    {% if flag?(:emscripten) %}
      raise RuntimeError.new("Failed to allocate fiber stack") if LibC.posix_memalign(out ptr, 16, stack_size) != 0
      ptr
    {% else %}
      LibC.malloc(stack_size)
    {% end %}
  end

  def self.reset_stack(stack : Void*, stack_size : Int, protect : Bool) : Nil
  end

  def self.free_stack(stack : Void*, stack_size) : Nil
    LibC.free(stack)
  end
end
