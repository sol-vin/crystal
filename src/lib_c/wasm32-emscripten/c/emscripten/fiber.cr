require "../stddef"

lib LibC
  alias EmArgCallbackFunc = Void* ->

  struct AsyncifyData
    stack_ptr : Void*
    stack_limit : Void*
    rewind_id : Int
  end

  struct EmscriptenFiber
    stack_base : Void*
    stack_limit : Void*
    stack_ptr : Void*
    entry : EmArgCallbackFunc
    user_data : Void*
    asyncify_data : AsyncifyData
  end

  fun emscripten_fiber_init(fiber : EmscriptenFiber*, entry_func : EmArgCallbackFunc, entry_func_arg : Void*, c_stack : Void*, c_stack_size : SizeT, asyncify_stack : Void*, asyncify_stack_size : SizeT) : Void
  fun emscripten_fiber_init_from_current_context(fiber : EmscriptenFiber*, asyncify_stack : Void*, asyncify_stack_size : SizeT) : Void
  fun emscripten_fiber_swap(old_fiber : EmscriptenFiber*, new_fiber : EmscriptenFiber*) : Void
  fun emscripten_stack_get_base : UInt
  fun emscripten_stack_get_end : UInt
  fun emscripten_stack_get_current : UInt
  fun emscripten_stack_set_limits(base : Void*, max : Void*) : Void
  fun _emscripten_stack_restore(sp : UInt) : Void
end
