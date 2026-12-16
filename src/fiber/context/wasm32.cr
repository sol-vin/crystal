{% skip_file unless flag?(:wasm32) %}

{% if flag?(:emscripten) %}
  @[Link(wasm_import_module: "asyncify")]
  lib LibWasmAsyncify
    fun start_unwind(data : Void*) : Void
    fun stop_unwind : Void
    fun start_rewind(data : Void*) : Void
    fun stop_rewind : Void
  end

  # :nodoc:
  @[NoInline]
  fun __crystal_wasm_fiber_swap(old_ctx : Fiber::Context*, new_ctx : Fiber::Context*) : Void
    if Fiber.wasm_asyncify_state == 0
      Fiber.wasm_asyncify_state = 1
      old_ctx.value.@em_fiber.stack_ptr = Pointer(Void).new(LibC.emscripten_stack_get_current.to_u64)
      Fiber.wasm_next_context = new_ctx
      LibWasmAsyncify.start_unwind(pointerof(old_ctx.value.@em_fiber.@asyncify_data).as(Void*))
    else
      Fiber.wasm_asyncify_state = 0
      LibWasmAsyncify.stop_rewind
    end
  end

  # :nodoc:
  @[NoInline]
  fun __crystal_wasm_fiber_trampoline(proc_ptr : Void*) : Int32
    return proc_ptr.as(Proc(Int32)*).value.call if Fiber.in_wasm_trampoline?

    Fiber.in_wasm_trampoline = true
    saved_sp = LibC.emscripten_stack_get_current
    saved_base = LibC.emscripten_stack_get_base
    saved_end = LibC.emscripten_stack_get_end
    main_ctx = Fiber.wasm_main_context
    unless main_ctx.null?
      main_ctx.value.@em_fiber.stack_base = Pointer(Void).new(saved_base.to_u64)
      main_ctx.value.@em_fiber.stack_limit = Pointer(Void).new(saved_end.to_u64)
    end

    begin
      rc = proc_ptr.as(Proc(Int32)*).value.call
      if Fiber.wasm_asyncify_state == 1
        Fiber.wasm_asyncify_state = 0
        LibWasmAsyncify.stop_unwind
        while !(cur = Fiber.take_wasm_next_context).null?
          LibC.emscripten_stack_set_limits(cur.value.@em_fiber.stack_base, cur.value.@em_fiber.stack_limit)
          LibC._emscripten_stack_restore(cur.value.@em_fiber.stack_ptr.address.to_u32!)
          if !cur.value.@em_fiber.entry.pointer.null?
            cookie = Pointer(UInt32).new((cur.value.@em_fiber.stack_limit.address + 7_u64) & ~7_u64)
            cookie[0] = 0x02135467_u32
            cookie[1] = 0x89BACDFE_u32
            entry = cur.value.@em_fiber.entry
            udata = cur.value.@em_fiber.user_data
            cur.value.@em_fiber.entry = LibC::EmArgCallbackFunc.new(Pointer(Void).null, Pointer(Void).null)
            entry.call(udata)
          elsif cur == main_ctx
            Fiber.wasm_asyncify_state = 2
            LibWasmAsyncify.start_rewind(pointerof(cur.value.@em_fiber.@asyncify_data).as(Void*))
            rc = proc_ptr.as(Proc(Int32)*).value.call
          else
            Fiber.wasm_asyncify_state = 2
            LibWasmAsyncify.start_rewind(pointerof(cur.value.@em_fiber.@asyncify_data).as(Void*))
            cur.value.rewind_entry.call(cur.value.@em_fiber.user_data)
          end
          if Fiber.wasm_asyncify_state == 1
            Fiber.wasm_asyncify_state = 0
            LibWasmAsyncify.stop_unwind
          end
        end
      end
      rc
    ensure
      LibC.emscripten_stack_set_limits(Pointer(Void).new(saved_base.to_u64), Pointer(Void).new(saved_end.to_u64))
      LibC._emscripten_stack_restore(saved_sp)
      Fiber.in_wasm_trampoline = false
    end
  end
{% end %}

