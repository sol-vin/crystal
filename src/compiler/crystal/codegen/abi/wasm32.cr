require "../abi"

# Matches Clang's WebAssembly C ABI (`WebAssemblyABIInfo` in `clang/lib/CodeGen/Targets/WebAssembly.cpp`):
# - `void` return is `ArgType.direct(context.void)`
# - Empty aggregates (`abi_size == 0`) are ignored / direct `void`
# - Single-element aggregates (recursively containing a single non-empty scalar field or 1-element array)
#   are unwrapped to `ArgType.direct(type, cast: scalar)`
# - Multi-element aggregates (`struct` / `array`) use `StructRet` (`sret`) for returns and `ByVal` (`byval`) for args
# - `i1` (`Bool`) uses `ZExt`
class Crystal::ABI::Wasm32 < Crystal::ABI
  def abi_info(args_types : Array(Type), return_type : Type, llvm_typer : LLVMTyper) : FunctionType
    atys = args_types.map { |aty| llvm_typer.llvm_c_type(aty) }
    rty = llvm_typer.llvm_c_return_type(return_type)
    ret_def = !rty.void?
    context = llvm_typer.llvm_context

    ret_ty = compute_return_type(rty, ret_def, context)
    arg_tys = compute_arg_types(atys, context)
    FunctionType.new(arg_tys, ret_ty)
  end

  def align(type : LLVM::Type)
    target_data.abi_alignment(type).to_i32
  end

  def size(type : LLVM::Type)
    target_data.abi_size(type).to_i32
  end

  private def aggregate?(type)
    case type.kind
    when .struct?, .array?
      true
    else
      false
    end
  end

  private def single_scalar_element(type : LLVM::Type) : LLVM::Type?
    case type.kind
    when .struct?
      found : LLVM::Type? = nil
      type.struct_element_types.each do |elem|
        next if size(elem) == 0
        return nil if found
        found = elem
      end
      found ? single_scalar_element(found) : nil
    when .array?
      len = type.array_size
      return nil unless len == 1
      elem = type.element_type
      return nil if size(elem) == 0
      single_scalar_element(elem)
    else
      type
    end
  end

  private def non_struct(type, context)
    attr = type == context.int1 ? context.enum_attribute(:z_ext) : nil
    ArgType.direct(type, attr: attr)
  end

  private def compute_return_type(rty, ret_def, context)
    if !ret_def
      ArgType.direct(context.void)
    elsif aggregate?(rty)
      if size(rty) == 0
        ArgType.direct(context.void)
      elsif scalar = single_scalar_element(rty)
        attr = scalar == context.int1 ? context.enum_attribute(:z_ext) : nil
        ArgType.direct(rty, cast: scalar, attr: attr)
      else
        ArgType.indirect(rty, context.type_attribute(:struct_ret, rty))
      end
    else
      non_struct(rty, context)
    end
  end

  private def compute_arg_types(atys, context)
    atys.map do |t|
      if aggregate?(t)
        if size(t) == 0
          ArgType.ignore(t)
        elsif scalar = single_scalar_element(t)
          attr = scalar == context.int1 ? context.enum_attribute(:z_ext) : nil
          ArgType.direct(t, cast: scalar, attr: attr)
        else
          ArgType.indirect(t, context.type_attribute(:by_val, t))
        end
      else
        non_struct(t, context)
      end
    end
  end
end
