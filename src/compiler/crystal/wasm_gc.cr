require "llvm/enums/opcode"

module Crystal::WasmGC
  # WebAssembly locals live outside linear memory and are invisible to Boehm GC.
  # After LLVM optimization (and at -O0 for temporary SSA values), spill roots
  # live across collecting calls into pooled `alloca` slots on the linear stack,
  # which `libgc` scans. Volatile stores keep the backend from deleting these
  # copies, and unused pool slots are zeroed before each call so dead values do
  # not retain heap objects until the enclosing function returns.
  def self.run(mod : LLVM::Module, pointer_carrier_structs : Set(String)? = nil) : Nil
    builder = mod.new_builder
    mod.functions.each do |function|
      blocks = function.basic_blocks.to_a
      next if blocks.empty?
      next if function.naked?

      instructions = blocks.to_h { |block| {block, block.instructions.to_a} }
      roots = find_roots(function, instructions, pointer_carrier_structs)
      next if roots.empty?

      live_out = compute_liveness(blocks, instructions, roots)
      calls = collect_call_roots(blocks, instructions, roots, live_out)
      next if calls.empty?

      spill_roots(mod, builder, function, instructions[blocks.first].first, calls)
    end
  end

  private def self.find_roots(function, instructions, pointer_carrier_structs)
    root_types = Hash(LLVM::Type, Bool).new { |hash, type| hash[type] = root_type?(type, pointer_carrier_structs) }
    roots = Set(LLVM::Value).new
    defined_values = Set(LLVM::Value).new
    root_allocas = Set(LLVM::Value).new

    function.params.each do |param|
      type = param.type
      defined_values << param if spillable_type?(type)
      roots << param if root_types[type]
    end

    instructions.each_value do |values|
      values.each do |value|
        type = value.type
        defined_values << value if spillable_type?(type)
        roots << value if root_types[type]

        if opcode(value).alloca?
          alloc_type = LLVM::Type.new(LibLLVM.get_allocated_type(value))
          root_allocas << value if root_types[alloc_type]
        end
      end
    end

    # Crystal `MixedUnionType` (`{ i32, [N x i32/i64] }`) and C `union` payloads
    # hold heap pointers inside integer or integer-array SSA values after SROA /
    # InstCombine (`memcpy` -> `load i64` / `store i64` or return-by-value ->
    # `extractvalue` -> `inttoptr`). Taint integer/aggregate SSA values that
    # carry disguised pointers while still excluding pure integer addresses
    # (such as `object_id`) that never convert back into pointers or union slots.
    disguised = find_disguised_pointer_roots(instructions, roots, defined_values, root_allocas)
    roots.concat(disguised)

    # Addressable stack objects and static globals are already scanned. Inlined
    # backtrace/shadow-stack frames can otherwise add redundant roots.
    non_heap = Set(LLVM::Value).new

    instructions.each_value do |values|
      values.each { |value| non_heap << value if opcode(value).alloca? }
    end

    loop do
      changed = false
      instructions.each_value do |values|
        values.each do |value|
          unless non_heap.includes?(value)
            known = non_heap?(value, non_heap)
            changed = true if known && non_heap.add?(value)
          end
        end
      end
      break unless changed
    end

    roots.subtract(non_heap)
  end

  private def self.find_disguised_pointer_roots(instructions, roots, defined_values, root_allocas)
    disguised = Set(LLVM::Value).new

    # Forward propagation from root-typed union aggregates (`extractvalue` of
    # the `[N x i32/i64]` payload array and scalars extracted from it).
    loop do
      changed = false
      instructions.each_value do |values|
        values.each do |value|
          next if roots.includes?(value) || disguised.includes?(value)
          next unless defined_values.includes?(value)

          if opcode(value).extract_value?
            agg = operand(value, 0)
            from_disguised = disguised.includes?(agg)
            from_root_payload = roots.includes?(agg) && union_payload_extract?(agg.type, value.type)
            if from_disguised || from_root_payload
              disguised << value
              changed = true
            end
          end
        end
      end
      break unless changed
    end

    # Seed backward taint from `inttoptr`, `insertvalue` into a root aggregate,
    # and `store` of potential pointer-carrying integers/aggregates into a root
    # `alloca` (e.g. `InstCombine` folding an 8-byte union `memcpy` into `i64`).
    instructions.each_value do |values|
      values.each do |value|
        case opcode(value)
        when .int_to_ptr?
          src = operand(value, 0)
          disguised << src if defined_values.includes?(src)
        when .insert_value?
          if roots.includes?(value) || disguised.includes?(value)
            agg = operand(value, 0)
            elem = operand(value, 1)
            disguised << agg if defined_values.includes?(agg)
            disguised << elem if defined_values.includes?(elem)
          end
        when .store?
          stored = operand(value, 0)
          dest = operand(value, 1)
          if defined_values.includes?(stored) &&
             !roots.includes?(stored) &&
             could_carry_pointer_bits?(stored, root_allocas) &&
             stores_into_root_payload?(dest, stored.type, root_allocas)
            disguised << stored
          end
        end
      end
    end

    # Backward closure through integer/aggregate projections, PHIs, and selects.
    loop do
      changed = false
      instructions.each_value do |values|
        values.each do |value|
          next unless disguised.includes?(value)

          case opcode(value)
          when .trunc?, .z_ext?, .s_ext?, .bit_cast?, .freeze?, .extract_value?
            op = operand(value, 0)
            changed = true if defined_values.includes?(op) && disguised.add?(op)
          when .insert_value?, .shl?, .l_shr?, .a_shr?, .and?, .or?, .xor?
            op0 = operand(value, 0)
            op1 = operand(value, 1)
            changed = true if defined_values.includes?(op0) && disguised.add?(op0)
            changed = true if defined_values.includes?(op1) && disguised.add?(op1)
          when .select?
            t_val = operand(value, 1)
            f_val = operand(value, 2)
            changed = true if defined_values.includes?(t_val) && disguised.add?(t_val)
            changed = true if defined_values.includes?(f_val) && disguised.add?(f_val)
          when .phi?
            LibLLVM.count_incoming(value).times do |i|
              inc = LLVM::Value.new(LibLLVM.get_incoming_value(value, i))
              changed = true if defined_values.includes?(inc) && disguised.add?(inc)
            end
          end
        end
      end
      break unless changed
    end

    disguised
  end

  private def self.union_payload_extract?(agg_type : LLVM::Type, extracted_type : LLVM::Type) : Bool
    return true if extracted_type.kind.array? || extracted_type.kind.struct?
    # For single-field C unions `{ [N x i32] }` or non-tagged structs, any >=32-bit
    # extracted integer can hold a 32-bit pointer; for tagged Crystal MixedUnionType
    # `{ i32, [N x i32/i64] }`, field 0 is the `i32` type_id and field 1 is `[N x ...]`.
    if agg_type.kind.struct?
      elems = agg_type.struct_element_types
      if elems.size == 2 && elems[0].kind.integer? && elems[1].kind.array?
        return false
      end
    end
    extracted_type.kind.integer? && extracted_type.int_width >= 32
  end

  private def self.could_carry_pointer_bits?(value : LLVM::Value, root_allocas : Set(LLVM::Value)) : Bool
    type = value.type
    case type.kind
    when .integer?
      return false if type.int_width < 32
    when .array?, .struct?, .vector?
      # aggregate payload
    else
      return false
    end

    return true if value.kind.argument?

    case opcode(value)
    when .ptr_to_int?, .ptr_to_addr?, .call?, .invoke?, .call_br?,
         .extract_value?, .insert_value?, .phi?, .select?, .bit_cast?,
         .trunc?, .z_ext?, .s_ext?, .shl?, .l_shr?, .a_shr?, .and?, .or?, .xor?, .freeze?
      true
    when .load?
      src_ptr = operand(value, 0)
      base = underlying_pointer(src_ptr)
      !opcode(base).alloca? || root_allocas.includes?(base)
    else
      false
    end
  end

  private def self.stores_into_root_payload?(dest : LLVM::Value, stored_type : LLVM::Type, root_allocas : Set(LLVM::Value)) : Bool
    return false if root_allocas.empty?

    base = underlying_pointer(dest)
    return false unless root_allocas.includes?(base)

    # Ignore `store i32 %type_id, ptr (gep %Union, ptr %u, i32 0, i32 0)` into
    # the `type_id` tag slot of a Crystal MixedUnionType `{ i32, [N x ...] }`.
    if stored_type.kind.integer? && stored_type.int_width == 32 && opcode(dest).get_element_ptr?
      alloc_type = LLVM::Type.new(LibLLVM.get_allocated_type(base))
      if alloc_type.kind.struct?
        elems = alloc_type.struct_element_types
        if elems.size == 2 && elems[0].kind.integer? && elems[1].kind.array? && LibLLVM.get_num_operands(dest) == 3
          idx1 = operand(dest, 1)
          idx2 = operand(dest, 2)
          if idx1.constant? && idx2.constant? &&
             idx1.type.kind.integer? && idx2.type.kind.integer? &&
             LibLLVM.const_int_get_zext_value(idx1) == 0 &&
             LibLLVM.const_int_get_zext_value(idx2) == 0
            return false
          end
        end
      end
    end

    true
  end

  private def self.underlying_pointer(ptr : LLVM::Value) : LLVM::Value
    curr = ptr
    while curr.kind.instruction?
      case opcode(curr)
      when .get_element_ptr?, .bit_cast?, .addr_space_cast?
        curr = operand(curr, 0)
      else
        break
      end
    end
    curr
  end

  private def self.non_heap?(value, non_heap)
    case opcode(value)
    when .get_element_ptr?, .trunc?, .z_ext?, .s_ext?, .ptr_to_int?, .ptr_to_addr?, .int_to_ptr?, .bit_cast?, .addr_space_cast?
      non_heap_operand?(operand(value, 0), non_heap)
    when .phi?
      LibLLVM.count_incoming(value).times.all? do |i|
        non_heap_operand?(LLVM::Value.new(LibLLVM.get_incoming_value(value, i)), non_heap)
      end
    when .select?
      non_heap_operand?(operand(value, 1), non_heap) &&
        non_heap_operand?(operand(value, 2), non_heap)
    else
      false
    end
  end

  private def self.non_heap_operand?(value, non_heap)
    value.constant? || non_heap.includes?(value)
  end

  private def self.compute_liveness(blocks, instructions, roots)
    uses = {} of LLVM::BasicBlock => Set(LLVM::Value)
    defs = {} of LLVM::BasicBlock => Set(LLVM::Value)
    live_in = {} of LLVM::BasicBlock => Set(LLVM::Value)
    live_out = {} of LLVM::BasicBlock => Set(LLVM::Value)
    successors = {} of LLVM::BasicBlock => Array(LLVM::BasicBlock)

    blocks.each do |block|
      used = Set(LLVM::Value).new
      defined = Set(LLVM::Value).new

      instructions[block].each do |value|
        unless opcode(value).phi?
          each_operand(value) do |op|
            used << op if roots.includes?(op) && !defined.includes?(op)
          end
        end
        defined << value if roots.includes?(value)
      end

      uses[block] = used
      defs[block] = defined
      live_in[block] = Set(LLVM::Value).new
      live_out[block] = Set(LLVM::Value).new
      term = instructions[block].last

      successors[block] = Array.new(LibLLVM.get_num_successors(term)) do |i|
        LLVM::BasicBlock.new(LibLLVM.get_successor(term, i))
      end
    end

    predecessors = blocks.to_h { |block| {block, [] of LLVM::BasicBlock} }
    edge_uses = {} of {LLVM::BasicBlock, LLVM::BasicBlock} => Set(LLVM::Value)

    blocks.each do |block|
      successors[block].each do |successor|
        predecessors[successor] << block
        edge_uses[{block, successor}] = phi_edge_uses(instructions[successor], block, roots)
      end
    end

    pending = blocks.dup
    queued = blocks.to_set

    while block = pending.pop?
      queued.delete(block)
      outgoing = Set(LLVM::Value).new

      successors[block].each do |successor|
        outgoing.concat(live_in[successor])
        outgoing.concat(edge_uses[{block, successor}])
      end

      incoming = uses[block] | (outgoing - defs[block])
      live_out[block] = outgoing
      next if incoming == live_in[block]

      live_in[block] = incoming

      predecessors[block].each do |predecessor|
        pending << predecessor if queued.add?(predecessor)
      end
    end

    live_out
  end

  private def self.phi_edge_uses(instructions, predecessor, roots)
    used = Set(LLVM::Value).new

    # Phi operands are uses on incoming edges, not in the phi's block.
    instructions.each do |value|
      break unless opcode(value).phi?

      LibLLVM.count_incoming(value).times do |i|
        if LibLLVM.get_incoming_block(value, i) == predecessor.to_unsafe
          incoming = LLVM::Value.new(LibLLVM.get_incoming_value(value, i))
          used << incoming if roots.includes?(incoming)
        end
      end
    end

    used
  end

  private def self.collect_call_roots(blocks, instructions, roots, live_out)
    calls = {} of LLVM::Value => Array(LLVM::Value)

    blocks.each do |block|
      live = live_out[block].dup

      instructions[block].reverse_each do |value|
        live.delete(value)

        unless opcode(value).phi?
          each_operand(value) do |op|
            live << op if roots.includes?(op)
          end
        end

        calls[value] = live.to_a if collecting_call?(value)
      end
    end

    calls
  end

  private def self.spill_roots(mod, builder, function, first_instruction, calls)
    # A pool per LLVM type avoids casts and preserves the alignment required by
    # aggregates and 64-bit union payloads. Its size is bounded by the maximum
    # live set at any single call site.
    counts = {} of LLVM::Type => Int32
    used = {} of LLVM::Type => Int32

    calls.each_value do |values|
      used.clear
      values.each do |value|
        type = value.type
        used[type] = (used[type]? || 0) + 1
      end
      used.each do |type, count|
        counts[type] = Math.max(counts[type]? || 0, count)
      end
    end
    return if counts.empty?

    # Foreign code can call back into Crystal and collect. Keep our root frame
    # on the linear stack until the call has returned, even when the target
    # enables WebAssembly tail calls.
    disable_tail_attr = LibLLVM.create_string_attribute(
      mod.context,
      "disable-tail-calls", "disable-tail-calls".bytesize,
      "true", "true".bytesize
    )
    function.add_attribute_at(LLVM::AttributeIndex::FunctionIndex, disable_tail_attr)
    LibLLVM.position_builder_before(builder, first_instruction)

    slots = counts.to_h do |type, count|
      {type, Array.new(count) { builder.alloca(type, "gc_root") }}
    end

    calls.each do |call, values|
      LibLLVM.position_builder_before(builder, call)
      used.clear
      values.each do |value|
        type = value.type
        index = used[type]? || 0
        builder.store_volatile(value, slots[type][index])
        used[type] = index + 1
      end

      slots.each do |type, pool|
        index = used[type]? || 0
        while index < pool.size
          builder.store_volatile(type.null, pool[index])
          index += 1
        end
      end
    end
  end

  private def self.collecting_call?(value)
    case opcode(value)
    when .call?, .invoke?, .call_br?
      # LLVM intrinsics cannot allocate through GC or invoke Crystal callbacks.
      called = LLVM::Value.new(LibLLVM.get_called_value(value))
      !(called.kind.function? && called.name.starts_with?("llvm."))
    else
      false
    end
  end

  private def self.opcode(value)
    LibLLVM.get_instruction_opcode(value)
  end

  private def self.operand(value, index)
    LLVM::Value.new(LibLLVM.get_operand(value, index))
  end

  private def self.each_operand(value, &)
    LibLLVM.get_num_operands(value).times do |i|
      yield LLVM::Value.new(LibLLVM.get_operand(value, i))
    end
  end

  private def self.spillable_type?(type : LLVM::Type) : Bool
    case type.kind
    when .pointer?, .integer?, .struct?, .array?, .vector?
      true
    else
      false
    end
  end

  # Retain pointer-typed values, aggregates containing pointers, and named
  # pointer-carrying Crystal MixedUnionType / extern C union structs.
  private def self.root_type?(type : LLVM::Type, pointer_carrier_structs : Set(String)?) : Bool
    case type.kind
    when .pointer?
      true
    when .struct?
      if (name = type.struct_name) && pointer_carrier_structs.try(&.includes?(name))
        return true
      end
      type.struct_element_types.any? { |element| root_type?(element, pointer_carrier_structs) }
    when .array?, .vector?
      root_type?(type.element_type, pointer_carrier_structs)
    else
      false
    end
  end
end