class Fiber
  {% if flag?(:emscripten) %}
    @[ThreadLocal]
    @@wasm_asyncify_state = uninitialized Int32

    @[ThreadLocal]
    @@wasm_main_context = uninitialized Context*

    @[ThreadLocal]
    @@wasm_next_context = uninitialized Context*

    @[ThreadLocal]
    @@in_wasm_trampoline = uninitialized Bool

    # :nodoc:
    def self.wasm_asyncify_state : Int32
      @@wasm_asyncify_state
    end

    # :nodoc:
    def self.wasm_asyncify_state=(@@wasm_asyncify_state : Int32)
    end

    # :nodoc:
    def self.wasm_main_context : Context*
      @@wasm_main_context
    end

    # :nodoc:
    def self.wasm_next_context=(@@wasm_next_context : Context*)
    end

    # :nodoc:
    def self.take_wasm_next_context : Context*
      nxt = @@wasm_next_context
      @@wasm_next_context = Pointer(Context).null
      nxt
    end

    # :nodoc:
    def self.in_wasm_trampoline? : Bool
      @@in_wasm_trampoline
    end

    # :nodoc:
    def self.in_wasm_trampoline=(@@in_wasm_trampoline : Bool)
    end

    # :nodoc:
    def self.init_wasm_main_context(ctx : Context*) : Nil
      @@wasm_asyncify_state = 0
      @@wasm_next_context = Pointer(Context).null
      ctx.value.@em_fiber.stack_base = Pointer(Void).new(LibC.emscripten_stack_get_base.to_u64)
      ctx.value.@em_fiber.stack_limit = Pointer(Void).new(LibC.emscripten_stack_get_end.to_u64)
      ctx.value.@em_fiber.stack_ptr = Pointer(Void).new(LibC.emscripten_stack_get_current.to_u64)
      ctx.value.@em_fiber.entry = LibC::EmArgCallbackFunc.new(Pointer(Void).null, Pointer(Void).null)
      ctx.value.@em_fiber.@asyncify_data.stack_ptr = ctx.value.asyncify_buf
      ctx.value.@em_fiber.@asyncify_data.stack_limit = ctx.value.asyncify_buf + Context::ASYNCIFY_STACK_SIZE
      @@wasm_main_context = ctx
    end

    # :nodoc:
    def self.wasm_run_root(&block : -> Int32) : Int32
      proc = block
      __crystal_wasm_fiber_trampoline(pointerof(proc).as(Void*))
    end

    # :nodoc:
    def makecontext(stack_ptr, fiber_main) : Nil
      @context.asyncify_buf = GC.malloc_atomic(Context::ASYNCIFY_STACK_SIZE)
      c_stack_base = @stack.pointer + @stack.size
      entry = ->(data : Void*) : Nil { data.as(Fiber).run; nil }
      @context.@em_fiber.stack_base = c_stack_base
      @context.@em_fiber.stack_limit = @stack.pointer
      @context.@em_fiber.stack_ptr = c_stack_base
      @context.@em_fiber.entry = entry
      @context.rewind_entry = entry
      @context.@em_fiber.user_data = self.as(Void*)
      @context.@em_fiber.@asyncify_data.stack_ptr = @context.asyncify_buf
      @context.@em_fiber.@asyncify_data.stack_limit = @context.asyncify_buf + Context::ASYNCIFY_STACK_SIZE
      @context.stack_top = c_stack_base
      @context.resumable = 1
    end

    # :nodoc:
    @[NoInline]
    def self.swapcontext(current_context : Context*, new_context : Context*) : Nil
      current_context.value.resumable = 1
      new_context.value.resumable = 0
      __crystal_wasm_fiber_swap(current_context, new_context)
      current_context.value.resumable = 0
    end
  {% else %}
    # :nodoc:
    def makecontext(stack_ptr, fiber_main)
      # TODO: Implement this using Binaryen Asyncify
    end

    # :nodoc:
    @[NoInline]
    @[Naked]
    def self.swapcontext(current_context, new_context) : Nil
      # TODO: Implement this using Binaryen Asyncify
    end
  {% end %}
end
