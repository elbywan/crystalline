require "compiler/crystal/syntax"
require "./macro_engine"
require "./type_utils"
require "./query"

module Crystalline::Lightweight
  class Inference
    getter local_types = {} of String => Array(String)
    getter instance_var_types = {} of String => Array(String)
    getter class_var_types = {} of String => Array(String)
    getter current_def : Crystal::Def?
    getter current_type_name : String?
    getter? class_method_context = false
    @current_type_body : Crystal::ASTNode? = nil
    @ast : Crystal::ASTNode? = nil
    # Call sites whose untyped-arg values need the caller's locals: one
    # bounded walk of each caller infers them all (see
    # collect_pending_call_site_types).
    @pending_call_sites : Hash(Crystal::Def, Array(Crystal::Call))? = nil
    @pending_caller : Crystal::Def? = nil
    @pending_definition : Crystal::Def? = nil
    @pending_untyped : Array(Crystal::Arg)? = nil
    @pending_types : Hash(String, Array(String))? = nil
    @method_returns : Array(String)? = nil
    @source_cache = {} of String => Tuple(Crystal::ASTNode?, String)
    @evaluating_methods = Set(String).new
    @return_cache = {} of String => Array(String)
    @yield_types : Array(String)? = nil
    @type_vars = {} of String => String
    @resolving_top_assignment = false
    @definitely_exits_guard : Set(UInt64)? = nil

    def self.for(source : String, line : Int32, column : Int32, query : Query) : self?
      new(source, line, column, query).run
    end

    def initialize(@source : String, @line : Int32, @column : Int32, @query : Query)
    end

    def run : self?
      parser = Crystal::Parser.new(@source)
      parser.wants_doc = false
      ast = parser.parse
      @ast = ast

      locate_context(ast)
      if current_def = @current_def
        seed_yield_types_for(current_def)
        seed_arg_types(current_def, ast)
        seed_type_vars_from_summary
        seed_indexed_ivar_types
        process_initialize_defs(ast) unless class_method_context? || current_def.name == "initialize"
        # Class-level statements before the cursor's def (constants like
        # `ACCESSOR_MACROS = %w[...]`, ivar assignments) also seed the
        # visible state: walk the type body without entering other defs.
        if type_body = @current_type_body
          process_node(type_body, apply_cursor_bounds: true)
        end
        process_node(current_def.body)
      elsif @current_type_name
        # The cursor sits directly in a type body, not inside a def: seed
        # ivar types from the index (and from initialize arguments) so
        # `@ivar.` receivers resolve before any method is entered.
        seed_type_vars_from_summary
        process_initialize_defs(ast) unless class_method_context?
        process_node(@current_type_body.not_nil!, apply_cursor_bounds: true)
      else
        # Top-level code with no enclosing def: infer from the expressions
        # that appear before the cursor.
        process_node(ast)
      end
      self
    rescue Crystal::SyntaxException
      nil
    end

    def types_for(name : String) : Array(String)
      # Recorded types may carry unions (`TokenSpan?`, `X | ::Nil`): expand
      # them so receiver lookups see plain, known type names.
      (@local_types[name]? || [] of String).flat_map { |type_name| TypeUtils.expand_type_names(type_name) }.map { |type_name| type_name.lchop("::") }.uniq
    end

    def types_for_instance_var(name : String) : Array(String)
      # Recorded types may carry unions (`URI?`, `URI | ::Nil`): expand
      # them so receiver lookups see plain, known type names.
      (@instance_var_types[name]? || [] of String).flat_map { |type_name| TypeUtils.expand_type_names(type_name) }.map { |type_name| type_name.lchop("::") }.uniq
    end

    # Ivar reads without a recorded assignment still resolve when the
    # enclosing type declares the ivar through an accessor-with-initializer
    # (`getter local_types = {} of String => Array(String)`): the index
    # records the getter method, so fall back to its return type.
    def instance_var_types_for(name : String) : Array(String)
      local_types = types_for_instance_var(name)
      return local_types unless local_types.empty?

      if type_name = @current_type_name
        @query.methods_for(type_name, class_method: class_method_context?).each do |method|
          if method.name == name.lchop('@') && (return_type = method.return_type)
            return resolve_type_names(TypeUtils.expand_type_names(return_type))
          end
        end
      end
      [] of String
    end

    def class_var_types_for(name : String) : Array(String)
      local_types = types_for_class_var(name)
      return local_types unless local_types.empty?

      if type_name = @current_type_name
        @query.methods_for(type_name, class_method: true).each do |method|
          if method.name == name.lchop("@@") && (return_type = method.return_type)
            return resolve_type_names(TypeUtils.expand_type_names(return_type))
          end
        end
      end
      [] of String
    end

    def types_for_class_var(name : String) : Array(String)
      (@class_var_types[name]? || [] of String).flat_map { |type_name| TypeUtils.expand_type_names(type_name) }.map { |type_name| type_name.lchop("::") }.uniq
    end

    def self_types : {Array(String), Bool}
      if type_name = @current_type_name
        {[type_name], class_method_context?}
      else
        {[] of String, false}
      end
    end

    private def record_assignment_types(target : Crystal::ASTNode, types : Array(String))
      case target
      when Crystal::Var
        @local_types[target.name] = types
      when Crystal::Path
        # A constant (`CAST_SEGMENT = "__lightweight_cast__"`): record
        # it like a local so receivers resolve to the literal's type.
        @local_types[target.to_s] = types
      when Crystal::InstanceVar
        @instance_var_types[target.name] = types
      when Crystal::ClassVar
        @class_var_types[target.name] = types
      end
    end

    private def process_node(node : Crystal::ASTNode, *, apply_cursor_bounds = true)
      case node
      when Crystal::Expressions
        return unless !apply_cursor_bounds || starts_before_or_at_cursor?(node)

        node.expressions.each do |expression|
          break if apply_cursor_bounds && !starts_before_or_at_cursor?(expression)
          process_node(expression, apply_cursor_bounds: apply_cursor_bounds)
        end
      when Crystal::Assign
        if contains_cursor?(node.value)
          # The cursor sits inside the value (e.g. a proc literal or block
          # being edited): descend only, so nested flow state (rescue/ensure,
          # branches) is not overwritten by a second infer_types pass.
          process_node(node.value, apply_cursor_bounds: apply_cursor_bounds)
          return
        end

        return unless !apply_cursor_bounds || before_cursor?(node)

        value = node.value
        if value.is_a?(Crystal::ProcLiteral)
          process_proc_literal_effects(value)
        end
        types = infer_types(value)
        return if types.empty?

        record_assignment_types(node.target, types)
      when Crystal::And, Crystal::Or
        # `cond && (x = expr)` assigns inside the condition: process both
        # operands so the assignment is recorded like any other statement.
        # (Parenthesized expressions are plain `Expressions` nodes.)
        return unless !apply_cursor_bounds || starts_before_or_at_cursor?(node)

        process_node(node.left, apply_cursor_bounds: apply_cursor_bounds)
        process_node(node.right, apply_cursor_bounds: apply_cursor_bounds)
      when Crystal::OpAssign
        # `x ||= expr` (often a `||= begin ... end` block): record the
        # assignment like a plain one, and walk the value so locals
        # assigned inside the begin-block are typed.
        if contains_cursor?(node.value)
          process_node(node.value, apply_cursor_bounds: apply_cursor_bounds)
          return
        end

        return unless !apply_cursor_bounds || before_cursor?(node)

        process_node(node.value, apply_cursor_bounds: apply_cursor_bounds)
        types = infer_types(node.value)
        return if types.empty?

        case target = node.target
        when Crystal::Var
          @local_types[target.name] = types
        when Crystal::InstanceVar
          @instance_var_types[target.name] = types
        when Crystal::ClassVar
          @class_var_types[target.name] = types
        end
      when Crystal::TypeDeclaration
        # `@pending : Array({String, Int32}) = ...` — an ivar/cvar declared
        # with a restriction (and often an initializer). Type it from the
        # initializer when present, falling back to the restriction. A
        # nil-only initializer (`@cache : Hash(...)? = nil`) still carries
        # the restriction's real type.
        if apply_cursor_bounds
          if value = node.value
            if contains_cursor?(value)
              # The cursor sits inside the initializer (e.g. a block value
              # like `Thread.new do ... end`): descend so locals assigned
              # in the block type, then record the declaration itself.
              process_node(value, apply_cursor_bounds: apply_cursor_bounds)
            end
          end
        end
        types = node.value.try { |value| infer_types(value) } || [] of String
        if node.declared_type
          restriction_types = resolve_type_names(node.declared_type.to_s)
          if types.empty? || (types.all?(&.==("Nil")) && restriction_types.any?)
            types = restriction_types
          end
        end
        return if types.empty?

        case var = node.var
        when Crystal::Var
          # A local type declaration (`t : Crystal::Type?`): type it from
          # the restriction so later receivers resolve.
          @local_types[var.name] = types
        when Crystal::InstanceVar
          @instance_var_types[var.name] = types
        when Crystal::ClassVar
          @class_var_types[var.name] = types
        end
      when Crystal::MultiAssign
        if apply_cursor_bounds && node.values.any? { |value| contains_cursor?(value) }
          node.values.each do |value|
            process_node(value, apply_cursor_bounds: true) if contains_cursor?(value)
          end
          return
        end

        return unless !apply_cursor_bounds || before_cursor?(node)

        assign_multi_types(node)
      when Crystal::TupleLiteral
        # A tuple literal as a statement (`{ query.top_level_methods.select
        # {...}.flat_map {...}, false }`): descend into the elements so a
        # cursor inside a chain nested in the tuple still seeds block args.
        return unless !apply_cursor_bounds || starts_before_or_at_cursor?(node)

        node.elements.each do |element|
          break if apply_cursor_bounds && !starts_before_or_at_cursor?(element)
          process_node(element, apply_cursor_bounds: apply_cursor_bounds)
        end
      when Crystal::Call
        # The untyped-arg seed's pending call sites live inside this
        # caller: infer their values with the state at the call (one
        # bounded walk per caller instead of one per call site).
        if pending = @pending_call_sites
          if (current_caller = @pending_caller) && (pending_calls = pending[current_caller]?)
            if pending_calls.includes?(node) && (definition_p = @pending_definition) && (untyped_p = @pending_untyped) && (types_p = @pending_types)
              collect_call_site_value_types(node, definition_p, untyped_p, types_p)
            end
          end
        end
        # Descend when the cursor sits anywhere inside the call: its
        # block (whose `&.`-chained form may lack an end location), its
        # `&->` proc pointer, its object (`x.join { ... }` wraps the
        # block-carrying receiver), or one of its arguments.
        return unless !apply_cursor_bounds || before_cursor?(node) ||
                      node.block.try { |block| block_contains_cursor?(block) } ||
                      node.block_arg.try { |block_arg| contains_cursor?(block_arg) } ||
                      node.obj.try { |object| contains_cursor?(object) } ||
                      (node.args + (node.named_args || [] of Crystal::NamedArgument)).any? { |arg| contains_cursor?(arg) }

        process_call(node, apply_cursor_bounds: apply_cursor_bounds)
      when Crystal::NamedArgument
        # `foo(name: expr)` — the walk descends into the value like a
        # positional argument.
        return unless !apply_cursor_bounds || contains_cursor?(node.value)

        process_node(node.value, apply_cursor_bounds: apply_cursor_bounds)
      when Crystal::Return, Crystal::Break, Crystal::Next
        # `return unless (x = expr)` still assigns x before returning:
        # process the returned expression like any other statement.
        return unless !apply_cursor_bounds || starts_before_or_at_cursor?(node)

        if node.is_a?(Crystal::Return)
          if collector = @method_returns
            if exp = node.exp
              collector.concat(infer_types(exp))
            else
              collector << "Nil"
            end
          end
        end
        node.exp.try { |exp| process_node(exp, apply_cursor_bounds: apply_cursor_bounds) }
      when Crystal::If
        return unless !apply_cursor_bounds || starts_before_or_at_cursor?(node)

        process_if(node, apply_cursor_bounds: apply_cursor_bounds)
      when Crystal::Unless
        return unless !apply_cursor_bounds || starts_before_or_at_cursor?(node)

        process_unless(node, apply_cursor_bounds: apply_cursor_bounds)
      when Crystal::Case
        return unless !apply_cursor_bounds || starts_before_or_at_cursor?(node)

        process_case(node, apply_cursor_bounds: apply_cursor_bounds)
      when Crystal::ProcLiteral
        # `walker = ->(current : Crystal::ASTNode, ...) do ... end`:
        # seed the parameter restrictions and walk the body like a def.
        return unless !apply_cursor_bounds || starts_before_or_at_cursor?(node)

        proc_def = node.def
        proc_def.args.each do |arg|
          next unless restriction = arg.restriction
          @local_types[arg.name] = resolve_type_names(restriction.to_s)
        end
        process_node(proc_def.body, apply_cursor_bounds: apply_cursor_bounds)
      when Crystal::UninitializedVar
        # `walker = uninitialized Proc(...)` parses directly as an
        # UninitializedVar statement (no Assign wrapper): type the
        # declared local so proc-typed receivers resolve.
        return unless !apply_cursor_bounds || before_cursor?(node)

        if var = node.var.as?(Crystal::Var)
          @local_types[var.name] = [node.declared_type.to_s]
        end
      when Crystal::While
        return unless !apply_cursor_bounds || starts_before_or_at_cursor?(node)

        process_loop(node.cond, node.body, truthy_in_body: true, apply_cursor_bounds: apply_cursor_bounds)
      when Crystal::Until
        return unless !apply_cursor_bounds || starts_before_or_at_cursor?(node)

        process_loop(node.cond, node.body, truthy_in_body: false, apply_cursor_bounds: apply_cursor_bounds)
      when Crystal::Select
        return unless !apply_cursor_bounds || starts_before_or_at_cursor?(node)

        node.whens.each do |when_node|
          when_node.conds.each { |cond| process_node(cond, apply_cursor_bounds: apply_cursor_bounds) }
          process_node(when_node.body, apply_cursor_bounds: apply_cursor_bounds)
        end
        node.else.try { |else_node| process_node(else_node, apply_cursor_bounds: apply_cursor_bounds) }
      when Crystal::ExceptionHandler
        return unless !apply_cursor_bounds || starts_before_or_at_cursor?(node)

        process_exception_handler(node, apply_cursor_bounds: apply_cursor_bounds)
      when Crystal::MacroIf
        # `{% if %}` / `{% else %}` branches are raw macro text: reparse
        # and walk both so locals assigned behind a compile-time flag
        # (`{% if flag?(:preview_mt) %}` scheduler/fiber code) type the
        # same as plain statements.
        return unless !apply_cursor_bounds || starts_before_or_at_cursor?(node)

        process_macro_if(node, apply_cursor_bounds: apply_cursor_bounds)
      else
        return unless !apply_cursor_bounds || before_cursor?(node)
      end
    end

    private def infer_types(node : Crystal::ASTNode) : Array(String)
      case node
      when Crystal::Expressions
        # Parenthesized expressions evaluate left to right; assignments
        # before the tail (`(display = x; display)`) feed the result.
        return [] of String if node.expressions.empty?
        node.expressions[0...-1].each { |expression| process_node(expression, apply_cursor_bounds: false) }
        infer_expression_result_types(node.expressions.last)
      when Crystal::ExceptionHandler
        # A begin/end expression's value is the union of the normal body
        # (or else clause) and each rescue branch.
        types = [] of String
        types.concat(node.else ? infer_expression_result_types(node.else.not_nil!) : infer_expression_result_types(node.body))
        node.rescues.try &.each do |rescue_clause|
          types.concat(infer_expression_result_types(rescue_clause.body))
        end
        types.uniq
      when Crystal::UninitializedVar
        # `x = uninitialized Proc(A, B, R)` declares the variable's
        # type: use the declared type name so proc-typed locals
        # (`walker.call`) resolve.
        [node.declared_type.to_s]
      when Crystal::ProcLiteral
        # `x = ->(a : T, b : U) do ... end` — the literal's signature
        # names the proc type, so proc-typed locals resolve. The params
        # and body are proc-local: derive the body's value on a saved
        # state so nothing leaks into the enclosing scope.
        proc_def = node.def
        inputs = proc_def.args.compact_map do |arg|
          arg.restriction.try(&.to_s)
        end
        output = proc_literal_output_types(node).first? || "Nil"
        ["Proc(#{inputs.join(", ")}, #{output})"]
      when Crystal::ProcPointer
        infer_proc_pointer_types(node)
      when Crystal::Var
        if node.name == "self"
          self_types[0]
        else
          local_types = types_for(node.name)
          if local_types.empty?
            local_types = top_level_assignment_types(node.name)
          end
          if local_types.empty? && (type_name = @current_type_name)
            # A bare name may be a getter/method on the enclosing type
            # (`handlers.each` where `handlers` is a `getter`).
            @query.methods_for(type_name, class_method: class_method_context?).each do |method|
              if method.name == node.name && (return_type = method.return_type)
                local_types = resolve_type_names(TypeUtils.expand_type_names(return_type))
                break
              end
            end
          end
          local_types
        end
      when Crystal::InstanceVar
        instance_var_types_for(node.name)
      when Crystal::ReadInstanceVar
        object_types = infer_types(node.obj)
        var_name = node.name.starts_with?('@') ? node.name : "@#{node.name}"
        return [] of String if object_types.empty?
        object_types.flat_map do |type_name|
          resolved = resolve_type_name_deep(type_name, @current_type_name)
          @query.instance_vars_for(resolved)[var_name]? || [] of String
        end.uniq
      when Crystal::ClassVar
        class_var_types_for(node.name)
      when Crystal::Self
        self_types[0]
      when Crystal::Path, Crystal::Generic
        raw_name = node.to_s
        constant_types = constant_value_types_for_path(raw_name)
        return constant_types unless constant_types.empty?
        if type_name = @query.resolve_type_name(raw_name, namespace: @current_type_name)
          [type_name]
        elsif raw_name.includes?('(') || raw_name.starts_with?("Pointer") || raw_name.ends_with?('*')
          [raw_name]
        else
          [] of String
        end
      when Crystal::NilLiteral
        ["Nil"]
      when Crystal::BoolLiteral
        ["Bool"]
      when Crystal::CharLiteral
        ["Char"]
      when Crystal::StringLiteral, Crystal::StringInterpolation
        ["String"]
      when Crystal::SymbolLiteral
        ["Symbol"]
      when Crystal::RegexLiteral
        ["Regex"]
      when Crystal::NumberLiteral
        [number_kind_name(node.kind)]
      when Crystal::RangeLiteral
        from_types = node.from.is_a?(Crystal::Nop) ? ["Nil"] : infer_types(node.from)
        to_types = node.to.is_a?(Crystal::Nop) ? ["Nil"] : infer_types(node.to)
        from_type = from_types.empty? ? "Nil" : join_union_types(from_types)
        to_type = to_types.empty? ? "Nil" : join_union_types(to_types)
        ["Range(#{from_type}, #{to_type})"]
      when Crystal::Global
        case node.name
        when "$~" then ["Regex::MatchData"]
        when "$?" then ["Process::Status"]
        else           [] of String
        end
      when Crystal::MagicConstant
        case node.name
        when .magic_line?, .magic_end_line? then ["Int32"]
        when .magic_file?, .magic_dir?      then ["String"]
        else                                     [] of String
        end
      when Crystal::TypeOf
        expression_types = node.expressions.flat_map { |expression| infer_types(expression) }.uniq
        return [] of String if expression_types.empty?
        expression_types.map { |type_name|
          type_name.ends_with?(".class") ? type_name : "#{type_name}.class"
        }.uniq
      when Crystal::SizeOf, Crystal::InstanceSizeOf, Crystal::AlignOf, Crystal::InstanceAlignOf, Crystal::OffsetOf
        ["Int32"]
      when Crystal::PointerOf
        exp = node.exp
        inner_types = if exp.is_a?(Crystal::Call) && exp.obj.nil? && exp.args.empty?
                        local = types_for(exp.name)
                        local.empty? ? infer_types(exp) : local
                      else
                        infer_types(exp)
                      end
        inner_types.map { |type_name| "Pointer(#{type_name})" }.uniq
      when Crystal::Asm
        ["Nil"]
      when Crystal::ArrayLiteral
        infer_array_literal_types(node)
      when Crystal::HashLiteral
        infer_hash_literal_types(node)
      when Crystal::NamedTupleLiteral
        infer_named_tuple_literal_types(node)
      when Crystal::Call
        infer_call_types(node)
      when Crystal::Cast, Crystal::NilableCast
        # `x.as(T)` / `x.as?(T)` are compiler specials that parse as
        # dedicated nodes: the target type names the result.
        target_name = node.to.to_s
        parts = TypeUtils.expand_type_names(target_name).map { |part| resolve_type_name_deep(part, @current_type_name) }.reject(&.empty?).uniq
        unless parts.empty?
          if node.is_a?(Crystal::NilableCast) && !parts.includes?("Nil")
            parts << "Nil"
          end
          return parts
        end
        [] of String
      when Crystal::If, Crystal::Unless
        infer_conditional_result_types(node)
      when Crystal::Case
        infer_case_result_types(node)
      when Crystal::Select
        infer_select_result_types(node)
      when Crystal::Or
        infer_or_types(node)
      when Crystal::And
        infer_and_types(node)
      when Crystal::Not
        ["Bool"]
      when Crystal::RespondsTo
        ["Bool"]
      when Crystal::IsA
        ["Bool"]
      when Crystal::MacroExpression
        if node.exp.is_a?(Crystal::Path) && node.exp.to_s == "Crystal::TARGET_TRIPLE"
          ["String"]
        else
          [] of String
        end
      when Crystal::Yield
        @yield_types || [] of String
      when Crystal::Splat, Crystal::DoubleSplat
        infer_types(node.is_a?(Crystal::Splat) ? node.exp : node.as(Crystal::DoubleSplat).exp)
      when Crystal::While
        infer_loop_result_types(node.cond, node.body, truthy_in_body: true)
      when Crystal::Until
        infer_loop_result_types(node.cond, node.body, truthy_in_body: false)
      when Crystal::Return, Crystal::Break, Crystal::Next
        node.exp.try { |exp| infer_types(exp) } || ["Nil"]
      when Crystal::TupleLiteral
        tuple_part_types = node.elements.map do |element|
          element_types = infer_types(element)
          next nil if element_types.empty?
          join_union_types(element_types)
        end
        resolved_parts = tuple_part_types.compact
        return ["Tuple"] if resolved_parts.empty?

        # An unresolvable element drops out of the tuple type rather than
        # collapsing the whole literal: `{a, b, c}` keeps typing `t[0]`
        # when only `b` is unknown.
        ["Tuple(#{resolved_parts.join(", ")})"]
      else
        [] of String
      end
    end

    # The value a proc literal produces when called — its body's last
    # expression on a saved state (the params and body are proc-local and
    # must not leak into the enclosing scope). Used by the `Proc(...)`
    # literal typing and by `x.try &->...` call sites, which yield the
    # proc's result rather than the proc itself.
    private def top_level_assignment_types(name : String) : Array(String)
      return [] of String if @resolving_top_assignment
      ast = @ast
      return [] of String unless ast
      @resolving_top_assignment = true
      begin
        found = [] of String
        walker = uninitialized Proc(Crystal::ASTNode, Nil)
        walker = ->(node : Crystal::ASTNode) do
          return if !found.empty?
          case node
          when Crystal::Assign
            if (target = node.target).is_a?(Crystal::Var) && target.name == name
              found.concat(infer_types(node.value))
            end
          when Crystal::Expressions
            node.expressions.each { |e| walker.call(e) }
          when Crystal::ClassDef, Crystal::ModuleDef
            walker.call(node.body)
          end
        end
        walker.call(ast)
        found.uniq
      ensure
        @resolving_top_assignment = false
      end
    end

    private def proc_literal_output_types(node : Crystal::ProcLiteral) : Array(String)
      saved_state = current_state
      begin
        node.def.args.each do |arg|
          next unless restriction = arg.restriction
          @local_types[arg.name] = resolve_type_names(restriction.to_s)
        end
        infer_expression_result_types(node.def.body)
      ensure
        restore_state(saved_state)
      end
    end

    # A proc literal can mutate captured locals; merge its body effects
    # back into the enclosing scope (parameters stay proc-local).
    private def process_proc_literal_effects(node : Crystal::ProcLiteral)
      base_state = current_state
      saved = current_state
      begin
        node.def.args.each { |arg| seed_arg_restriction(arg) }
        process_node(node.def.body, apply_cursor_bounds: false)
        changed = current_state
      ensure
        restore_state(base_state)
      end

      param_names = node.def.args.map(&.name).reject(&.empty?).to_set
      changed_locals = changed[0].reject { |name, _| param_names.includes?(name) }
      @local_types = base_state[0].merge(changed_locals) { |_, old_types, new_types| (old_types + new_types).uniq }
      @instance_var_types = base_state[1].merge(changed[1]) { |_, old_types, new_types| (old_types + new_types).uniq }
      @class_var_types = base_state[2].merge(changed[2]) { |_, old_types, new_types| (old_types + new_types).uniq }
    end

    private def assign_multi_types(node : Crystal::MultiAssign)
      value_types = if node.values.size == 1
                      destructured_value_types(node.values.first)
                    else
                      node.values.map { |value| infer_types(value) }
                    end

      splat_index = node.targets.index { |target| target.is_a?(Crystal::Splat) }
      tail_count = splat_index ? node.targets.size - splat_index - 1 : 0

      node.targets.each_with_index do |target, index|
        if target.is_a?(Crystal::Splat)
          start_index = index
          end_index = value_types.size - tail_count
          splat_parts = [] of String
          if end_index > start_index
            value_types[start_index...end_index].each do |part_types|
              next if part_types.empty?
              splat_parts << join_union_types(part_types)
            end
          end
          types = ["Tuple(#{splat_parts.join(", ")})"]
          record_assignment_types(target.exp, types)
          next
        end

        source_index = if splat_index && index > splat_index
                         value_types.size - (node.targets.size - index)
                       else
                         index
                       end
        next unless types = value_types[source_index]?
        next if types.empty?

        case target
        when Crystal::Var
          # Tuple parts are bare names (`TypeInfo`): resolve them against
          # the enclosing namespace so receiver lookups hit the
          # fully-qualified index entry.
          @local_types[target.name] = types.map { |type_name|
            @query.resolve_type_name(type_name, namespace: @current_type_name) || type_name
          }.uniq
        when Crystal::InstanceVar
          @instance_var_types[target.name] = types
        when Crystal::ClassVar
          @class_var_types[target.name] = types
        end
      end
    end

    private def process_call(node : Crystal::Call, *, apply_cursor_bounds : Bool)
      # Indexed ivar assignment (`@cache[key] = value`) parses as a `[]=`
      # call: the ivar itself is still typed by the assigned value.
      if node.name == "[]=" && (obj = node.obj).is_a?(Crystal::InstanceVar)
        if value = node.args.last?
          types = infer_types(value)
          @instance_var_types[obj.name] = types unless types.empty?
        end
      end

      if apply_cursor_bounds
        if object = node.obj
          if contains_cursor?(object)
            process_node(object, apply_cursor_bounds: true)
            return
          end
        end

        (node.args + (node.named_args || [] of Crystal::NamedArgument)).each do |arg|
          if contains_cursor?(arg)
            process_node(arg, apply_cursor_bounds: true)
            return
          end
        end
      end

      block = node.block
      return unless block
      # A block before the cursor still assigns locals/ivars the cursor can
      # see; only a block *after* the cursor is out of scope.
      return unless block_contains_cursor?(block) || before_cursor?(node)

      saved_local_types = @local_types.dup
      saved_type_name = @current_type_name
      scope_type = yield_scope_type_for_call(node, inferred_object_types = (node.obj.try { |o| infer_types(o) } || [] of String))
      begin
        seeded_arg_names = seed_block_arg_types(node, block)
        if scope_type && contains_cursor?(block)
          @current_type_name = scope_type
        end
        process_node(block.body, apply_cursor_bounds: apply_cursor_bounds)
      ensure
        @current_type_name = saved_type_name unless scope_type && contains_cursor?(block)
        # Block args and new block-only locals do not leak into the
        # enclosing scope; only assignments to pre-existing outer locals
        # (closure capture) survive.
        merged = @local_types
        unless contains_cursor?(block)
          merged = merged.reject do |name, _|
            seeded_arg_names.try(&.includes?(name)) == true || !saved_local_types.has_key?(name)
          end
        end
        @local_types = saved_local_types.merge(merged) { |_, old_value, new_value| (old_value + new_value).uniq }
      end
    end

    private def seed_block_arg_types(node : Crystal::Call, block : Crystal::Block, object_types : Array(String)? = nil) : Array(String)
      arg_types = block_argument_types(node, object_types)
      if arg_types.empty?
        arg_types = block_arg_types_from_methods(node, object_types || [] of String)
      end
      if block.args.empty?
        # Shorthand blocks (`map(&.@caption)`, `map(&.size)`) use the
        # synthetic `__arg0` variable as the yielded element.
        if first_types = arg_types.first?
          if !first_types.empty?
            @local_types["__arg0"] = first_types.dup
          end
        end
        return [] of String
      end
      return [] of String if arg_types.empty?

      # A single tuple element destructured into multiple block params
      # (`map { |k, v| ... }` on `Array(Tuple(K, V))`): split the tuple's
      # elements across the params.
      if block.args.size > arg_types.size
        if first = arg_types.first?
          if first.size == 1
            if tuple_parts = TypeUtils.tuple_element_types(first.first)
              arg_types = tuple_parts
            end
          elsif first.size == block.args.size
            # A destructured element delivered as one entry holding the
            # per-arg types: split it across the params.
            arg_types = first.map { |type_name| [type_name] }
          end
        end
      end

      names = [] of String
      block.args.each_with_index do |arg, index|
        types = arg_types[index]? || [] of String
        if arg.name.empty?
          # `|(a, b)|` — a destructured block param: the parser gives it
          # an empty name and keeps the sub-vars in `block.unpacks`.
          # Split the tuple element types across the sub-params.
          if unpacked = block.unpacks.try(&.[index]?)
            sub_names = unpacked.expressions.compact_map { |exp| exp.as?(Crystal::Var).try(&.name) }
            element_types = types.flat_map { |type_name| TypeUtils.tuple_element_types(type_name) || [] of Array(String) }
            if !sub_names.empty? && sub_names.size == element_types.size
              sub_names.each_with_index do |sub_name, sub_index|
                @local_types[sub_name] = element_types[sub_index]
                names << sub_name
              end
            end
          end
        elsif !types.empty?
          @local_types[arg.name] = types.map { |type_name|
            @query.resolve_type_name(type_name, namespace: @current_type_name) || type_name
          }.uniq
          names << arg.name
        end
      end
      names
    end

    private def block_argument_types(node : Crystal::Call, object_types : Array(String)? = nil) : Array(Array(String))
      # A bare call (`each_direct_def(...) do |definition|`) resolves on
      # the enclosing type: fall back to the self types as the receiver.
      # The caller usually already typed the receiver (chains re-enter the
      # sub-chain here otherwise): reuse it when passed.
      object_types = object_types || (node.obj.try { |object| infer_types(object) } || self_types[0])
      # The receiver type may be a union string (`Array(T) | ::Nil`):
      # split it so each branch is matched structurally below.
      object_types = object_types.flat_map { |t| TypeUtils.expand_type_names(t) }.uniq

      # The accumulator/object types depend on the call arguments, not
      # just the receiver: these two stay name-keyed (the declaration
      # `& : (U, T) -> U` cannot express the memo's type).
      if node.name == "reduce"
        return reduce_block_argument_types(node, object_types)
      end

      if node.name == "each_with_object"
        element_types = array_block_argument_types(object_types).first?
        memo_types = node.args.first?.try { |arg| infer_types(arg) } || [] of String
        return [] of Array(String) if element_types.nil? || memo_types.empty?
        return [element_types, memo_types]
      end

      # `try`/`tap` yield the receiver itself (non-nil): only the call
      # site knows the receiver's type.
      if node.name == "try" || node.name == "tap"
        return [] of Array(String) if object_types.empty?
        non_nil_types = object_types.reject(&.==("Nil")).uniq
        return non_nil_types.empty? ? [] of Array(String) : [non_nil_types]
      end

      # `each_with_index(offset = 0, &)` / `each_char_with_index(offset = 0, &)`
      # are declared without a block restriction: their shape cannot be
      # derived, so they stay name-keyed.
      if node.name == "each_with_index" || node.name == "each_char_with_index"
        element_types = if node.name == "each_char_with_index"
                          char_types_for(object_types)
                        else
                          array_block_argument_types(object_types).first?
                        end
        return [] of Array(String) unless element_types
        return [element_types, ["Int32"]]
      end

      # `each_char(&)` on String yields Char.
      if node.name == "each_char"
        char_types = char_types_for(object_types)
        return [] of Array(String) unless char_types
        return [char_types]
      end

      # Structural: yield contracts derived from the method's own block
      # restriction (`map(& : T -> U)` on an element receiver yields the
      # element). Covers each/map/select/reject/find/compact_map/flat_map/
      # index_by/group_by/map_with_index/each_key/each_value and any
      # other stdlib method whose declaration carries the shape.
      object_types.flat_map { |type_name| summary_block_argument_types(type_name, node.name) }
    end

    private def summary_block_argument_types(type_name : String, method_name : String) : Array(Array(String))
      # A class-method call (`OptionParser.parse do |parser|`) records its
      # contracts under class_method=true: query both views.
      contracts = (@query.method_contracts_for(type_name, method_name, class_method: false) +
                   @query.method_contracts_for(type_name, method_name, class_method: true)).uniq
      return [] of Array(String) if contracts.empty?

      block_types = [] of Array(String)
      contracts.each do |contract|
        if contract.block_args.any?
          block_types.concat(contract.block_args.map(&.dup))
          next
        end

        # The receiver's own types substitute the declaration's vars
        # (`Array(T)#map` yields the receiver's element, whatever T is).
        case contract.kind
        when .yield_self?
          block_types << contract.types unless contract.types.empty?
        when .yield_element?
          if element_types = TypeUtils.enumerable_element_types(type_name)
            block_types << element_types
          end
        when .yield_element_with_index?
          if element_types = TypeUtils.enumerable_element_types(type_name)
            block_types << element_types
            block_types << ["Int32"]
          end
        when .yield_key?
          if key_types = TypeUtils.hash_key_types(type_name)
            block_types << key_types
          end
        when .yield_value?
          if value_types = TypeUtils.hash_value_types(type_name)
            block_types << value_types
          end
        when .yield_key_value?
          if key_types = TypeUtils.hash_key_types(type_name)
            if value_types = TypeUtils.hash_value_types(type_name)
              block_types << key_types
              block_types << value_types
            end
          end
        end
      end
      block_types
    end

    private def array_block_argument_types(object_types : Array(String)) : Array(Array(String))
      return [] of Array(String) if object_types.empty?

      element_types = object_types.flat_map { |type_name| TypeUtils.array_element_types(type_name) || [] of String }.uniq
      element_types.empty? ? [] of Array(String) : [element_types]
    end

    # `each_char`-family methods on a String receiver yield Char (and
    # Int32 for the indexed forms): the declarations use a bare `&`, so
    # the yield shape is name-keyed.
    private def char_types_for(object_types : Array(String)) : Array(String)?
      return nil unless object_types.any?(&.==("String"))
      ["Char"]
    end

    private def reduce_block_argument_types(node : Crystal::Call, object_types : Array(String)) : Array(Array(String))
      element_types = object_types.flat_map { |type_name| TypeUtils.array_element_types(type_name) || [] of String }.uniq
      return [] of Array(String) if element_types.empty?

      accumulator_types = if memo = node.args.first?
                            memo_types = infer_types(memo)
                            memo_types.empty? ? element_types : memo_types
                          else
                            element_types
                          end
      return [] of Array(String) if accumulator_types.empty?

      [accumulator_types.uniq, element_types]
    end

    private def destructured_value_types(node : Crystal::ASTNode) : Array(Array(String))
      case node
      when Crystal::TupleLiteral
        node.elements.map { |element| infer_types(element) }
      else
        infer_types(node).flat_map do |type_name|
          if tuple_types = TypeUtils.tuple_element_types(type_name)
            tuple_types
          else
            [] of Array(String)
          end
        end
      end
    end

    private def infer_or_types(node : Crystal::Or) : Array(String)
      left_types = infer_types(node.left)
      right_types = infer_types(node.right)

      (left_types.reject(&.==("Nil")) + right_types.reject(&.==("NoReturn"))).uniq
    end

    private def infer_and_types(node : Crystal::And) : Array(String)
      left_types = infer_types(node.left)
      right_types = infer_types(node.right)
      nil_types = left_types.select(&.==("Nil"))

      (nil_types + right_types).uniq
    end

    private def infer_method_missing_types(type_name : String, node : Crystal::Call) : Array(String)?
      candidates = @query.macros_named("method_missing").select do |macro_info|
        macro_info.owner == type_name || macro_info.owner.split("::").last == type_name.split("::").last
      end
      return nil if candidates.empty?
      code = begin
        MacroEngine.expand_method_missing(candidates.first, node, @query, type_name)
      rescue
        return nil
      end
      infer_expanded_code(code)
    end

    private def matching_runtime_macros(name : String, *, global : Bool = false) : Array(MacroInfo)
      candidates = @query.macros_named(name)
      return [] of MacroInfo if candidates.empty?
      if global
        top = candidates.select { |macro_info| macro_info.owner == "::" }
        return top unless top.empty?
        return candidates
      end
      current = @current_type_name
      exact = candidates.select { |macro_info| current && macro_info.owner == current }
      return exact unless exact.empty?
      top = candidates.select { |macro_info| macro_info.owner == "::" }
      return top unless top.empty?
      candidates
    end

    private def infer_macro_call_types(node : Crystal::Call) : Array(String)?
      candidates = matching_runtime_macros(node.name, global: node.global?)
      return nil if candidates.empty?
      macro_info = MacroEngine.find_matching_macro(candidates, node) || return nil
      code = begin
        MacroEngine.expand_macro(macro_info, node, @query, @current_type_name)
      rescue
        return nil
      end
      infer_expanded_code(code)
    end

    private def infer_expanded_code(code : String) : Array(String)?
      cleaned = code.gsub(/%([a-zA-Z_][a-zA-Z0-9_]*)/) { "__macro_#{$1}" }
      return [] of String if cleaned.strip.empty?
      parsed = begin
        Crystal::Parser.new(cleaned).parse
      rescue Crystal::SyntaxException
        return nil
      end

      saved_local_types = @local_types.dup
      saved_ivar_types = @instance_var_types.dup
      saved_class_var_types = @class_var_types.dup
      saved_query = @query
      begin
        if parsed.is_a?(Crystal::Expressions)
          if parsed.expressions.empty?
            return [] of String
          end
          parsed.expressions[0...-1].each { |expression| process_node(expression, apply_cursor_bounds: false) }
          infer_expression_result_types(parsed.expressions.last)
        else
          infer_expression_result_types(parsed)
        end
      ensure
        @local_types = saved_local_types
        @instance_var_types = saved_ivar_types
        @class_var_types = saved_class_var_types
        @query = saved_query
      end
    end

    private def unify_type_mapping(restriction : String, actual : String, mapping : Hash(String, String))
      restriction = restriction.strip
      actual = actual.strip
      return if restriction.empty? || actual.empty?
      if restriction.matches?(/\A\*?[A-Z]\d*\z/)
        var = restriction.lchop('*')
        mapping[var] ||= actual
        return
      end
      if restriction.ends_with?(".class") && (base = restriction.rchop(".class")).matches?(/\A[A-Z]\d*\z/)
        mapping[base] ||= actual.rchop(".class")
        return
      end
      if restriction.includes?('|')
        parts = TypeUtils.split_top_level(restriction, '|')
        if parts.size > 1
          chosen = parts.find { |part| @query.type_accepts?(actual, part.strip) || part.strip == actual } || parts.first?
          unify_type_mapping(chosen, actual, mapping) if chosen
          return
        end
      end
      if restriction.includes?(" ->")
        return
      end
      if restriction.includes?('(') && actual.includes?('(')
        r_base = restriction.split('(').first
        a_base = actual.split('(').first
        if r_base != a_base
          if r_base.in?("Enumerable", "Indexable", "Iterable", "Comparable")
            r_open0 = restriction.index('(') || return
            r_args0 = TypeUtils.split_top_level(restriction[r_open0 + 1...-1], ',')
            element_types = TypeUtils.enumerable_element_types(actual)
            if element_types && !element_types.empty? && !r_args0.empty?
              unify_type_mapping(r_args0.first, element_types.first, mapping)
            end
          end
          return
        end
        r_open = restriction.index('(') || return
        a_open = actual.index('(') || return
        r_args = TypeUtils.split_top_level(restriction[r_open + 1...-1], ',')
        a_args = TypeUtils.split_top_level(actual[a_open + 1...-1], ',')
        if r_args.size == a_args.size
          r_args.each_with_index do |r_arg, index|
            unify_type_mapping(r_arg, a_args[index], mapping)
          end
        elsif r_args.first?.try(&.starts_with?("*"))
          splat = r_args.first.lchop('*')
          mapping[splat] ||= a_args.join(", ")
        end
      end
    end

    private def build_call_type_mapping(method : MethodInfo, node : Crystal::Call?, receiver_type : String? = nil) : Hash(String, String)
      mapping = {} of String => String
      if owner = receiver_type
        if owner.includes?('(')
          @query.type_var_mapping(owner).each { |key, value| mapping[key] = value }
        end
      end
      if owner = method.owner
        if owner.includes?('(')
          @query.type_var_mapping(owner).each { |key, value| mapping[key] ||= value }
        end
      end
      return mapping unless node

      positional = node.args.map { |arg| infer_argument_types(arg) }
      named = {} of String => Array(String)
      node.named_args.try &.each { |arg| named[arg.name] = infer_argument_types(arg.value) }
      method.args.each_with_index do |arg, index|
        actual_types = named[arg.name]? || named[arg.external_name.to_s]? || positional[index]?
        next unless actual_types && !actual_types.empty?
        actual = join_union_types(actual_types)
        if restriction = arg.restriction
          unify_type_mapping(restriction, actual, mapping)
        end
      end
      mapping
    end

    private def parse_proc_restriction(restriction : String?, mapping : Hash(String, String)) : {Array(Array(String)), String?}
      return {[] of Array(String), nil} unless restriction
      normalized = restriction.strip
      if normalized.starts_with?('(') && normalized.ends_with?(')')
        normalized = normalized[1...-1]
      end
      arrow = normalized.rindex(" ->")
      return {[] of Array(String), nil} unless arrow
      input_part = normalized[0...arrow].strip
      output_part = normalized[arrow + 3..].strip
      inputs = [] of Array(String)
      unless input_part.empty?
        TypeUtils.split_top_level(input_part, ',').each do |part|
          substituted = TypeUtils.substitute_generic_params(part.strip, mapping)
          inputs << resolve_type_names(TypeUtils.expand_type_names(substituted))
        end
      end
      output = nil.as(String?)
      unless output_part.empty?
        substituted_output = TypeUtils.substitute_generic_params(output_part, mapping)
        output = substituted_output
      end
      {inputs, output}
    end

    private def infer_block_with_arg_types(node : Crystal::Call, block : Crystal::Block, arg_types : Array(Array(String))) : Array(String)
      saved_local_types = @local_types.dup
      saved_ivars = @instance_var_types.dup
      saved_cvars = @class_var_types.dup
      begin
        if block.args.empty?
          if first = arg_types.first?
            @local_types["__arg0"] = first.dup unless first.empty?
          end
        else
          block.args.each_with_index do |arg, index|
            types = arg_types[index]? || arg_types.first? || [] of String
            @local_types[arg.name] = types.dup unless arg.name.empty? || types.empty?
          end
        end
        tail = infer_expression_result_types(block.body)
        nexts = [] of String
        collect_control_types(block.body, include_break: false, include_next: true, include_return: false, nexts: nexts)
        (tail + nexts).uniq
      ensure
        @local_types = saved_local_types
        @instance_var_types = saved_ivars
        @class_var_types = saved_cvars
      end
    end

    # Compute the types passed by a method's `yield` statements when they are
    # not declared through a typed block restriction.
    private def yield_arg_types_for_method(method : MethodInfo, node : Crystal::Call?, mapping : Hash(String, String)) : Array(Array(String))
      return [] of Array(String) unless method.origin
      ast, source_text = parsed_method_source(method)
      return [] of Array(String) unless ast
      def_node = find_def_node(ast, method)
      return [] of Array(String) unless def_node

      positional_types = node ? node.args.map { |arg| infer_argument_types(arg) } : [] of Array(String)
      named_types = {} of String => Array(String)
      if node
        node.named_args.try &.each { |arg| named_types[arg.name] = infer_argument_types(arg.value) }
      end

      saved_source = @source
      saved_ast = @ast
      saved_query = @query
      saved_current_type = @current_type_name
      saved_locals = @local_types.dup
      saved_ivars = @instance_var_types.dup
      saved_cvars = @class_var_types.dup
      saved_class_context = @class_method_context
      saved_type_vars = @type_vars.dup
      saved_line = @line
      saved_column = @column
      begin
        if current_path = @query.current_source_path
          if File.expand_path(current_path) != File.expand_path(method.origin.not_nil!)
            if scoped = @query.scoped_for_file(method.origin.not_nil!)
              @query = scoped
            end
          end
        end
        @source = source_text
        @ast = ast
        @current_type_name = method.owner == "::" ? nil : method.owner
        @class_method_context = method.class_method
        @type_vars = mapping.dup
        @local_types = {} of String => Array(String)
        @instance_var_types = {} of String => Array(String)
        @class_var_types = {} of String => Array(String)
        if owner = @current_type_name
          @query.instance_vars_for(owner).each do |name, types|
            @instance_var_types[name] = types.flat_map { |t| resolve_type_names(TypeUtils.expand_type_names(t)) }.uniq
          end
        end
        seed_def_args(def_node, node, positional_types, named_types, mapping)
        yields = [] of Crystal::Yield
        collector = uninitialized Proc(Crystal::ASTNode, Nil)
        collector = ->(current : Crystal::ASTNode) do
          case current
          when Crystal::Yield
            yields << current
          when Crystal::Expressions
            current.expressions.each { |e| collector.call(e) }
          when Crystal::If
            collector.call(current.then)
            current.else.try { |e| collector.call(e) }
          when Crystal::Unless
            collector.call(current.then)
            current.else.try { |e| collector.call(e) }
          when Crystal::Case
            current.whens.each { |w| collector.call(w.body) }
            current.else.try { |e| collector.call(e) }
          when Crystal::Block
            collector.call(current.body)
          when Crystal::Call
            current.block.try { |b| collector.call(b) }
            current.args.each { |a| collector.call(a) }
          end
        end
        collector.call(def_node.body)
        result = if first_yield = yields.first?
                   first_yield.exps.map { |exp| infer_types(exp) }
                 else
                   [] of Array(String)
                 end
        result
      ensure
        @source = saved_source
        @ast = saved_ast
        @query = saved_query
        @current_type_name = saved_current_type
        @local_types = saved_locals
        @instance_var_types = saved_ivars
        @class_var_types = saved_cvars
        @class_method_context = saved_class_context
        @type_vars = saved_type_vars
        @line = saved_line
        @column = saved_column
      end
    end

    private def block_arg_types_from_methods(node : Crystal::Call, object_types : Array(String)) : Array(Array(String))
      candidate_methods = [] of MethodInfo
      if node.obj && !object_types.empty?
        object_types.each do |type_name|
          base = type_name.ends_with?(".class") ? type_name.rchop(".class") : type_name
          klass = type_name.ends_with?(".class")
          candidate_methods.concat(@query.methods_named(base, node.name, class_method: klass))
          candidate_methods.concat(@query.methods_named(base, node.name, class_method: !klass)) unless klass
        end
      else
        if (current = @current_type_name) && !node.global?
          candidate_methods.concat(@query.methods_named(current, node.name, class_method: class_method_context?))
        end
        if candidate_methods.empty?
          candidate_methods.concat(@query.top_level_methods.select { |method| method.name == node.name && @query.visible_from_file?(method) })
        end
      end
      return [] of Array(String) if candidate_methods.empty?
      selected = select_call_overloads(candidate_methods, node, object_types)
      selected.each do |method|
        mapping = build_call_type_mapping(method, node, object_types.first?)
        if restriction = method.block_restriction
          inputs, _output = parse_proc_restriction(restriction, mapping)
          return inputs unless inputs.empty?
        end
        if method.block_arg
          inputs, _output = parse_proc_restriction(method.block_arg.try(&.restriction.try(&.to_s)), mapping)
          return inputs unless inputs.empty?
        end
        yield_args = yield_arg_types_for_method(method, node, mapping)
        return yield_args unless yield_args.empty?
      end
      [] of Array(String)
    end

    private def yield_scope_type_for_method(method : MethodInfo) : String?
      return unless method.origin
      ast, _source_text = parsed_method_source(method)
      return unless ast
      def_node = find_def_node(ast, method)
      return unless def_node
      scope_node = nil.as(Crystal::ASTNode?)
      walker = uninitialized Proc(Crystal::ASTNode, Nil)
      walker = ->(current : Crystal::ASTNode) do
        return if scope_node
        case current
        when Crystal::Yield
          if scope = current.scope
            scope_node = scope
          end
        when Crystal::Expressions
          current.expressions.each { |e| walker.call(e) }
        when Crystal::If
          walker.call(current.then)
          current.else.try { |e| walker.call(e) }
        when Crystal::Unless
          walker.call(current.then)
          current.else.try { |e| walker.call(e) }
        when Crystal::Call
          current.block.try { |b| walker.call(b) }
        when Crystal::Block
          walker.call(current.body)
        end
      end
      walker.call(def_node.body)
      return unless scope_node
      case scope = scope_node.not_nil!
      when Crystal::Call
        if scope.name == "new"
          if obj = scope.obj
            raw = obj.to_s
            return @query.resolve_type_name(raw, namespace: @current_type_name) || raw
          end
        elsif obj = scope.obj
          types = infer_types(obj)
          return types.first?
        end
      when Crystal::Path, Crystal::Generic
        return @query.resolve_type_name(scope.to_s, namespace: @current_type_name) || scope.to_s
      end
      nil
    end

    private def yield_scope_type_for_call(node : Crystal::Call, object_types : Array(String) = [] of String) : String?
      candidate_methods = [] of MethodInfo
      if node.obj && !object_types.empty?
        object_types.each do |type_name|
          base = type_name.ends_with?(".class") ? type_name.rchop(".class") : type_name
          klass = type_name.ends_with?(".class")
          candidate_methods.concat(@query.methods_named(base, node.name, class_method: klass))
          candidate_methods.concat(@query.methods_named(base, node.name, class_method: !klass)) unless klass
        end
      else
        if (current = @current_type_name) && !node.global?
          candidate_methods.concat(@query.methods_named(current, node.name, class_method: class_method_context?))
        end
        if candidate_methods.empty?
          candidate_methods.concat(@query.top_level_methods.select { |method| method.name == node.name && @query.visible_from_file?(method) })
        end
      end
      return if candidate_methods.empty?
      selected = select_call_overloads(candidate_methods, node, object_types)
      selected.each do |method|
        if scope = yield_scope_type_for_method(method)
          return scope
        end
      end
      nil
    end

    private def infer_call_block_result_types(method : MethodInfo, node : Crystal::Call, mapping : Hash(String, String)) : Array(String)
      return [] of String unless node.block || node.block_arg
      inputs = [] of Array(String)
      output = nil.as(String?)
      if restriction = method.block_restriction
        inputs, output = parse_proc_restriction(restriction, mapping)
      elsif block_arg = method.block_arg
        inputs, output = parse_proc_restriction(block_arg.restriction.try(&.to_s), mapping)
      end
      if inputs.empty?
        inputs = yield_arg_types_for_method(method, node, mapping)
      end
      scope_type = node.block ? yield_scope_type_for_method(method) : nil
      results = if block = node.block
                  if scope_type
                    saved_type = @current_type_name
                    begin
                      @current_type_name = scope_type
                      infer_block_with_arg_types(node, block, inputs)
                    ensure
                      @current_type_name = saved_type
                    end
                  else
                    infer_block_with_arg_types(node, block, inputs)
                  end
                elsif block_arg = node.block_arg
                  case block_arg
                  when Crystal::ProcLiteral then proc_literal_output_types(block_arg)
                  when Crystal::ProcPointer
                    pointer_types = infer_types(block_arg)
                    pointer_types.flat_map do |type_name|
                      TypeUtils.generic_type_arguments(type_name, "Proc", nil).try(&.last?) || [] of String
                    end
                  else
                    types = infer_types(block_arg)
                    proc_returns = types.compact_map do |type_name|
                      TypeUtils.generic_type_arguments(type_name, "Proc", nil).try(&.last?)
                    end
                    proc_returns.empty? ? types : proc_returns.uniq
                  end
                else
                  [] of String
                end
      if output && output.matches?(/\A[A-Z]\d*\z/)
        if first_result = results.first?
          mapping[output] ||= first_result
        end
      end
      results
    end

    private def generic_constructor_type(object : Crystal::ASTNode, node : Crystal::Call) : String?
      raw = object.to_s.strip
      if raw.includes?("(")
        base = raw.split("(").first.strip
        normalized = raw.gsub(/,\s*/, ", ")
        if @query.generic_template(base) || @query.find_type(base)
          return normalized
        end
      end
      resolved_base = @query.resolve_type_name(raw, namespace: @current_type_name) || raw
      template = @query.generic_template(raw) || @query.generic_template(resolved_base)
      return nil unless template && template.name.includes?("(")
      base = raw
      open = template.name.index('(') || return base
      params = TypeUtils.split_top_level(template.name[open + 1...-1], ',')
      return base if params.empty?

      mapping = {} of String => String
      arg_types = node.args.map { |arg| infer_argument_types(arg) }
      named_types = {} of String => Array(String)
      node.named_args.try &.each { |arg| named_types[arg.name] = infer_argument_types(arg.value) }
      methods = @query.methods_named(base, "new", class_method: true)
      methods.each do |method|
        temp = {} of String => String
        method.args.each_with_index do |arg, index|
          actual_types = named_types[arg.name]? || named_types[arg.external_name.to_s]? || arg_types[index]?
          next unless actual_types && !actual_types.empty?
          actual = join_union_types(actual_types)
          if restriction = arg.restriction
            unify_type_mapping(restriction, actual, temp)
          elsif params.size == 1
            temp[params.first] ||= actual
          end
        end
        mapping = temp if temp.size > mapping.size
      end
      if mapping.size < params.size && arg_types.size >= params.size
        params.each_with_index do |param, index|
          mapping[param] ||= arg_types[index].first? || param
        end
      end
      if params.all? { |param| mapping.has_key?(param) }
        "#{base}(#{params.map { |param| mapping[param] }.join(", ")})"
      else
        base
      end
    end

    private def infer_method_call_return_types(method : MethodInfo, node : Crystal::Call, receiver_types : Array(String)) : Array(String)
      return [] of String if method.macro
      mapping = build_call_type_mapping(method, node, receiver_types.first?)
      has_block = !node.block.nil? || !node.block_arg.nil?
      block_results = infer_call_block_result_types(method, node, mapping)
      evaluated = evaluate_method_return_types(method, node, receiver_types, mapping, has_block ? block_results : nil)
      return evaluated unless evaluated.empty?

      if return_type = method.return_type
        substituted = TypeUtils.substitute_generic_params(return_type, mapping)
        receiver = receiver_types.first?
        substituted = TypeUtils.substitute_free_vars(substituted, method.free_vars, receiver) if receiver && !method.free_vars.empty?
        expanded = TypeUtils.expand_type_names(substituted).map do |type_name|
          type_name == "self" ? (receiver || method.owner) : type_name
        end
        return resolve_type_names(expanded, method.owner)
      end
      [] of String
    end

    # Evaluate the return type of a source-defined method by walking its
    # body with the lightweight inference state. Used for untyped defs
    # (or defs whose recorded syntax return is incomplete) when a call is
    # answered. Prelude methods carry no `origin` and are never evaluated.
    private def evaluate_method_return_types(method : MethodInfo, call : Crystal::Call?, receiver_types : Array(String) = [] of String,
                                             mapping : Hash(String, String) = {} of String => String,
                                             block_yield_types : Array(String)? = nil) : Array(String)
      origin = method.origin
      return [] of String unless origin
      mapping_key = mapping.to_a.sort.map { |pair| "#{pair[0]}=#{pair[1]}" }.join(",")
      key = "#{method.owner}:#{method.name}:#{method.location.try(&.line_number)}:#{method.location.try(&.column_number)}:#{mapping_key}:#{receiver_types.join("|")}"
      if cached = @return_cache[key]?
        return cached
      end
      return [] of String if @evaluating_methods.includes?(key)
      @evaluating_methods << key
      begin
        ast, source_text = parsed_method_source(method)
        return [] of String unless ast
        def_node = find_def_node(ast, method)
        return [] of String unless def_node
        if def_node.return_type
          substituted = TypeUtils.substitute_generic_params(def_node.return_type.to_s, mapping)
          parts = TypeUtils.expand_type_names(substituted).map do |part|
            part == "self" ? (receiver_types.first? || method.owner) : part
          end
          parts = parts.map { |part| TypeUtils.substitute_generic_params(part, mapping) }
          saved_vars = @type_vars
          @type_vars = mapping.dup
          result = begin
            resolve_type_names(parts, method.owner)
          ensure
            @type_vars = saved_vars
          end
          @return_cache[key] = result
          return result
        end

        # Capture call argument types in the caller's state before swapping
        # into the callee's scope.
        positional_types = [] of Array(String)
        named_types = {} of String => Array(String)
        if call
          call.args.each do |arg|
            if arg.is_a?(Crystal::Splat)
              inner_types = infer_argument_types(arg.exp)
              expanded = inner_types.flat_map do |inner|
                if tuple_parts = TypeUtils.tuple_element_types(inner)
                  tuple_parts.map { |part| part }
                else
                  [[inner]]
                end
              end
              if expanded.empty?
                positional_types << inner_types
              else
                positional_types.concat(expanded)
              end
            elsif arg.is_a?(Crystal::DoubleSplat)
              # handled as named-tuple options parameter below
            else
              positional_types << infer_argument_types(arg)
            end
          end
          call.named_args.try &.each { |named_arg| named_types[named_arg.name] = infer_argument_types(named_arg.value) }
        end

        saved_source = @source
        saved_ast = @ast
        saved_query = @query
        saved_current_type = @current_type_name
        saved_current_def = @current_def
        saved_self_types = @local_types.dup
        saved_ivars = @instance_var_types.dup
        saved_cvars = @class_var_types.dup
        saved_class_context = @class_method_context
        saved_returns = @method_returns
        saved_yield_types = @yield_types
        saved_type_vars = @type_vars
        saved_line = @line
        saved_column = @column
        begin
          if current_path = @query.current_source_path
            if File.expand_path(current_path) != File.expand_path(origin)
              if scoped = @query.scoped_for_file(origin)
                @query = scoped
              end
            end
          end
          @source = source_text
          @ast = ast
          @current_type_name = method.owner == "::" ? nil : method.owner
          @current_def = def_node
          @class_method_context = method.class_method
          @local_types = {} of String => Array(String)
          @instance_var_types = {} of String => Array(String)
          @class_var_types = {} of String => Array(String)
          @method_returns = [] of String
          @type_vars = mapping.dup
          if (ty = receiver_types.first?) && ty.includes?('(')
            @query.type_var_mapping(ty).each { |key, value| @type_vars[key] ||= value }
          end
          @yield_types = block_yield_types
          if @yield_types.nil? && (block_arg = def_node.block_arg)
            if restriction = block_arg.restriction
              if restriction.is_a?(Crystal::ProcNotation)
                if output = restriction.output
                  @yield_types = resolve_type_names(TypeUtils.substitute_generic_params(output.to_s, @type_vars))
                end
              else
                text = restriction.to_s
                if text.includes?("->")
                  output_text = text.split("->").last.strip
                  @yield_types = resolve_type_names(TypeUtils.substitute_generic_params(output_text, @type_vars)) unless output_text.empty?
                end
              end
            end
          end

          if owner = @current_type_name
            @query.instance_vars_for(owner).each do |name, types|
              @instance_var_types[name] = types.flat_map do |t|
                resolve_type_names(TypeUtils.expand_type_names(TypeUtils.substitute_generic_params(t, @type_vars)))
              end.uniq
            end
            @query.class_vars_for(owner).each do |name, types|
              @class_var_types[name] = types.flat_map { |t| resolve_type_names(TypeUtils.expand_type_names(t)) }.uniq
            end
          end

          seed_def_args(def_node, call, positional_types, named_types, @type_vars)
          body = def_node.body
          if MacroEngine.contains_macro?(body)
            type_env = @type_vars.dup
            def_node.args.each_with_index do |arg, index|
              if restriction = arg.restriction
                rewrite = restriction.to_s
                if rewrite.matches?(/\A[A-Z]\d*\z/)
                  if value_types = positional_types[index]?
                    if actual = value_types.first?
                      type_env[rewrite] = actual
                    end
                  elsif name = arg.external_name
                    if value_types = named_types[arg.name]? || named_types[name]?
                      if actual = value_types.first?
                        type_env[rewrite] = actual
                      end
                    end
                  end
                end
              end
            end
            code = MacroEngine.expand_body(body, @query, @current_type_name, type_env)
            if parsed_body = (begin
                 Crystal::Parser.new(code).parse
               rescue Crystal::SyntaxException
                 nil
               end)
              body = parsed_body
            end
          end
          tail_types = if body.is_a?(Crystal::Expressions) && !body.expressions.empty?
                         body.expressions[0...-1].each { |expression| process_node(expression, apply_cursor_bounds: false) }
                         infer_expression_result_types(body.expressions.last)
                       else
                         infer_expression_result_types(body)
                       end
          result = (@method_returns || [] of String) + tail_types
          result = result.map { |type_name| resolve_type_name_deep(type_name, @current_type_name) }.reject(&.empty?).uniq
          @return_cache[key] = result
          result
        ensure
          @source = saved_source
          @ast = saved_ast
          @query = saved_query
          @current_type_name = saved_current_type
          @current_def = saved_current_def
          @local_types = saved_self_types
          @instance_var_types = saved_ivars
          @class_var_types = saved_cvars
          @class_method_context = saved_class_context
          @method_returns = saved_returns
          @yield_types = saved_yield_types
          @type_vars = saved_type_vars
          @line = saved_line
          @column = saved_column
        end
      ensure
        @evaluating_methods.delete(key)
      end
    end

    private def seed_def_args(def_node : Crystal::Def, call : Crystal::Call?, positional_types : Array(Array(String)),
                              named_types : Hash(String, Array(String)), mapping : Hash(String, String) = {} of String => String)
      splat_index = def_node.splat_index
      if (double = def_node.double_splat) && call
        call.args.each do |arg|
          next unless arg.is_a?(Crystal::DoubleSplat)
          types = infer_argument_types(arg.exp)
          @local_types[double.name] = types unless types.empty? || double.name.empty?
        end
      end
      def_node.args.each_with_index do |arg, index|
        if splat_index == index && !arg.name.empty?
          collected = [] of String
          if index < positional_types.size
            positional_types[index..].each do |types|
              next if types.empty?
              collected << join_union_types(types)
            end
          end
          if collected.empty?
            if actual = named_types[arg.name]?
              @local_types[arg.name] = actual
            end
          else
            tuple_type = collected.size == 1 ? "Tuple(#{collected.first})" : "Tuple(#{collected.join(", ")})"
            @local_types[arg.name] = [tuple_type]
          end
          next
        end
        actual_types = named_types[arg.name]? || positional_types[index]?
        if restriction = arg.restriction
          text = restriction.to_s
          if actual_types && !actual_types.empty? &&
             (text.matches?(/\A\*?[A-Z]\d*\z/) || text.includes?('_') || !mapping.empty?)
            substituted = TypeUtils.substitute_generic_params(text, mapping)
            if substituted != text || text.matches?(/\A\*?[A-Z]\d*\z/) || text.includes?('_')
              @local_types[arg.name] = actual_types.flat_map { |t| resolve_type_names(TypeUtils.expand_type_names(t)) }.uniq
            else
              seed_arg_restriction(arg)
            end
          else
            seed_arg_restriction(arg)
          end
        elsif actual_types && !actual_types.empty?
          @local_types[arg.name] = actual_types
        elsif default = arg.default_value
          types = infer_types(default)
          @local_types[arg.name] = types unless types.empty?
        end
      end
      if block_arg = def_node.block_arg
        if (restriction = block_arg.restriction) && !block_arg.name.empty?
          restriction_text = restriction.to_s
          if restriction.is_a?(Crystal::ProcNotation)
            parts = (restriction.inputs || [] of Crystal::ASTNode).map { |part| TypeUtils.substitute_generic_params(part.to_s, mapping) } + [TypeUtils.substitute_generic_params(restriction.output.to_s, mapping)]
            restriction_text = "Proc(#{parts.join(", ")})"
          else
            restriction_text = TypeUtils.substitute_generic_params(restriction_text, mapping)
          end
          @local_types[block_arg.name] = resolve_type_names([restriction_text])
        end
      end
    end

    private def parsed_method_source(method : MethodInfo) : {Crystal::ASTNode?, String}
      filename = method.location.try(&.filename).try(&.to_s) || method.origin
      return {nil, ""} unless filename
      current_path = @query.current_source_path
      if current_path && File.expand_path(filename) == File.expand_path(current_path)
        return {@ast, @source}
      end
      key = File.expand_path(filename)
      if cached = @source_cache[key]?
        return cached
      end
      source = @query.source_text_for(filename)
      unless source
        unless File.file?(filename)
          @source_cache[key] = {nil, ""}
          return {nil, ""}
        end
        source = File.read(filename)
      end
      ast = begin
        parser = Crystal::Parser.new(source)
        parser.wants_doc = true
        parser.filename = filename
        parser.parse
      rescue
        nil
      end
      result = {ast, source}
      @source_cache[key] = result
      result
    end

    private def find_def_node(ast : Crystal::ASTNode, method : MethodInfo) : Crystal::Def?
      target_line = method.location.try(&.line_number)
      found = nil.as(Crystal::Def?)
      walker = uninitialized Proc(Crystal::ASTNode, Nil)
      walker = ->(node : Crystal::ASTNode) do
        case node
        when Crystal::Def
          if node.name == method.name && node.receiver.nil? == !method.class_method
            if target_line.nil? || node.location.try(&.line_number) == target_line
              found = node
            elsif found.nil? && (loc = node.location) && target_line
              # fallback match by name if location points at the keyword/name line nearby
              found = node if loc.line_number == target_line || loc.line_number + 1 == target_line
            end
          end
        when Crystal::Expressions
          node.expressions.each { |e| walker.call(e) unless found }
        when Crystal::ClassDef, Crystal::ModuleDef, Crystal::LibDef, Crystal::CStructOrUnionDef
          walker.call(node.body) unless found
        when Crystal::VisibilityModifier
          walker.call(node.exp) unless found
        end
      end
      walker.call(ast)
      found
    end

    private def infer_proc_pointer_types(node : Crystal::ProcPointer) : Array(String)
      input_types = [] of String
      output_types = [] of String

      if object = node.obj
        object_types = infer_types(object)
        object_types.each do |type_name|
          base = type_name.ends_with?(".class") ? type_name.rchop(".class") : type_name
          klass = type_name.ends_with?(".class")
          methods = @query.methods_named(base, node.name, class_method: klass)
          if methods.empty? && !klass
            methods = @query.methods_named(base, node.name, class_method: true)
          end
          if method = methods.first?
            method.args.each do |arg|
              if restriction = arg.restriction
                input_types.concat(resolve_type_names(TypeUtils.expand_type_names(restriction)))
              end
            end
            evaluated = evaluate_method_return_types(method, nil, [base])
            if !evaluated.empty?
              output_types.concat(evaluated)
            elsif return_type = method.return_type
              output_types.concat(resolve_type_names(TypeUtils.expand_type_names(return_type), method.owner))
            end
          else
            stdlib = stdlib_return_types([type_name], node.name)
            output_types.concat(stdlib) unless stdlib.empty?
          end
        end
      else
        methods = @query.top_level_methods.select { |method| method.name == node.name && @query.visible_from_file?(method) }
        if (current = @current_type_name) && !node.global?
          methods = @query.methods_named(current, node.name, class_method: class_method_context?) + methods
        end
        if method = methods.first?
          method.args.each do |arg|
            if restriction = arg.restriction
              input_types.concat(resolve_type_names(TypeUtils.expand_type_names(restriction)))
            elsif (arg_index = method.args.index(arg)) && (pointer_arg = node.args[arg_index]?)
              input_types.concat(resolve_type_names(TypeUtils.expand_type_names(pointer_arg.to_s)))
            end
          end
          evaluated = evaluate_method_return_types(method, nil)
          if !evaluated.empty?
            output_types.concat(evaluated)
          elsif return_type = method.return_type
            output_types.concat(resolve_type_names(TypeUtils.expand_type_names(return_type), method.owner))
          end
        end
      end

      input_types = input_types.uniq
      output = output_types.uniq.first? || "Nil"
      return ["Proc(#{output})"] if input_types.empty?
      ["Proc(#{input_types.join(", ")}, #{output})"]
    end

    private def infer_call_types(node : Crystal::Call) : Array(String)
      infer_call_types_inner(node)
    end

    # Public hook for Definitions/Completion to reuse the same overload
    # selection with the current inference state.
    def select_methods_for_call(methods : Array(MethodInfo), node : Crystal::Call, receiver_types : Array(String) = [] of String) : Array(MethodInfo)
      select_call_overloads(methods, node, receiver_types)
    end

    def return_types_for_call(method : MethodInfo, node : Crystal::Call, receiver_types : Array(String) = [] of String) : Array(String)
      infer_method_call_return_types(method, node, receiver_types)
    end

    # Pick the overloads a call can dispatch to. Restricts candidates by
    # argument shape (positional/named/splat/block), then by type
    # compatibility, and keeps only the most specific match(es). Without
    # any known argument types every candidate that accepts the call shape
    # is kept, preserving the old union approximation.
    private def select_call_overloads(methods : Array(MethodInfo), node : Crystal::Call, receiver_types : Array(String) = [] of String) : Array(MethodInfo)
      return methods if methods.size <= 1

      positional_nodes = node.args
      named_nodes = node.named_args || [] of Crystal::NamedArgument
      has_block = !node.block.nil? || !node.block_arg.nil?
      positional_types = positional_nodes.map { |arg| infer_argument_types(arg) }
      named_types = {} of String => Array(String)
      named_nodes.each { |named_arg| named_types[named_arg.name] = infer_argument_types(named_arg.value) }

      scored = methods.compact_map do |method|
        if score = score_method_call(method, positional_nodes, positional_types, named_nodes, named_types, has_block, receiver_types)
          {score, method}
        end
      end
      return methods if scored.empty?

      best = scored.max_of { |(score, _method)| score }
      scored.select { |(score, _method)| score == best }.map { |(_score, method)| method }
    end

    private def infer_argument_types(node : Crystal::ASTNode) : Array(String)
      if node.is_a?(Crystal::Out)
        return infer_argument_types(node.exp)
      end
      if node.is_a?(Crystal::Splat) || node.is_a?(Crystal::DoubleSplat)
        inner = node.is_a?(Crystal::Splat) ? node.exp : node.as(Crystal::DoubleSplat).exp
        types = infer_argument_types(inner)
        return types.flat_map { |type_name| TypeUtils.tuple_element_types(type_name).try(&.flatten.uniq) || [type_name] }.uniq
      end
      infer_types(node)
    end

    private def score_method_call(method : MethodInfo, positional_nodes : Array(Crystal::ASTNode), positional_types : Array(Array(String)),
                                  named_nodes : Array(Crystal::NamedArgument), named_types : Hash(String, Array(String)),
                                  has_block : Bool, receiver_types : Array(String)) : Int32?
      positional_params, named_params, splat_param, named_only = split_method_params(method)
      call_positional = positional_nodes.size
      named_keys = named_types.keys

      # Named args must resolve to a parameter or **kwargs.
      unless method.double_splat
        named_keys.each do |key|
          unless named_params.any? { |arg| arg_name(arg) == key } ||
                 positional_params.any? { |arg| arg_name(arg) == key }
            return nil
          end
        end
      end

      supplied_named = named_keys.to_set

      # Positional argument counts: without a splat the call cannot exceed
      # the declared positional slots; required slots must be supplied
      # positionally or by name.
      if splat_param.nil?
        return nil if call_positional > positional_params.size
        required_slots = 0
        positional_params.each_with_index do |arg, index|
          next if index < call_positional
          next if arg.has_default
          next if supplied_named.includes?(arg_name(arg))
          required_slots += 1
        end
        return nil if required_slots > 0
      else
        # Positional arguments before the splat that are required must be
        # supplied; extras go into the splat.
        positional_params.each_with_index do |arg, index|
          break if index >= call_positional
          _ = arg
        end
      end

      named_params.each do |arg|
        next if arg.has_default
        return nil unless supplied_named.includes?(arg_name(arg))
      end

      score = 0
      # Match positional args to their parameter slots.
      limit = Math.min(call_positional, positional_params.size)
      limit.times do |index|
        arg = positional_params[index]
        return nil unless score = match_restriction(score, arg, positional_types[index], positional_nodes[index], method, receiver_types)
      end
      if splat_param && call_positional > positional_params.size
        (positional_params.size...call_positional).each do |index|
          return nil unless score = match_restriction(score, splat_param, positional_types[index], positional_nodes[index], method, receiver_types)
        end
      elsif splat_param && call_positional == positional_params.size && named_params.none? && method.double_splat.nil?
        # `*items` still accepts zero elements; nothing to check.
      end

      # Named args matched by external/internal name.
      named_nodes.each do |named_arg|
        arg = (named_params + positional_params).find { |candidate| arg_name(candidate) == named_arg.name }
        if arg
          return nil unless score = match_restriction(score, arg, named_types[named_arg.name], named_arg.value, method, receiver_types)
        elsif method.double_splat
          double = method.double_splat.not_nil!
          if restriction = double.restriction
            named_types[named_arg.name].each do |type_name|
              unless TypeUtils.expand_type_names(restriction).any? { |expected| @query.type_accepts?(type_name, expected) || type_name == expected }
                return nil
              end
            end
          end
        end
      end

      score += 10 if splat_param.nil?
      # Block presence: overloads carrying a block parameter are preferred
      # when a block is passed, and non-block overloads otherwise.
      block_param = !method.block_arg.nil? || !method.block_restriction.nil?
      if has_block
        score += block_param ? 40 : 5
      else
        score += block_param ? 5 : 20
      end

      score
    end

    private def split_method_params(method : MethodInfo) : {Array(ArgInfo), Array(ArgInfo), ArgInfo?, Bool}
      positional = [] of ArgInfo
      named = [] of ArgInfo
      splat = nil
      named_only = false
      method.args.each do |arg|
        if arg.splat && arg.name.empty?
          named_only = true
        elsif arg.splat
          splat = arg
          named_only = true
        elsif named_only
          named << arg
        else
          positional << arg
        end
      end
      {positional, named, splat, named_only}
    end

    private def arg_name(arg : ArgInfo) : String
      if external = arg.external_name
        return external unless external.empty?
      end
      arg.name
    end

    private def match_restriction(score : Int32, arg : ArgInfo, value_types : Array(String), value_node : Crystal::ASTNode,
                                  method : MethodInfo, receiver_types : Array(String)) : Int32?
      restriction = arg.restriction
      return score if restriction.nil? || restriction.empty? || value_types.empty?

      expected_parts = TypeUtils.expand_type_names(restriction).map(&.lchop("::"))
      # `self` in an instance method means the owning type.
      expected_parts = expected_parts.map { |part| part == "self" ? method.owner : part }
      # A bare type variable / underscore wildcard accepts anything.
      return score if expected_parts.any? { |part| part == "_" || part.matches?(/\A\*?[A-Z]\d*\z/) }

      # Proc notation (`Int32 -> Void`, `(Int32, String -> Bool)`).
      if restriction.includes?("->")
        return score + 10 if value_types.any? { |type_name| type_name.starts_with?("Proc") }
      end

      best_for_arg = nil.as(Int32?)
      exact_score = expected_parts.size == 1 ? 100 : 90
      expected_parts.each do |expected|
        value_types.each do |actual|
          if actual == expected
            best_for_arg = Math.max(best_for_arg || 0, exact_score)
          elsif expected.ends_with?(".class") && actual == expected.rchop(".class")
            best_for_arg = Math.max(best_for_arg || 0, exact_score - 10)
          elsif actual.ends_with?(".class") && expected == actual.rchop(".class")
            best_for_arg = Math.max(best_for_arg || 0, exact_score - 10)
          elsif numeric_literal_autocast?(value_node, actual, expected)
            best_for_arg = Math.max(best_for_arg || 0, 70)
          elsif @query.type_accepts?(actual, expected)
            best_for_arg = Math.max(best_for_arg || 0, 60)
          end
        end
      end

      return nil if best_for_arg.nil?
      score + best_for_arg
    end

    NUMERIC_TYPES = %w[Int8 Int16 Int32 Int64 Int128 UInt8 UInt16 UInt32 UInt64 UInt128 Float32 Float64]
    INTEGER_TYPES = %w[Int8 Int16 Int32 Int64 Int128 UInt8 UInt16 UInt32 UInt64 UInt128]

    private def numeric_literal_autocast?(value_node : Crystal::ASTNode, actual : String, expected : String) : Bool
      return false unless value_node.is_a?(Crystal::NumberLiteral)
      expected_base = expected.split('(').first
      actual_base = actual.split('(').first
      return true if expected_base == "Number" || actual_base == expected_base
      return true if NUMERIC_TYPES.includes?(expected_base) && INTEGER_TYPES.includes?(actual_base) && !%w[Float32 Float64].includes?(actual_base)
      return true if %w[Float32 Float64].includes?(expected_base) && (INTEGER_TYPES.includes?(actual_base) || %w[Float32 Float64].includes?(actual_base))
      false
    end

    private def pointer_target_type(restriction : String?) : String?
      return unless restriction
      text = restriction.strip
      if text.ends_with?("*")
        text = "Pointer(#{text[0...-1]})"
      end
      TypeUtils.pointer_element_types(text).try(&.first?)
    end

    private def apply_out_parameter_effects(node : Crystal::Call, methods : Array(MethodInfo))
      node.args.each_with_index do |arg_node, index|
        next unless arg_node.is_a?(Crystal::Out)
        exp = arg_node.exp
        name = exp.is_a?(Crystal::Var) ? exp.name : (exp.is_a?(Crystal::Call) && exp.obj.nil? ? exp.name : nil)
        next unless name
        methods.each do |method|
          next unless method_arg = method.args[index]?
          if target = pointer_target_type(method_arg.restriction)
            @local_types[name] = [target]
          end
        end
      end
    end

    private def infer_call_types_inner(node : Crystal::Call) : Array(String)
      if node.name == "`"
        return ["String"]
      end

      # A bare identifier that names a known local variable (some parser
      # paths keep it as a zero-argument call) resolves like the variable.
      if node.obj.nil? && node.args.empty? && node.named_args.nil? && node.block.nil? && node.block_arg.nil? && !node.has_parentheses?
        local = types_for(node.name)
        return local unless local.empty?
      end

      # Macro invocation: expand the macro body and infer the resulting
      # expression in the caller's state.
      if node.obj.nil?
        if macro_types = infer_macro_call_types(node)
          return macro_types unless macro_types.empty?
        end
      end

      if node.obj.nil? && node.name == "previous_def"
        if owner = @current_type_name
          if current = @current_def
            previous_methods = @query.methods_for(owner, class_method: @class_method_context).select do |method|
              method.name == current.name.to_s &&
                method.location.try(&.line_number) &&
                current.location.try(&.line_number) &&
                method.location.not_nil!.line_number < current.location.not_nil!.line_number
            end
            previous = previous_methods.max_by? { |method| method.location.try(&.line_number) || 0 }
            if previous
              return infer_method_call_return_types(previous, node, [owner])
            end
          end
        end
      end

      if node.name == "allocate"
        if object = node.obj
          if type_name = type_expression_name(object)
            if @query.find_type(type_name)
              return [type_name]
            end
          end
        end
      end

      if node.name == "new"
        if object = node.obj
          if object.is_a?(Crystal::Path) || object.is_a?(Crystal::Generic)
            if generic_type = generic_constructor_type(object, node)
              return [generic_type]
            end
          end
          if type_name = type_expression_name(object)
            return [type_name] if @query.find_type(type_name)
          end
        elsif class_method_context?
          # A bare `new` in a class method (`def self.from_program`):
          # instantiates the enclosing type.
          if (type_name = @current_type_name) && @query.find_type(type_name)
            return [type_name]
          end
        end
      end

      # `Bytes[...]` / `StaticArray[...]` are compiler-backed collection
      # constructors parsed as `[]` / `[]=` calls on a type path.
      if object = node.obj
        if object.is_a?(Crystal::Path) || object.is_a?(Crystal::Generic)
          receiver_name = object.to_s
          if node.name.in?("[]", "[]=")
            if receiver_name == "Bytes"
              return ["Slice(UInt8)"]
            elsif receiver_name == "StaticArray" && node.name == "[]"
              element_types = node.args.flat_map { |arg| infer_types(arg) }.uniq
              if !element_types.empty?
                return ["StaticArray(#{join_union_types(element_types)}, #{node.args.size})"]
              end
            end
          end
        end
      end

      # The receiver's types are the base of every path below: compute
      # them once. Re-inferring per path made long block-carrying chains
      # (`a.map {...}.reject {...}.select {...}`) re-type the whole
      # sub-chain at every level — quadratic-to-exponential per request.
      object_types = node.obj.try { |object| infer_types(object) } || [] of String
      if node.name == "new" && object_types.any?(&.ends_with?(".class"))
        return object_types.map { |type_name| type_name.rchop(".class") }.uniq
      end

      # `x.try { ... }` / `x.try &->URI.parse(String)`: the receiver is
      # yielded to the block (or proc) and the call evaluates to the
      # block's value or nil. The index records no return for Object#try,
      # and Nil#try returns `self` (nil) — neither carries the block's
      # value, so the call site derives it: non-nil receiver branches
      # yield the block/proc result, the nil branch stays nil.
      if node.name == "try" && !object_types.empty?
        non_nil_types = object_types.reject(&.==("Nil")).uniq
        # `nil.try { ... }` never runs the block: the value is always nil.
        return ["Nil"] if non_nil_types.empty?
        block_types = if (block = node.block)
                        infer_block_result_types(node, block, object_types)
                      elsif (block_arg = node.block_arg)
                        case block_arg
                        when Crystal::ProcLiteral
                          proc_literal_output_types(block_arg)
                        else
                          infer_types(block_arg)
                        end
                      else
                        [] of String
                      end
        # `try` is declared `: U?` — the block's value or nil even when
        # the receiver itself is non-nil.
        return (block_types + ["Nil"]).uniq unless block_types.empty?
      end

      # `File.open(..., &)`-style methods declare a bare `&` (no typed
      # block restriction) and the no-block overload's `: self` return
      # wins the index merge — but with a block they yield and return
      # the block's value (`shards_yaml = File.open(path) do |file| ... end`
      # is the opened file's parse, not the File itself). When the call
      # has a block, no overload carries a typed block restriction, and
      # the recorded return is the receiver itself, the block result is
      # the value.
      if (block = node.block) && node.name != "new"
        unless object_types.empty?
          methods = object_types.flat_map do |type_name|
            @query.methods_named(type_name, node.name, class_method: false) +
              @query.methods_named(type_name, node.name, class_method: true)
          end
          if methods.any? && methods.none?(&.block_restriction)
            # Only `open`-style methods (`File.open`, `IO.open`) declare
            # a bare `&` and return the block's value; other bare-&
            # methods with a `: self`-annotated return (`String.build`)
            # ignore the block's value and are structurally identical
            # in the index, so the name is the discriminator.
            if node.name == "open" && methods.any? { |method| method.return_type == "self" }
              block_types = infer_block_result_types(node, block, object_types)
              return block_types unless block_types.empty?
            end
          end
        end
      end

      # A class-method call on a type path (`Inference.for(...)`,
      # `Project.best_fit_for_file`): resolve the type against the
      # enclosing namespace and look up the class method's return type.
      if node.name != "new"
        if object = node.obj
          if type_name = type_expression_name(object)
            if resolved = @query.resolve_type_name(type_name, namespace: @current_type_name)
              type_info = @query.find_type_info(resolved)
              # Constants borrow their value's instance methods; only
              # real type paths resolve through the class-method view.
              unless type_info && type_info.kind == TypeKind::Constant
                methods = @query.methods_named(resolved, node.name, class_method: true)
                methods = select_call_overloads(methods, node, [resolved])
                apply_out_parameter_effects(node, methods)
                class_return_types = methods.flat_map do |method|
                  infer_method_call_return_types(method, node, [resolved])
                end.uniq
                return class_return_types unless class_return_types.empty?
              end
            end
          end
        end
      end

      if object = node.obj
        block_types = infer_block_call_types(node, object_types)
        return block_types unless block_types.empty?

        node_specific = infer_node_specific_call_types(node, object_types)
        return node_specific unless node_specific.empty?

        special_types = infer_special_call_types(node, object_types)
        return special_types unless special_types.empty?
      end

      return_types = [] of String

      if object = node.obj
        object_types.each do |type_name|
          # A constant receiver (`Project.best_fit_for_file`) resolves to a
          # class: look up class methods alongside instance methods.
          if type_name.ends_with?(".class")
            base_type = type_name.rchop(".class")
            methods = @query.methods_named(base_type, node.name, class_method: true)
            methods = select_call_overloads(methods, node, [base_type])
            methods.each do |method|
              return_types.concat(infer_method_call_return_types(method, node, [base_type]))
            end
            next
          end
          methods = @query.methods_named(type_name, node.name, class_method: false) +
                    @query.methods_named(type_name, node.name, class_method: true)
          if methods.empty?
            if missing_types = infer_method_missing_types(type_name, node)
              return missing_types unless missing_types.empty?
            end
          end
          methods = select_call_overloads(methods, node, [type_name])
          apply_out_parameter_effects(node, methods)
          methods.each do |method|
            return_types.concat(infer_method_call_return_types(method, node, [type_name]))
          end
        end
      else
        # A bare call resolves against the enclosing type first (self call),
        # then against top-level methods; `::name` bypasses the enclosing
        # type lookup.
        if type_name = @current_type_name
          unless node.global?
            methods = @query.methods_named(type_name, node.name, class_method: class_method_context?)
            methods = select_call_overloads(methods, node)
            methods.each do |method|
              return_types.concat(infer_method_call_return_types(method, node, [type_name]))
            end
          end
        end

        if return_types.empty?
          top_methods = @query.top_level_methods.select { |method| method.name == node.name && @query.visible_from_file?(method) }
          top_methods = select_call_overloads(top_methods, node)
          top_methods.each do |method|
            return_types.concat(infer_method_call_return_types(method, node, [] of String))
          end
        end

        # A same-file self-call whose def declares no return type
        # (`operator = preceding_period(...)` ending in a `find`): infer
        # the def body's last expression.
        if return_types.empty?
          if def_node = find_same_file_def(node.name)
            return_types.concat(same_file_def_last_expression_types(def_node))
          end
        end
      end

      # Compiler-semantic accessors (`ASTNode#type?`, base
      # `Type#parents`/`types?`/`remove_alias`) exist in the index without
      # a usable return (synthesized by the semantic pass, or base-class
      # dummies returning nil): apply the known compiler signature so
      # receivers of AST/type values keep their chains (`node_type.doc`,
      # `type.parents.try &.each`).
      if (return_types.empty? || return_types.all?(&.==("Nil"))) && node.obj
        if object_types.any? { |type_name| type_name.starts_with?("Crystal::") }
          if semantic_return = TypeUtils.semantic_accessor_return(node.name)
            return_types = [semantic_return]
          end
        end
      end

      # Unknown block-taking method (`@mutex.synchronize { ... }`): Crystal
      # yields return the block's value, so when the index records no
      # return type at all, fall back to the block's inferred result.
      if return_types.empty? && (block = node.block)
        return_types.concat(infer_block_result_types(node, block))
      end

      # `break value` inside a block returns `value` from the enclosing
      # method call, independent of the method's normal return type.
      if block = node.block
        breaks = [] of String
        collect_control_types(block.body, include_break: true, include_next: false, include_return: false, breaks: breaks)
        return_types.concat(breaks) unless breaks.empty?
        if node.obj.nil? && node.name == "loop" && return_types.empty?
          return_types.concat(breaks)
        end
      end

      return_types.uniq
    end

    # The def body's last expression's types, after processing the preceding
    # statements so locals (a `spans` accumulator) are typed. The callee's
    # locals must not leak into the caller's scope: the whole walk runs on a
    # saved state that is restored before returning.
    private def same_file_def_last_expression_types(def_node : Crystal::Def) : Array(String)
      body = def_node.body
      # `begin ... rescue ... ensure` bodies (compile's channel dance):
      # the value is the body's last expression.
      body = body.body if body.is_a?(Crystal::ExceptionHandler)
      saved_state = current_state
      begin
        if body.is_a?(Crystal::Expressions) && body.expressions.any?
          body.expressions[0...-1].each do |expression|
            process_node(expression, apply_cursor_bounds: false)
          end
          infer_expression_result_types(body.expressions.last)
        else
          infer_expression_result_types(body)
        end
      ensure
        restore_state(saved_state)
      end
    end

    # Finds the first same-file def matching `name` (any enclosing type):
    # used to infer the return of self-calls whose defs omit the return
    # type restriction.
    private def find_same_file_def(name : String) : Crystal::Def?
      return nil unless ast = @ast

      found = nil.as(Crystal::Def?)
      finder = uninitialized Proc(Crystal::ASTNode, Nil)
      finder = ->(node : Crystal::ASTNode) do
        case node
        when Crystal::Def
          # The last overload wins: `compile`'s first overload just
          # delegates to the second, whose body carries the value.
          found = node if node.name == name && !node.receiver
        when Crystal::Expressions
          node.expressions.each { |expression| finder.call(expression) }
        when Crystal::ClassDef, Crystal::ModuleDef
          finder.call(node.body)
        when Crystal::VisibilityModifier
          finder.call(node.exp)
        end
      end
      finder.call(ast)
      found
    end

    private def resolve_type_names(type_names : Array(String), namespace : String? = @current_type_name) : Array(String)
      type_names.map do |type_name|
        resolve_type_name_deep(type_name, namespace)
      end
    end

    # Resolves a type name against the enclosing type, descending into
    # generic arguments: `Array(MethodInfo)` with bare nested names
    # becomes `Array(Crystalline::Lightweight::MethodInfo)` so receiver
    # lookups hit the fully-qualified index entry.
    private def resolve_type_name_deep(type_name : String, namespace : String? = @current_type_name) : String
      unless @type_vars.empty?
        type_name = TypeUtils.substitute_generic_params(type_name, @type_vars)
      end
      if (parts = TypeUtils.generic_type_arguments(type_name, "Array", 1)) && (element = parts[0]?)
        resolved_element = resolve_type_name_deep(element, namespace)
        return "Array(#{resolved_element})" if resolved_element != element
      end
      if (parts = TypeUtils.generic_type_arguments(type_name, "Hash", 2)) && parts.size == 2
        resolved_key = resolve_type_name_deep(parts[0], namespace)
        resolved_value = resolve_type_name_deep(parts[1], namespace)
        if resolved_key != parts[0] || resolved_value != parts[1]
          return "Hash(#{resolved_key}, #{resolved_value})"
        end
      end

      @query.resolve_type_name(type_name, namespace: namespace) || type_name
    end

    private def type_expression_name(node : Crystal::ASTNode) : String?
      case node
      when Crystal::Path, Crystal::Generic
        @query.resolve_type_name(node.to_s, namespace: @current_type_name)
      else
        nil
      end
    end

    private def infer_block_call_types(node : Crystal::Call, object_types : Array(String)) : Array(String)
      block = node.block
      return [] of String unless block

      if node.name == "each_with_object"
        if arg_types = node.args.first?.try { |arg| infer_types(arg) }
          return arg_types unless arg_types.empty?
        end
      end

      breaks = [] of String
      collect_control_types(block.body, include_break: true, include_next: false, include_return: false, breaks: breaks)
      block_result_types = infer_block_result_types(node, block, object_types)
      if block_result_types.empty?
        method_returns = [] of String
        object_types.each do |type_name|
          @query.methods_named(type_name, node.name, class_method: false).each do |method|
            if return_type = method.return_type
              method_returns.concat(resolve_type_names(TypeUtils.expand_type_names(return_type), method.owner))
            end
          end
        end
        combined = (breaks + method_returns).uniq
        return combined unless combined.empty?
        return [] of String
      end

      contracts = object_types.flat_map { |type_name| @query.method_contracts_for(type_name, node.name) }.uniq
      contract_result_types = apply_block_result_contracts(contracts, block_result_types, object_types)
      (contract_result_types + breaks).uniq
    end

    private def apply_block_result_contracts(contracts : Array(MethodContract), block_result_types : Array(String), object_types : Array(String)) : Array(String)
      receiver_element_types = enumerable_element_types_for(object_types)
      result_types = [] of String

      contracts.each do |contract|
        next unless result_shape = contract.result_shape

        case result_shape
        when .array_of_block_result?
          result_types << "Array(#{join_union_types(block_result_types)})"
        when .array_of_compact_block_result?
          compact_types = block_result_types.reject(&.==("Nil")).uniq
          result_types << "Array(#{join_union_types(compact_types)})" unless compact_types.empty?
        when .array_of_flattened_block_result?
          flattened_types = block_result_types.flat_map do |type_name|
            TypeUtils.array_element_types(type_name) || [type_name]
          end.uniq
          result_types << "Array(#{join_union_types(flattened_types)})" unless flattened_types.empty?
        when .hash_of_block_result_to_receiver_element?
          next if receiver_element_types.empty?
          result_types << "Hash(#{join_union_types(block_result_types)}, #{join_union_types(receiver_element_types)})"
        when .hash_of_block_result_to_receiver_element_array?
          next if receiver_element_types.empty?
          result_types << "Hash(#{join_union_types(block_result_types)}, Array(#{join_union_types(receiver_element_types)}))"
        when .block_result_or_nil?
          result_types.concat((block_result_types + ["Nil"]).uniq)
        end
      end

      result_types.uniq
    end

    private def enumerable_element_types_for(object_types : Array(String)) : Array(String)
      object_types.flat_map do |type_name|
        TypeUtils.enumerable_element_types(type_name) || [] of String
      end.uniq
    end

    private def infer_block_result_types(node : Crystal::Call, block : Crystal::Block, object_types : Array(String)? = nil) : Array(String)
      saved_state = current_state
      begin
        seed_block_arg_types(node, block, object_types)
        tail_types = infer_expression_result_types(block.body)
        nexts = [] of String
        collect_control_types(block.body, include_break: false, include_next: true, include_return: false, nexts: nexts)
        (tail_types + nexts).uniq
      ensure
        restore_state(saved_state)
      end
    end

    private def infer_loop_result_types(cond : Crystal::ASTNode, body : Crystal::ASTNode, *, truthy_in_body : Bool) : Array(String)
      saved_state = current_state
      begin
        process_node(cond, apply_cursor_bounds: false)
        apply_condition_refinement(cond, truthy: truthy_in_body)
        breaks = [] of String
        collect_control_types(body, include_break: true, include_next: false, include_return: false, breaks: breaks)
        (breaks + ["Nil"]).uniq
      ensure
        restore_state(saved_state)
      end
    end

    # Collect value types of `break`/`next`/`return` statements in a body,
    # not descending into nested scopes that own their own exits.
    private def collect_control_types(node : Crystal::ASTNode, *, include_break : Bool, include_next : Bool, include_return : Bool,
                                      breaks : Array(String) = [] of String, nexts : Array(String) = [] of String, returns : Array(String) = [] of String,
                                      root : Bool = true)
      case node
      when Crystal::Break
        if include_break && (exp = node.exp)
          breaks.concat(infer_types(exp))
        end
      when Crystal::Next
        if include_next && (exp = node.exp)
          nexts.concat(infer_types(exp))
        end
      when Crystal::Return
        if include_return && (exp = node.exp)
          returns.concat(infer_types(exp))
        end
      when Crystal::Expressions
        node.expressions.each do |expression|
          collect_control_types(expression, include_break: include_break, include_next: include_next, include_return: include_return, breaks: breaks, nexts: nexts, returns: returns, root: false)
        end
      when Crystal::If, Crystal::Unless
        collect_control_types(node.then, include_break: include_break, include_next: include_next, include_return: include_return, breaks: breaks, nexts: nexts, returns: returns, root: false)
        node.else.try { |branch| collect_control_types(branch, include_break: include_break, include_next: include_next, include_return: include_return, breaks: breaks, nexts: nexts, returns: returns, root: false) }
      when Crystal::Case
        node.whens.each do |when_node|
          collect_control_types(when_node.body, include_break: include_break, include_next: include_next, include_return: include_return, breaks: breaks, nexts: nexts, returns: returns, root: false)
        end
        node.else.try { |branch| collect_control_types(branch, include_break: include_break, include_next: include_next, include_return: include_return, breaks: breaks, nexts: nexts, returns: returns, root: false) }
      when Crystal::While, Crystal::Until
        # A nested loop owns its breaks/nexts; returns still belong to the
        # enclosing method.
        collect_control_types(node.cond, include_break: false, include_next: false, include_return: include_return, breaks: breaks, nexts: nexts, returns: returns, root: false)
        collect_control_types(node.body, include_break: false, include_next: false, include_return: include_return, breaks: breaks, nexts: nexts, returns: returns, root: false)
      when Crystal::ExceptionHandler
        collect_control_types(node.body, include_break: include_break, include_next: include_next, include_return: include_return, breaks: breaks, nexts: nexts, returns: returns, root: false)
        node.rescues.try &.each do |rescue_clause|
          collect_control_types(rescue_clause.body, include_break: include_break, include_next: include_next, include_return: include_return, breaks: breaks, nexts: nexts, returns: returns, root: false)
        end
        node.else.try { |branch| collect_control_types(branch, include_break: include_break, include_next: include_next, include_return: include_return, breaks: breaks, nexts: nexts, returns: returns, root: false) }
      when Crystal::Call
        if obj = node.obj
          collect_control_types(obj, include_break: include_break, include_next: include_next, include_return: include_return, breaks: breaks, nexts: nexts, returns: returns, root: false)
        end
        node.args.each { |arg| collect_control_types(arg, include_break: include_break, include_next: include_next, include_return: include_return, breaks: breaks, nexts: nexts, returns: returns, root: false) }
        if block = node.block
          # A block owns break/next unless we are collecting for that block
          # itself (the caller passes root: false for nested calls).
          if root
            collect_control_types(block.body, include_break: include_break, include_next: include_next, include_return: include_return, breaks: breaks, nexts: nexts, returns: returns, root: false)
          else
            collect_control_types(block.body, include_break: false, include_next: false, include_return: include_return, breaks: breaks, nexts: nexts, returns: returns, root: false)
          end
        end
      when Crystal::Block
        collect_control_types(node.body, include_break: include_break, include_next: include_next, include_return: include_return, breaks: breaks, nexts: nexts, returns: returns, root: false)
      when Crystal::Def, Crystal::ProcLiteral
        # A separate method/proc owns its breaks, nexts and returns.
      end
    end

    private def infer_expression_result_types(node : Crystal::ASTNode) : Array(String)
      case node
      when Crystal::Assign
        # `x = expr` / `x ||= expr` evaluate to the assigned value.
        infer_types(node.value)
      when Crystal::OpAssign
        # `x ||= expr` parses as an OpAssign: same value semantics.
        infer_types(node.value)
      when Crystal::Expressions
        return [] of String if node.expressions.empty?

        node.expressions[0...-1].each do |expression|
          process_node(expression, apply_cursor_bounds: false)
        end
        infer_types(node.expressions.last)
      else
        infer_types(node)
      end
    end

    private def infer_select_result_types(node : Crystal::Select) : Array(String)
      base_state = current_state
      types = [] of String
      node.whens.each do |when_node|
        restore_state(base_state)
        when_node.conds.each { |cond| process_node(cond, apply_cursor_bounds: false) }
        types.concat(infer_expression_result_types(when_node.body))
      end
      if else_branch = node.else
        restore_state(base_state)
        types.concat(infer_expression_result_types(else_branch))
      end
      restore_state(base_state)
      types.uniq
    end

    private def infer_conditional_result_types(node : Crystal::If | Crystal::Unless) : Array(String)
      base_state = current_state
      then_truthy = node.is_a?(Crystal::If)
      types = [] of String

      restore_state(base_state)
      process_node(node.cond, apply_cursor_bounds: false)
      apply_condition_refinement(node.cond, truthy: then_truthy)
      unless definitely_exits?(node.then)
        types.concat(infer_expression_result_types(node.then))
      end
      then_state = current_state

      restore_state(base_state)
      process_node(node.cond, apply_cursor_bounds: false)
      apply_condition_refinement(node.cond, truthy: !then_truthy)
      if else_branch = node.else
        unless else_branch.is_a?(Crystal::Nop) || definitely_exits?(else_branch)
          types.concat(infer_expression_result_types(else_branch))
        else
          types << "Nil" unless definitely_exits?(node.then)
        end
      else
        types << "Nil" unless definitely_exits?(node.then)
      end
      else_state = current_state

      restore_state(base_state)
      if definitely_exits?(node.then) && !definitely_exits?(node.else)
        restore_state(else_state)
      elsif !definitely_exits?(node.then) && definitely_exits?(node.else)
        restore_state(then_state)
      end
      types.uniq
    end

    private def infer_case_result_types(node : Crystal::Case) : Array(String)
      base_state = current_state
      subject = node.cond
      process_node(subject, apply_cursor_bounds: false) if subject.is_a?(Crystal::Assign)
      base_state = current_state
      types = [] of String
      node.whens.each do |when_node|
        restore_state(base_state)
        apply_case_pattern_narrowing(subject.not_nil!, when_node) if subject
        types.concat(infer_expression_result_types(when_node.body))
      end
      if else_branch = node.else
        restore_state(base_state)
        types.concat(infer_expression_result_types(else_branch))
      end
      restore_state(base_state)
      types.uniq
    end

    private def stdlib_return_types(object_types : Array(String), method_name : String) : Array(String)
      if object_types.includes?("String")
        case method_name
        when "to_i", "to_i32", "size", "bytesize", "count", "index", "char_index_to_byte_index" then return ["Int32"]
        when "to_i64"                                                                           then return ["Int64"]
        when "to_i16"                                                                           then return ["Int16"]
        when "to_i8"                                                                            then return ["Int8"]
        when "to_u32"                                                                           then return ["UInt32"]
        when "to_u16"                                                                           then return ["UInt16"]
        when "to_u8"                                                                            then return ["UInt8"]
        when "to_u64"                                                                           then return ["UInt64"]
        when "to_f", "to_f64"                                                                   then return ["Float64"]
        when "to_f32"                                                                           then return ["Float32"]
        when "upcase", "downcase", "strip", "chomp", "to_s", "inspect"                          then return ["String"]
        when "empty?", "starts_with?", "ends_with?", "includes?"                                then return ["Bool"]
        end
      end
      if object_types.includes?("Int32") || object_types.any? { |t| NUMERIC_TYPES.includes?(t.split('(').first) }
        case method_name
        when "times", "upto", "downto"                          then return ["Nil"]
        when "to_s", "inspect"                                  then return ["String"]
        when "to_i", "to_i32", "abs"                            then return ["Int32"]
        when "to_f", "to_f64"                                   then return ["Float64"]
        when "even?", "odd?", "zero?", "positive?", "negative?" then return ["Bool"]
        end
      end
      if object_types.includes?("Array(String)")
        case method_name
        when "pop", "shift"                      then return ["String"]
        when "pop?", "shift?", "first?", "last?" then return ["String", "Nil"]
        when "first", "last"                     then return ["String"]
        end
      end
      [] of String
    end

    private def infer_special_call_types(node : Crystal::Call, object_types : Array(String)) : Array(String)
      if stdlib = stdlib_return_types(object_types, node.name)
        return stdlib unless stdlib.empty?
      end
      if node.obj.is_a?(Crystal::Call) && node.obj.as(Crystal::Call).name.in?("<", "<=", ">", ">=", "==", "!=") &&
         node.name.in?("<", "<=", ">", ">=", "==", "!=")
        return ["Bool"]
      end
      numeric_receivers = object_types.select { |type_name| NUMERIC_TYPES.includes?(type_name.split('(').first) }
      case node.name
      when "~", "+", "-"
        # Primitive numeric unary operators are compiler-generated and
        # carry no source def return in the prelude index.
        return object_types.uniq if node.args.empty? && !numeric_receivers.empty?
      when "!"
        return ["Bool"] if node.args.empty?
      when "nil?", "is_a?", "responds_to?"
        return ["Bool"]
      when "//", "<<", ">>"
        return numeric_receivers.uniq unless numeric_receivers.empty?
      when "not_nil!"
        # The receiver type may itself be a union string (`Location | ::Nil`):
        # split it so the nil branch is actually removed.
        return object_types.flat_map { |t| TypeUtils.expand_type_names(t) }
          .reject { |t| t == "Nil" || t == "::Nil" }.uniq
      when "tap", "each", "each_with_index"
        return object_types.uniq
      when "reverse_each"
        # `arr.reverse_each.find { ... }` chains on the enumerator; the
        # indexed overload is the block form (`: Nil`).
        return object_types.uniq if node.block.nil?
      when "[]"
        # `arr[1..]` slices (returns the array), `arr[1]` indexes (element).
        return object_types.uniq if node.args.first?.is_a?(Crystal::RangeLiteral)
      when "each_with_object"
        return node.args.first?.try { |arg| infer_types(arg) } || [] of String
      when "select", "reject"
        return object_types.uniq
      when "flatten"
        # `Array(T)#flatten` is compiler-inferred (no indexed return):
        # the chain still flows through the array; a tuple flattens into
        # an array of its elements' union.
        return object_types.flat_map do |type_name|
          if TypeUtils.array_element_types(type_name)
            [type_name]
          elsif tuple_types = TypeUtils.tuple_element_types(type_name)
            ["Array(#{tuple_types.join(" | ")})"]
          else
            [] of String
          end
        end.uniq
      end

      return_types = [] of String
      object_types.each do |type_name|
        return_types.concat(container_call_types(type_name, node.name))
      end
      return_types.uniq
    end

    # Call results that depend on the argument nodes, not just the receiver
    # types: named-tuple/tuple indexing, regex captures and `.class`.
    private def infer_node_specific_call_types(node : Crystal::Call, object_types : Array(String)) : Array(String)
      case node.name
      when "class"
        return object_types.reject(&.ends_with?(".class")).map { |type_name| "#{type_name}.class" }.uniq
      when "call"
        proc_returns = object_types.compact_map do |type_name|
          parts = TypeUtils.generic_type_arguments(type_name, "Proc", nil)
          parts.try(&.last?)
        end
        return proc_returns.uniq unless proc_returns.empty?
      when "[]", "[]?"
        index = node.args.first?
        return [] of String unless index

        key = case index
              when Crystal::SymbolLiteral then index.value
              when Crystal::StringLiteral then index.value
              when Crystal::NumberLiteral then index.value
              else                             nil
              end
        return [] of String unless key

        result = [] of String
        object_types.each do |type_name|
          if node.name == "[]?" && type_name == "Regex::MatchData"
            result << "String | Nil"
          elsif type_name == "Regex::MatchData" && node.name == "[]"
            result << "String"
          elsif named_tuple_type?(type_name)
            if field_types = TypeUtils.named_tuple_value_types(type_name, key)
              result.concat(node.name == "[]?" ? (field_types + ["Nil"]).uniq : field_types)
            end
          elsif tuple_types = TypeUtils.tuple_element_types(type_name)
            if index.is_a?(Crystal::NumberLiteral)
              if position = index.value.to_i?
                selected = tuple_types[position]? || [] of String
                result.concat(node.name == "[]?" ? (selected + ["Nil"]).uniq : selected)
              end
            end
          end
        end
        return result.uniq
      when "value"
        if object_types.any?(&.starts_with?("Pointer("))
          return object_types.flat_map { |type_name| TypeUtils.pointer_element_types(type_name) || [] of String }.uniq
        end
      end

      [] of String
    end

    private def named_tuple_type?(type_name : String) : Bool
      TypeUtils.named_tuple_type?(type_name)
    end

    private def constant_value_types_for_path(raw_name : String) : Array(String)
      if raw_name == "::ARGV" || raw_name == "ARGV"
        # The stdlib prelude may not materialize ARGV as a constant in the
        # lightweight index; its runtime type is known.
        return ["Array(String)"]
      end

      names = raw_name.split("::").reject(&.empty?)
      return [] of String if names.empty?

      candidates = [] of String
      if raw_name.starts_with?("::")
        candidates << names.join("::")
      else
        if ns = @current_type_name
          ns_parts = ns.split("::")
          while ns_parts.any?
            candidates << (ns_parts + names).join("::")
            ns_parts.pop
          end
        end
        candidates << names.join("::")
        # A bare uppercase constant may be a type defined in the index.
        candidates << raw_name unless raw_name.starts_with?("::")
      end

      candidates.uniq.each do |candidate|
        if type_info = @query.find_type(candidate)
          next unless type_info.kind == TypeKind::Constant
          value_types = type_info.parent_types.flat_map { |parent|
            resolve_type_names(TypeUtils.expand_type_names(parent))
          }.uniq
          return value_types unless value_types.empty?
        end
      end

      [] of String
    end

    private def infer_array_literal_types(node : Crystal::ArrayLiteral) : Array(String)
      container_name = node.name.try(&.to_s)
      if of_type = node.of
        declared = resolve_type_names(of_type.to_s)
        unless declared.empty?
          element = join_union_types(declared)
          return [container_name == "Set" ? "Set(#{element})" : "Array(#{element})"]
        end
      end

      if node.elements.empty?
        return [container_name == "Set" ? "Set" : "Array"]
      end

      element_types = node.elements.flat_map { |element| infer_types(element) }.uniq
      return [container_name == "Set" ? "Set" : "Array"] if element_types.empty?

      element = join_union_types(element_types)
      [container_name == "Set" ? "Set(#{element})" : "Array(#{element})"]
    end

    private def infer_hash_literal_types(node : Crystal::HashLiteral) : Array(String)
      key_types = node.entries.flat_map { |entry| infer_types(entry.key) }.uniq
      value_types = node.entries.flat_map { |entry| infer_types(entry.value) }.uniq
      if key_types.empty? || value_types.empty?
        # `{} of String => Array(String)` declares the shape on an empty
        # literal: use it so indexed lookups keep the element types.
        if of = node.of
          return ["Hash(#{of.key}, #{of.value})"]
        end
        return ["Hash"]
      end

      ["Hash(#{join_union_types(key_types)}, #{join_union_types(value_types)})"]
    end

    private def infer_named_tuple_literal_types(node : Crystal::NamedTupleLiteral) : Array(String)
      parts = node.entries.map do |entry|
        value_types = infer_types(entry.value)
        next unless value_types.present?
        "#{entry.key}: #{join_union_types(value_types)}"
      end.compact
      return ["NamedTuple"] if parts.empty?

      ["NamedTuple(#{parts.join(", ")})"]
    end

    private def container_call_types(type_name : String, method_name : String) : Array(String)
      if element_types = TypeUtils.array_element_types(type_name)
        case method_name
        when "first", "last", "[]", "find!", "reduce"
          return element_types
        when "first?", "last?", "[]?", "find", "dig"
          return (element_types + ["Nil"]).uniq
        when "select", "reject", "each", "each_with_index"
          return [type_name]
        end
      end

      if value_types = TypeUtils.hash_value_types(type_name)
        case method_name
        when "[]", "fetch"
          return value_types
        when "[]?", "dig"
          return (value_types + ["Nil"]).uniq
        when "select", "reject", "each"
          return [type_name]
        end
      end

      if method_name == "dig"
        if tuple_types = TypeUtils.tuple_element_types(type_name)
          return (tuple_types.flatten + ["Nil"]).uniq
        end

        if value_types = TypeUtils.named_tuple_all_value_types(type_name)
          return (value_types + ["Nil"]).uniq
        end
      end

      if tuple_types = TypeUtils.tuple_element_types(type_name)
        case method_name
        when "first"
          return tuple_types.first? || [] of String
        when "last"
          return tuple_types.last? || [] of String
        when "[]"
          # `Tuple#[]`/`[]?` have no indexed return (compiler-inferred):
          # approximate with the union of all elements (+ Nil).
          return tuple_types.flatten.uniq
        when "[]?"
          return (tuple_types.flatten.uniq + ["Nil"]).uniq
        when "first?"
          return ((tuple_types.first? || [] of String) + ["Nil"]).uniq
        when "last?"
          return ((tuple_types.last? || [] of String) + ["Nil"]).uniq
        end
      end

      if tuple_types = TypeUtils.tuple_element_types(type_name)
        if method_name == "sum"
          element_types = tuple_types.flatten.uniq
          return element_types unless element_types.empty?
        end
      end

      if element_types = TypeUtils.slice_element_types(type_name)
        case method_name
        when "[]", "first", "last"
          return element_types
        when "[]?", "first?", "last?"
          return (element_types + ["Nil"]).uniq
        end
      end

      if element_types = TypeUtils.set_element_types(type_name)
        case method_name
        when "first", "first?", "[]"
          return method_name == "first" ? element_types : (element_types + ["Nil"]).uniq
        end
      end

      if value_types = TypeUtils.named_tuple_value_types(type_name, method_name)
        return value_types
      end

      [] of String
    end

    private def join_union_types(type_names : Array(String)) : String
      type_names.uniq.join(" | ")
    end

    private def number_kind_name(kind : Crystal::NumberKind) : String
      case kind
      when .i8?   then "Int8"
      when .i16?  then "Int16"
      when .i32?  then "Int32"
      when .i64?  then "Int64"
      when .i128? then "Int128"
      when .u8?   then "UInt8"
      when .u16?  then "UInt16"
      when .u32?  then "UInt32"
      when .u64?  then "UInt64"
      when .u128? then "UInt128"
      when .f32?  then "Float32"
      when .f64?  then "Float64"
      else             "Int32"
      end
    end

    private def locate_context(node : Crystal::ASTNode) : Bool
      found = false
      walker = uninitialized Proc(Crystal::ASTNode, String?, Crystal::ASTNode?, Nil)
      walker = ->(current : Crystal::ASTNode, type_name : String?, type_body : Crystal::ASTNode?) do
        case current
        when Crystal::ClassDef
          qualified_name = qualify_type_name(current.name.to_s, type_name)
          if contains_cursor?(current.body) || starts_before_or_at_cursor?(current.body)
            # The cursor may sit directly in the type body (not inside a
            # def): remember the enclosing type so ivars still resolve.
            # Only when the cursor is truly inside the body: top-level code
            # after the type must stay in the top-level context.
            if contains_cursor?(current.body)
              @current_type_name = qualified_name
              @current_type_body = current.body
            end
            walker.call(current.body, qualified_name, current.body)
          end
        when Crystal::ModuleDef
          qualified_name = qualify_type_name(current.name.to_s, type_name)
          if contains_cursor?(current.body) || starts_before_or_at_cursor?(current.body)
            if contains_cursor?(current.body)
              @current_type_name = qualified_name
              @current_type_body = current.body
            end
            walker.call(current.body, qualified_name, current.body)
          end
        when Crystal::EnumDef
          qualified_name = qualify_type_name(current.name.to_s, type_name)
          current.members.each do |member|
            walker.call(member, qualified_name, type_body) if contains_cursor?(member) || starts_before_or_at_cursor?(member)
          end
        when Crystal::Expressions
          current.expressions.each do |expression|
            walker.call(expression, type_name, type_body) if contains_cursor?(expression) || starts_before_or_at_cursor?(expression)
          end
        when Crystal::Def
          if contains_cursor?(current)
            @current_def = current
            @current_type_name = type_name
            @class_method_context = !current.receiver.nil?
            @current_type_body = type_body
            found = true
          end
        when Crystal::VisibilityModifier
          # `private def` / `protected def` wrap the def in a VisibilityModifier.
          walker.call(current.exp, type_name, type_body) if contains_cursor?(current.exp) || starts_before_or_at_cursor?(current.exp)
        when Crystal::If
          walker.call(current.then, type_name, type_body) if contains_cursor?(current.then) || starts_before_or_at_cursor?(current.then)
          walker.call(current.else, type_name, type_body) if contains_cursor?(current.else) || starts_before_or_at_cursor?(current.else)
        when Crystal::Unless
          walker.call(current.then, type_name, type_body) if contains_cursor?(current.then) || starts_before_or_at_cursor?(current.then)
          walker.call(current.else, type_name, type_body) if contains_cursor?(current.else) || starts_before_or_at_cursor?(current.else)
        when Crystal::MacroIf
          # `{% if %}` / `{% elsif %}` / `{% else %}` branches hold raw
          # macro text with real code (defs, class vars) that only exists
          # behind a compile-time flag: reparse each branch and descend so
          # the cursor still locates its enclosing def.
          walk_macro_if_branch(current.then, type_name, type_body, walker)
          walk_macro_if_branch(current.else, type_name, type_body, walker)
        end
      end

      walker.call(node, nil, nil)
      found
    end

    # Walks one macro branch during locate_context. An `{% elsif %}` chain
    # nests as a MacroIf in the else slot: recurse directly on it. A plain
    # branch is raw macro text whose reparse restarts at 1:1, so the cursor
    # is translated into the branch text's coordinates first (the branch
    # node's own location still points at the original file).
    private def walk_macro_if_branch(branch : Crystal::ASTNode?, type_name : String?, type_body : Crystal::ASTNode?, walker : Proc(Crystal::ASTNode, String?, Crystal::ASTNode?, Nil))
      return unless branch
      if branch.is_a?(Crystal::MacroIf)
        walker.call(branch, type_name, type_body)
        return
      end
      return unless contains_cursor?(branch) || starts_before_or_at_cursor?(branch)
      text = macro_branch_text(branch)
      return unless text
      saved_line = @line
      saved_column = @column
      begin
        if location = branch.location
          if @line == location.line_number
            @column = @column - location.column_number + 1
          end
          @line = @line - location.line_number + 1
        end
        walker.call(Crystal::Parser.new(text).parse, type_name, type_body)
      rescue Crystal::SyntaxException
        # A branch may not parse on its own (spliced interpolation): skip.
      ensure
        @line = saved_line
        @column = saved_column
      end
    end

    # The raw code text of a macro branch (its body parses as MacroLiteral
    # nodes, with MacroExpressions for `{{ ... }}` interpolations): the
    # concatenation mirrors the indexer's index_macro_branch so a def or
    # class var spanning several literals reparses as one unit.
    private def macro_branch_text(branch : Crystal::ASTNode) : String?
      text = String.build do |io|
        case branch
        when Crystal::Expressions
          branch.expressions.each do |expression|
            case expression
            when Crystal::MacroLiteral    then io << expression.value
            when Crystal::MacroExpression then io << expression.to_s
            end
          end
        when Crystal::MacroLiteral
          io << branch.value
        when Crystal::MacroExpression
          io << branch.to_s
        end
      end
      text.strip.empty? ? nil : text
    end

    # Processes a loop body. The body may not have run at all, so after the
    # loop the types are the union of the pre-loop state and the assignments
    # made inside the body (mirroring branch merging).
    private def process_loop(cond : Crystal::ASTNode, body : Crystal::ASTNode, *, truthy_in_body : Bool, apply_cursor_bounds : Bool)
      if apply_cursor_bounds && contains_cursor?(body)
        base_state = current_state
        process_node(cond, apply_cursor_bounds: false)
        apply_condition_refinement(cond, truthy: truthy_in_body)
        process_node(body, apply_cursor_bounds: true)
        return
      end

      base_state = current_state

      process_node(cond, apply_cursor_bounds: false)
      base_with_cond = current_state
      apply_condition_refinement(cond, truthy: truthy_in_body)
      process_node(body, apply_cursor_bounds: apply_cursor_bounds)
      body_state = current_state

      restore_state(base_state)
      @local_types = merge_branch_types(base_state[0], base_with_cond[0], body_state[0])
      @instance_var_types = merge_branch_types(base_state[1], base_with_cond[1], body_state[1])
      @class_var_types = merge_branch_types(base_state[2], base_with_cond[2], body_state[2])
      # On loop exit the condition has the opposite truthiness.
      process_node(cond, apply_cursor_bounds: false)
      apply_condition_refinement(cond, truthy: !truthy_in_body)
    end

    private def process_macro_if(node : Crystal::MacroIf, *, apply_cursor_bounds : Bool)
      process_macro_branch(node.then, apply_cursor_bounds: apply_cursor_bounds)
      process_macro_branch(node.else, apply_cursor_bounds: apply_cursor_bounds)
    end

    # Walks one macro branch's reparsed code. An `{% elsif %}` chain nests
    # as a MacroIf in the else slot: recurse directly on it. The reparse
    # restarts at 1:1 while the cursor is in file coordinates, so it is
    # translated into the branch text's coordinates per branch (the branch
    # node's own location still points at the original file).
    private def process_macro_branch(branch : Crystal::ASTNode?, *, apply_cursor_bounds : Bool)
      return unless branch
      if branch.is_a?(Crystal::MacroIf)
        process_macro_if(branch, apply_cursor_bounds: apply_cursor_bounds)
        return
      end
      text = macro_branch_text(branch)
      return unless text
      saved_line = @line
      saved_column = @column
      begin
        if location = branch.location
          if @line == location.line_number
            @column = @column - location.column_number + 1
          end
          @line = @line - location.line_number + 1
        end
        process_node(Crystal::Parser.new(text).parse, apply_cursor_bounds: apply_cursor_bounds)
      rescue Crystal::SyntaxException
        # A branch may not parse on its own (spliced interpolation): skip.
      ensure
        @line = saved_line
        @column = saved_column
      end
    end

    private def process_exception_handler(node : Crystal::ExceptionHandler, *, apply_cursor_bounds : Bool)
      base_state = current_state
      if !apply_cursor_bounds || contains_cursor?(node.body) || starts_before_or_at_cursor?(node.body)
        process_node(node.body, apply_cursor_bounds: apply_cursor_bounds)
        return if apply_cursor_bounds && contains_cursor?(node.body)
      end
      body_state = current_state

      # Locals assigned only inside the guarded body may not have been
      # assigned if an exception fired: widen them to include Nil (and any
      # pre-existing type) in rescue/ensure branches.
      narrowed_body_state = widen_locals_for_exception(base_state, body_state)

      node.rescues.try &.each do |rescue_clause|
        next unless !apply_cursor_bounds || contains_cursor?(rescue_clause.body)

        restore_state(narrowed_body_state)
        saved_local_types = @local_types.dup
        begin
          seed_rescue_types(rescue_clause)
          process_node(rescue_clause.body, apply_cursor_bounds: apply_cursor_bounds)
        ensure
          @local_types = saved_local_types.merge(@local_types) { |_, old_value, new_value| (old_value + new_value).uniq }
        end
        restore_state(body_state) unless apply_cursor_bounds
        return if apply_cursor_bounds
      end

      if rescue_else = node.else
        if !apply_cursor_bounds || contains_cursor?(rescue_else)
          restore_state(body_state)
          process_node(rescue_else, apply_cursor_bounds: apply_cursor_bounds)
          restore_state(body_state) unless apply_cursor_bounds
          return if apply_cursor_bounds
        end
      end

      if ensure_clause = node.ensure
        if !apply_cursor_bounds || contains_cursor?(ensure_clause)
          restore_state(narrowed_body_state)
          process_node(ensure_clause, apply_cursor_bounds: apply_cursor_bounds)
          restore_state(body_state) unless apply_cursor_bounds
          return if apply_cursor_bounds && contains_cursor?(ensure_clause)
        end
      end

      restore_state(body_state)
    end

    private def widen_locals_for_exception(base_state, body_state)
      widened_local = body_state[0].dup
      body_state[0].each do |name, types|
        base_types = base_state[0][name]?
        combined = (base_types ? base_types + types : types).uniq
        combined = (combined + ["Nil"]).uniq unless base_types && base_types == types
        widened_local[name] = combined
      end
      base_state[0].each do |name, types|
        widened_local[name] ||= types
      end
      {widened_local, body_state[1].dup, body_state[2].dup}
    end

    private def seed_rescue_types(rescue_clause : Crystal::Rescue)
      return unless name = rescue_clause.name

      type_names = if types = rescue_clause.types
                     types.flat_map { |type| resolve_type_names(type.to_s) }.uniq
                   else
                     [@query.resolve_type_name("Exception", namespace: @current_type_name) || "Exception"]
                   end
      @local_types[name] = type_names unless type_names.empty?
    end

    private def process_if(node : Crystal::If, *, apply_cursor_bounds : Bool)
      if apply_cursor_bounds
        if contains_cursor?(node.then)
          process_node(node.cond, apply_cursor_bounds: false)
          apply_condition_refinement(node.cond, truthy: true)
          process_node(node.then, apply_cursor_bounds: true)
          return
        elsif contains_cursor?(node.else)
          process_node(node.cond, apply_cursor_bounds: false)
          apply_condition_refinement(node.cond, truthy: false)
          process_node(node.else, apply_cursor_bounds: true)
          return
        end
      end

      process_conditional(node.cond, node.then, node.else, then_truthy: true, else_truthy: false, apply_cursor_bounds: apply_cursor_bounds)
    end

    private def process_unless(node : Crystal::Unless, *, apply_cursor_bounds : Bool)
      if apply_cursor_bounds
        if contains_cursor?(node.then)
          process_node(node.cond, apply_cursor_bounds: false)
          apply_condition_refinement(node.cond, truthy: false)
          process_node(node.then, apply_cursor_bounds: true)
          return
        elsif contains_cursor?(node.else)
          process_node(node.cond, apply_cursor_bounds: false)
          apply_condition_refinement(node.cond, truthy: true)
          process_node(node.else, apply_cursor_bounds: true)
          return
        end
      end

      process_conditional(node.cond, node.then, node.else, then_truthy: false, else_truthy: true, apply_cursor_bounds: apply_cursor_bounds)
    end

    private def process_conditional(cond : Crystal::ASTNode, then_branch : Crystal::ASTNode, else_branch : Crystal::ASTNode, *, then_truthy : Bool, else_truthy : Bool, apply_cursor_bounds : Bool)
      base_state = current_state

      restore_state(base_state)
      process_node(cond, apply_cursor_bounds: false)
      apply_condition_refinement(cond, truthy: then_truthy)
      process_node(then_branch, apply_cursor_bounds: apply_cursor_bounds)
      then_state = current_state

      restore_state(base_state)
      process_node(cond, apply_cursor_bounds: false)
      apply_condition_refinement(cond, truthy: else_truthy)
      process_node(else_branch, apply_cursor_bounds: apply_cursor_bounds)
      else_state = current_state

      then_exits = definitely_exits?(then_branch)
      else_exits = definitely_exits?(else_branch)

      if then_exits && !else_exits
        restore_state(else_state)
      elsif else_exits && !then_exits
        restore_state(then_state)
      elsif then_exits && else_exits
        restore_state(base_state)
      else
        restore_state(base_state)
        @local_types = merge_branch_types(base_state[0], then_state[0], else_state[0], add_nil_for_missing: true)
        @instance_var_types = merge_branch_types(base_state[1], then_state[1], else_state[1])
        @class_var_types = merge_branch_types(base_state[2], then_state[2], else_state[2])
      end
    end

    # Whether a statement always transfers control elsewhere (return,
    # break, next, raise, or a call typed NoReturn). Used to keep the
    # fallthrough branch's narrowed state after a guard clause.
    private def definitely_exits?(node : Crystal::ASTNode) : Bool
      guard = (@definitely_exits_guard ||= Set(UInt64).new)
      key = node.object_id
      return false if guard.includes?(key)
      guard << key
      begin
        definitely_exits_inner?(node)
      ensure
        guard.delete(key)
      end
    end

    private def definitely_exits_inner?(node : Crystal::ASTNode) : Bool
      case node
      when Crystal::Return, Crystal::Break, Crystal::Next
        true
      when Crystal::Expressions
        node.expressions.any? { |expression| definitely_exits?(expression) }
      when Crystal::If, Crystal::Unless
        else_branch = node.else
        else_branch ? definitely_exits?(node.then) && definitely_exits?(else_branch) : false
      when Crystal::Case
        else_branch = node.else
        return false unless else_branch
        node.whens.all? { |when_node| definitely_exits?(when_node.body) } && definitely_exits?(else_branch)
      when Crystal::Call
        node.obj.nil? && node.name.in?("raise", "fail")
      else
        false
      end
    end

    # A subject-based `case expr when TypeA, TypeB` narrows the subject
    # to the when-types inside each branch (`case node when Crystal::Def`
    # types `node` as `Crystal::Def` in the branch body), mirroring the
    # if/unless branch merge for the remaining locals.
    private def process_case(node : Crystal::Case, *, apply_cursor_bounds : Bool)
      subject = node.cond
      # `case target = node.target` executes the subject assignment once
      # before any branch: record it so the when-branch narrowing has
      # base types to intersect (and the merged state keeps the local).
      process_node(subject, apply_cursor_bounds: false) if subject.is_a?(Crystal::Assign)
      base_state = current_state

      # When the cursor sits inside one branch, keep that branch's
      # narrowed state (like process_if does for the taken branch):
      # the merge below is only for statements after the case.
      if apply_cursor_bounds
        node.whens.each do |when_node|
          if contains_cursor?(when_node.body)
            restore_state(base_state)
            if subject
              apply_case_pattern_narrowing(subject, when_node)
            end
            process_node(when_node.body, apply_cursor_bounds: true)
            return
          end
        end
        if else_branch = node.else
          if contains_cursor?(else_branch)
            restore_state(base_state)
            process_node(else_branch, apply_cursor_bounds: true)
            return
          end
        end
      end

      branch_states = [] of typeof(current_state)
      node.whens.each do |when_node|
        restore_state(base_state)
        if subject
          apply_case_pattern_narrowing(subject, when_node)
        end
        process_node(when_node.body, apply_cursor_bounds: apply_cursor_bounds)
        branch_states << current_state
      end

      if else_branch = node.else
        restore_state(base_state)
        # The else branch matches none of the when-types: the complement
        # is not expressible from the index, so the subject keeps its
        # pre-case types.
        process_node(else_branch, apply_cursor_bounds: apply_cursor_bounds)
        branch_states << current_state
      end

      restore_state(base_state)
      merged_local = base_state[0]
      merged_ivar = base_state[1]
      merged_cvar = base_state[2]
      branch_states.each do |branch_state|
        merged_local = merge_branch_types(base_state[0], merged_local, branch_state[0])
        merged_ivar = merge_branch_types(base_state[1], merged_ivar, branch_state[1])
        merged_cvar = merge_branch_types(base_state[2], merged_cvar, branch_state[2])
      end
      @local_types = merged_local
      @instance_var_types = merged_ivar
      @class_var_types = merged_cvar
    end

    # Narrow locals covered by a `case` pattern: plain type patterns
    # (`when String`) and tuple patterns (`when {String, String}`).
    private def apply_case_pattern_narrowing(subject : Crystal::ASTNode, when_node : Crystal::When)
      subject = subject.target if subject.is_a?(Crystal::Assign)
      when_node.conds.each do |cond|
        if subject.is_a?(Crystal::TupleLiteral) && cond.is_a?(Crystal::TupleLiteral)
          subject.elements.each_with_index do |element, index|
            pattern = cond.elements[index]?
            next unless pattern
            if pattern.is_a?(Crystal::Path) || pattern.is_a?(Crystal::Generic)
              narrow_var_by_type_pattern(element, pattern.to_s)
            end
          end
        elsif cond.is_a?(Crystal::Path) || cond.is_a?(Crystal::Generic)
          narrow_var_by_type_pattern(subject, cond.to_s)
        end
      end
    end

    private def narrow_var_by_type_pattern(subject : Crystal::ASTNode, type_text : String)
      subject = subject.target if subject.is_a?(Crystal::Assign)
      current = reference_types(subject)
      return unless current

      when_types = resolve_type_names(type_text)
      return if when_types.empty?

      intersection = current.flat_map { |t| TypeUtils.expand_type_names(t) } & when_types
      narrowed = intersection.empty? ? when_types : intersection
      set_reference_types(subject, narrowed)
    end

    private def current_state
      {@local_types.dup, @instance_var_types.dup, @class_var_types.dup}
    end

    private def restore_state(state)
      @local_types = state[0].dup
      @instance_var_types = state[1].dup
      @class_var_types = state[2].dup
    end

    private def apply_condition_refinement(node : Crystal::ASTNode, *, truthy : Bool)
      case node
      when Crystal::Expressions
        if expression = node.expressions.first?
          apply_condition_refinement(expression, truthy: truthy)
        end
      when Crystal::Not
        apply_condition_refinement(node.exp, truthy: !truthy)
      when Crystal::And
        if truthy
          apply_condition_refinement(node.left, truthy: true)
          apply_condition_refinement(node.right, truthy: true)
        else
          # !(A && B) is !A or (A && !B): merge both possible states so
          # the fallthrough branch keeps the union of valid refinements.
          original = current_state
          restore_state(original)
          apply_condition_refinement(node.left, truthy: false)
          left_state = current_state

          restore_state(original)
          apply_condition_refinement(node.left, truthy: true)
          apply_condition_refinement(node.right, truthy: false)
          right_state = current_state

          merge_refinement_states(original, left_state, right_state)
        end
      when Crystal::Or
        if truthy
          # A || B is A or (!A && B): merge the two successful states.
          original = current_state
          restore_state(original)
          apply_condition_refinement(node.left, truthy: true)
          left_state = current_state

          restore_state(original)
          apply_condition_refinement(node.left, truthy: false)
          apply_condition_refinement(node.right, truthy: true)
          right_state = current_state

          merge_refinement_states(original, left_state, right_state)
        else
          apply_condition_refinement(node.left, truthy: false)
          apply_condition_refinement(node.right, truthy: false)
        end
      when Crystal::IsA
        refine_is_a(node, truthy: truthy)
      when Crystal::RespondsTo
        refine_responds_to(node.obj, node.name, truthy: truthy)
      when Crystal::Call
        if node.name == "nil?" && node.args.empty?
          refine_nil_check(node.obj, truthy: truthy)
        elsif node.name == "responds_to?" && node.args.size == 1
          if method_name = condition_symbol_name(node.args.first)
            refine_responds_to(node.obj, method_name, truthy: truthy)
          end
        end
      when Crystal::Assign
        refine_condition_assignment(node, truthy: truthy)
      when Crystal::Var, Crystal::InstanceVar, Crystal::ClassVar
        refine_truthiness(node, truthy: truthy)
      end
    end

    private def merge_refinement_states(original, left_state, right_state)
      restore_state(original)
      @local_types = merge_branch_types(original[0], left_state[0], right_state[0])
      @instance_var_types = merge_branch_types(original[1], left_state[1], right_state[1])
      @class_var_types = merge_branch_types(original[2], left_state[2], right_state[2])
    end

    private def condition_symbol_name(node : Crystal::ASTNode) : String?
      case node
      when Crystal::SymbolLiteral then node.value
      when Crystal::StringLiteral then node.value
      end
    end

    private def refine_responds_to(node : Crystal::ASTNode?, method_name : String, *, truthy : Bool)
      return unless node
      current = reference_types(node)
      return unless current

      expanded = current.flat_map { |type_name| TypeUtils.expand_type_names(type_name) }.uniq
      supporting = expanded.select do |type_name|
        resolved = @query.resolve_type_name(type_name, namespace: @current_type_name) || type_name
        !@query.methods_named(resolved, method_name, class_method: false).empty? ||
          !@query.methods_named(resolved, method_name, class_method: true).empty?
      end
      refined = truthy ? supporting : (expanded - supporting)
      set_reference_types(node, refined) unless refined.empty?
    end

    private def refine_condition_assignment(node : Crystal::Assign, *, truthy : Bool)
      type_names = infer_types(node.value)
      return if type_names.empty?

      refined_types = if truthy
                        type_names.reject(&.==("Nil"))
                      elsif type_names.includes?("Nil")
                        ["Nil"]
                      else
                        type_names
                      end
      return if refined_types.empty?

      set_reference_types(node.target, refined_types.map { |type_name|
        @query.resolve_type_name(type_name, namespace: @current_type_name) || type_name
      }.uniq)
    end

    private def refine_is_a(node : Crystal::IsA, *, truthy : Bool)
      target_type_names = TypeUtils.expand_type_names(node.const.to_s).map { |name|
        @query.resolve_type_name(name, namespace: @current_type_name) || name
      }.uniq
      return if target_type_names.empty?

      if truthy
        set_reference_types(node.obj, target_type_names)
      else
        remove_reference_types(node.obj, target_type_names)
      end
    end

    private def refine_nil_check(node : Crystal::ASTNode?, *, truthy : Bool)
      return unless node

      if truthy
        set_reference_types(node, ["Nil"])
      else
        remove_reference_types(node, ["Nil"])
      end
    end

    private def refine_truthiness(node : Crystal::ASTNode, *, truthy : Bool)
      if truthy
        remove_reference_types(node, ["Nil"])
      else
        set_reference_types(node, ["Nil"])
      end
    end

    private def reference_types(node : Crystal::ASTNode) : Array(String)?
      result = case node
               when Crystal::Expressions
                 node.expressions.first?.try { |expression| reference_types(expression) }
               when Crystal::Assign
                 reference_types(node.target)
               when Crystal::Var
                 node.name == "self" ? self_types[0] : @local_types[node.name]?
               when Crystal::InstanceVar
                 @instance_var_types[node.name]?
               when Crystal::ClassVar
                 @class_var_types[node.name]?
               when Crystal::Self
                 self_types[0]
               else
                 nil
               end
      result.try(&.flat_map { |type_name| TypeUtils.expand_type_names(type_name) }.uniq)
    end

    private def set_reference_types(node : Crystal::ASTNode, type_names : Array(String))
      normalized = type_names.uniq
      return if normalized.empty?

      case node
      when Crystal::Expressions
        if expression = node.expressions.first?
          set_reference_types(expression, normalized)
        end
      when Crystal::Assign
        set_reference_types(node.target, normalized)
      when Crystal::Var
        @local_types[node.name] = normalized unless node.name == "self"
      when Crystal::InstanceVar
        @instance_var_types[node.name] = normalized
      when Crystal::ClassVar
        @class_var_types[node.name] = normalized
      end
    end

    private def remove_reference_types(node : Crystal::ASTNode, excluded_type_names : Array(String))
      current_types = reference_types(node)
      return unless current_types

      remaining_types = current_types.reject { |type_name| excluded_type_names.includes?(type_name) }
      return if remaining_types == current_types

      if remaining_types.empty?
        remaining_types = excluded_type_names.includes?("Nil") ? current_types.reject(&.==("Nil")) : current_types
      end

      set_reference_types(node, remaining_types)
    end

    private def merge_branch_types(base : Hash(String, Array(String)), left : Hash(String, Array(String)), right : Hash(String, Array(String)), *, add_nil_for_missing : Bool = false)
      merged = {} of String => Array(String)

      (base.keys | left.keys | right.keys).each do |name|
        candidates = [] of String
        left_types = left[name]?
        right_types = right[name]?
        candidates.concat(left_types || [] of String)
        candidates.concat(right_types || [] of String)
        if candidates.empty?
          candidates.concat(base[name]? || [] of String)
        end
        # A local assigned in only one branch of an `if` (and not declared
        # before it) is nilable after the branch: the assignment may not
        # have run.
        if base.has_key?(name)
          candidates.concat(base[name]? || [] of String) if candidates.empty?
        elsif add_nil_for_missing
          candidates << "Nil" if left_types.nil?
          candidates << "Nil" if right_types.nil?
        end
        merged[name] = candidates.uniq unless candidates.empty?
      end

      merged
    end

    private def seed_yield_types_for(definition : Crystal::Def)
      @yield_types = nil
      block_arg = definition.block_arg
      return unless block_arg
      restriction = block_arg.restriction
      return unless restriction
      if restriction.is_a?(Crystal::ProcNotation)
        if output = restriction.output
          @yield_types = resolve_type_names(output.to_s)
        end
      else
        text = restriction.to_s
        if text.includes?("->")
          output_text = text.split("->").last.strip
          @yield_types = resolve_type_names(output_text) unless output_text.empty?
        end
      end
    end

    private def seed_arg_types(definition : Crystal::Def, ast : Crystal::ASTNode)
      definition.args.each do |arg|
        seed_arg_restriction(arg)
      end
      # The block param (`&block : -> T`) is not part of `args`: seed it
      # separately so `block.call`-style receivers resolve.
      definition.block_arg.try { |arg| seed_arg_restriction(arg) }

      # Untyped args with default values (`accumulator = [] of T`): the
      # default names the type when no call site provides a value.
      # Caller-derived types overwrite these below.
      definition.args.each do |arg|
        next unless arg.restriction.nil? && (default = arg.default_value)
        default_types = infer_types(default)
        @local_types[arg.name] = default_types unless default_types.empty?
      end

      untyped = definition.args.select { |arg| arg.restriction.nil? && !arg.name.empty? }
      return if untyped.empty?

      # The call-site scan is cursor-independent: a def seeded once on
      # this buffer is seeded for every later request (hover after hover,
      # completion after completion) — reuse the cached result instead of
      # re-walking every caller.
      if cache_key = definition.location.try(&.to_s)
        if cached = @query.cached_untyped_arg_types(cache_key)
          cached.each { |name, types| @local_types[name] = types }
          return
        end
      end

      # Untyped args (`def recalculate_dependencies(server, project)`):
      # infer their types from call sites in this file, falling back to
      # other defs that declare the same argument name with a restriction.
      arg_types = {} of String => Array(String)
      collect_call_site_arg_types(ast, definition, untyped, arg_types)
      collect_pending_call_site_types(definition, untyped, arg_types)
      collect_same_name_arg_types(ast, untyped, arg_types) if arg_types.empty?
      @query.cache_untyped_arg_types(cache_key, arg_types) if cache_key

      untyped.each do |arg|
        next unless types = arg_types[arg.name]?
        @local_types[arg.name] = types.uniq
      end
    end

    private def seed_arg_restriction(arg : Crystal::Arg)
      return unless restriction = arg.restriction
      restriction_text = restriction.to_s
      if restriction_text == "self" && (current = @current_type_name)
        @local_types[arg.name] = [current]
        return
      end
      if restriction.is_a?(Crystal::ProcNotation)
        # `&block : -> T` — a Proc-typed block param: render it in the
        # indexed `Proc(...)` form (the declaration text `-> T` is not
        # a type name) so generic fallback resolves it.
        parts = (restriction.inputs || [] of Crystal::ASTNode).map(&.to_s) + [restriction.output.to_s]
        restriction_text = "Proc(#{parts.join(", ")})"
      end
      resolved = resolve_type_names(restriction_text)
      if resolved.empty? && restriction.is_a?(Crystal::ProcNotation)
        # `-> T` with a free type var renders `Proc(T)`, which does not
        # resolve: fall back to the generic `Proc` so `block.call`-style
        # receivers still find the indexed `Proc#call`.
        resolved = resolve_type_names("Proc")
      end
      @local_types[arg.name] = resolved
    end

    private def collect_call_site_arg_types(node : Crystal::ASTNode, definition : Crystal::Def, untyped : Array(Crystal::Arg), types : Hash(String, Array(String)), enclosing_def : Crystal::Def? = nil)
      case node
      when Crystal::Call
        if node.name == definition.name
          if (splat_idx = definition.splat_index) && (splat_arg = definition.args[splat_idx]?) && !splat_arg.name.empty?
            collected = [] of String
            node.args.each_with_index do |call_arg, idx|
              next if idx < splat_idx
              if call_arg.is_a?(Crystal::Splat)
                inner = infer_argument_types(call_arg.exp)
                inner.each do |inner_type|
                  if parts = TypeUtils.tuple_element_types(inner_type)
                    parts.each { |part| collected << join_union_types(part) }
                  else
                    collected << inner_type
                  end
                end
              elsif !call_arg.is_a?(Crystal::DoubleSplat)
                arg_types = infer_types(call_arg)
                collected << join_union_types(arg_types) unless arg_types.empty?
              end
            end
            unless collected.empty?
              tuple = collected.size == 1 ? "Tuple(#{collected.first})" : "Tuple(#{collected.join(", ")})"
              types[splat_arg.name] = (types[splat_arg.name]? || [] of String) + [tuple]
            end
          end
          if (double = definition.double_splat) && !double.name.empty?
            node.args.each do |call_arg|
              if call_arg.is_a?(Crystal::DoubleSplat)
                types[double.name] = (types[double.name]? || [] of String) + infer_argument_types(call_arg.exp)
              end
            end
          end
          untyped.each do |arg|
            # Match the untyped argument by NAME: a call may pass it
            # positionally (`foo(x)`) or as a named argument
            # (`process_node(node, apply_cursor_bounds: true)`). Matching
            # by position alone would type the WRONG value whenever the
            # call omits or reorders arguments.
            value = call_arg_value(node, definition, arg)
            next unless value
            if caller = enclosing_def
              if caller == definition
                inferred = infer_types(value)
              elsif literal_value?(value)
                # A literal's type does not depend on the caller's
                # locals: no caller walk needed.
                inferred = infer_types(value)
              else
                # The value's type depends on the caller's locals: defer
                # to one bounded walk of the caller per call site (see
                # collect_pending_call_site_types), not a full caller
                # body walk per site.
                pending_sites = (@pending_call_sites ||= {} of Crystal::Def => Array(Crystal::Call))
                (pending_sites[caller] ||= [] of Crystal::Call) << node
                next
              end
            else
              inferred = infer_types(value)
            end
            next if inferred.empty?
            types[arg.name] = (types[arg.name]? || [] of String) + inferred
          end
        end
        if (obj = node.obj)
          collect_call_site_arg_types(obj, definition, untyped, types, enclosing_def)
        end
        node.args.each { |arg| collect_call_site_arg_types(arg, definition, untyped, types, enclosing_def) }
        node.block.try { |block| collect_call_site_arg_types(block, definition, untyped, types, enclosing_def) }
      when Crystal::Expressions
        node.expressions.each { |exp| collect_call_site_arg_types(exp, definition, untyped, types, enclosing_def) }
      when Crystal::Def
        collect_call_site_arg_types(node.body, definition, untyped, types, node)
      when Crystal::ClassDef, Crystal::ModuleDef
        collect_call_site_arg_types(node.body, definition, untyped, types, enclosing_def)
      when Crystal::VisibilityModifier
        collect_call_site_arg_types(node.exp, definition, untyped, types, enclosing_def)
      when Crystal::If, Crystal::Unless
        collect_call_site_arg_types(node.cond, definition, untyped, types, enclosing_def)
        collect_call_site_arg_types(node.then, definition, untyped, types, enclosing_def)
        node.else.try { |e| collect_call_site_arg_types(e, definition, untyped, types, enclosing_def) }
      when Crystal::While, Crystal::Until
        collect_call_site_arg_types(node.cond, definition, untyped, types, enclosing_def)
        collect_call_site_arg_types(node.body, definition, untyped, types, enclosing_def)
      when Crystal::Case
        node.cond.try { |cond| collect_call_site_arg_types(cond, definition, untyped, types, enclosing_def) }
        node.whens.each { |w| collect_call_site_arg_types(w, definition, untyped, types, enclosing_def) }
        node.else.try { |e| collect_call_site_arg_types(e, definition, untyped, types, enclosing_def) }
      when Crystal::ExceptionHandler
        node.body.try { |body| collect_call_site_arg_types(body, definition, untyped, types, enclosing_def) }
        node.rescues.try { |rescues| rescues.each { |r| collect_call_site_arg_types(r, definition, untyped, types, enclosing_def) } }
      when Crystal::Block
        collect_call_site_arg_types(node.body, definition, untyped, types, enclosing_def)
      when Crystal::Assign
        collect_call_site_arg_types(node.value, definition, untyped, types, enclosing_def)
      end
    end

    # The deferred call-site values (`@pending_call_sites`): one bounded
    # walk of each caller def infers them all. The walk stops at the
    # caller's deepest target call, and the hook in `process_node`
    # records each call's values with the caller's state at that point.
    private def collect_pending_call_site_types(definition : Crystal::Def, untyped : Array(Crystal::Arg), types : Hash(String, Array(String)))
      pending = @pending_call_sites
      return unless pending
      pending.each do |caller, calls|
        deepest = calls.max_by { |call| call.location.try(&.line_number) || 0 }
        location = deepest.location
        next unless location

        saved_line = @line
        saved_column = @column
        saved_state = current_state
        @line = location.line_number
        @column = location.column_number
        @pending_caller = caller
        @pending_definition = definition
        @pending_untyped = untyped
        @pending_types = types
        begin
          process_node(caller.body, apply_cursor_bounds: true)
        ensure
          @pending_caller = nil
          @pending_definition = nil
          @pending_untyped = nil
          @pending_types = nil
          @line = saved_line
          @column = saved_column
          restore_state(saved_state)
        end
      end
      @pending_call_sites = nil
    end

    # The value a call passes for *arg*: the named argument when the
    # call passes it by name, else the positional argument at the arg's
    # signature index (nil when the call omits it).
    private def call_arg_value(call : Crystal::Call, definition : Crystal::Def, arg : Crystal::Arg) : Crystal::ASTNode?
      if named = call.named_args.try(&.find { |named_arg| named_arg.name == arg.name })
        named.value
      elsif arg_index = definition.args.index(arg)
        call.args[arg_index]?
      end
    end

    # Infers one deferred call's untyped-arg values with the CURRENT
    # state (the caller's locals at the call site during the pending
    # walk).
    private def collect_call_site_value_types(call : Crystal::Call, definition : Crystal::Def, untyped : Array(Crystal::Arg), types : Hash(String, Array(String)))
      untyped.each do |arg|
        value = call_arg_value(call, definition, arg)
        next unless value
        inferred = infer_types(value)
        next if inferred.empty?
        types[arg.name] = (types[arg.name]? || [] of String) + inferred
      end
    end

    # Whether the value's type is independent of the caller's locals:
    # literal nodes need no caller-context walk in the call-site scan.
    private def literal_value?(node : Crystal::ASTNode) : Bool
      node.is_a?(Crystal::BoolLiteral) || node.is_a?(Crystal::NumberLiteral) ||
        node.is_a?(Crystal::StringLiteral) || node.is_a?(Crystal::CharLiteral) ||
        node.is_a?(Crystal::SymbolLiteral) || node.is_a?(Crystal::NilLiteral)
    end

    private def collect_same_name_arg_types(node : Crystal::ASTNode, untyped : Array(Crystal::Arg), types : Hash(String, Array(String)))
      case node
      when Crystal::Def
        node.args.each do |arg|
          next unless untyped.any? { |u| u.name == arg.name }
          next unless restriction = arg.restriction
          types[arg.name] = (types[arg.name]? || [] of String) + resolve_type_names(restriction.to_s)
        end
        collect_same_name_arg_types(node.body, untyped, types)
      when Crystal::Expressions
        node.expressions.each { |exp| collect_same_name_arg_types(exp, untyped, types) }
      when Crystal::ClassDef, Crystal::ModuleDef
        collect_same_name_arg_types(node.body, untyped, types)
      when Crystal::If, Crystal::Unless
        collect_same_name_arg_types(node.cond, untyped, types)
        collect_same_name_arg_types(node.then, untyped, types)
        node.else.try { |e| collect_same_name_arg_types(e, untyped, types) }
      when Crystal::Assign
        # A same-name local in another def is a good hint too
        # (`project = Project.best_fit_for_file(...)`).
        if (target = node.target).is_a?(Crystal::Var) && untyped.any? { |u| u.name == target.name }
          inferred = infer_types(node.value)
          types[target.name] = (types[target.name]? || [] of String) + inferred unless inferred.empty?
        end
        collect_same_name_arg_types(node.value, untyped, types)
      end
    end

    private def resolve_type_names(type_name : String, namespace : String? = @current_type_name) : Array(String)
      TypeUtils.expand_type_names(type_name).map { |name|
        resolve_type_name_deep(name, namespace)
      }.uniq
    end

    private def seed_type_vars_from_summary
      return unless type_name = @current_type_name

      if class_method_context?
        @class_var_types = merge_branch_types(@class_var_types, @class_var_types, query_class_var_types(type_name))
      else
        @instance_var_types = merge_branch_types(@instance_var_types, @instance_var_types, query_instance_var_types(type_name))
        @class_var_types = merge_branch_types(@class_var_types, @class_var_types, query_class_var_types(type_name))
      end
    end

    private def query_instance_var_types(type_name : String)
      @query.instance_vars_for(type_name)
    end

    private def query_class_var_types(type_name : String)
      @query.class_vars_for(type_name)
    end

    # Seeds ivar types from the enclosing type's indexed declarations
    # (`@x : T` class-body lines and `@x = value` assignments), which the
    # def-body walk never sees.
    private def seed_indexed_ivar_types
      type_name = @current_type_name
      return unless type_name
      return unless type = @query.find_type_info(type_name)

      type.ivars.each do |name, type_names|
        next if @instance_var_types.has_key?(name)
        # Raw declarations carry unions (`URI?`, `URI | ::Nil`): expand and
        # namespace-resolve them so receiver lookups see plain type names.
        @instance_var_types[name] = type_names.flat_map { |type_name| resolve_type_names(TypeUtils.expand_type_names(type_name)) }.uniq
      end
      type.class_vars.each do |name, type_names|
        next if @class_var_types.has_key?(name)
        @class_var_types[name] = type_names.flat_map { |type_name| resolve_type_names(TypeUtils.expand_type_names(type_name)) }.uniq
      end
    end

    private def process_initialize_defs(ast : Crystal::ASTNode)
      type_body = @current_type_body
      return unless type_body

      each_direct_def(type_body) do |definition|
        next unless definition.name == "initialize"
        next if definition.receiver

        saved_local_types = @local_types.dup
        begin
          @local_types.clear
          seed_arg_types(definition, ast)
          process_node(definition.body, apply_cursor_bounds: false)
        ensure
          @local_types = saved_local_types
        end
      end
    end

    private def each_direct_def(node : Crystal::ASTNode, & : Crystal::Def ->)
      case node
      when Crystal::Expressions
        node.expressions.each do |expression|
          yield expression if expression.is_a?(Crystal::Def)
        end
      when Crystal::Def
        yield node
      end
    end

    private def qualify_type_name(name : String, parent_type_name : String?) : String
      return name if name.includes?("::") || parent_type_name.nil?
      "#{parent_type_name}::#{name}"
    end

    private def contains_cursor?(node : Crystal::ASTNode)
      # A named argument's location covers its name only (`args: expr`):
      # the value's span decides containment.
      if node.is_a?(Crystal::Arg)
        if value = node.default_value
          return contains_cursor?(value)
        end
      elsif node.is_a?(Crystal::NamedArgument)
        return contains_cursor?(node.value)
      end

      start_loc = node.location
      end_loc = node.end_location || start_loc
      return false unless start_loc && end_loc

      compare_position(start_loc.line_number, start_loc.column_number, @line, @column) <= 0 &&
        compare_position(end_loc.line_number, end_loc.column_number, @line, @column) >= 0
    end

    # `&.map { ... }` chains parse as a call whose block has no end
    # location (the nested call carries it): fall back to the block's
    # body so cursor containment still descends into the chain.
    private def block_contains_cursor?(block : Crystal::Block)
      contains_cursor?(block) || contains_cursor?(block.body)
    end

    private def before_cursor?(node : Crystal::ASTNode)
      end_loc = node.end_location || node.location
      return false unless end_loc

      compare_position(end_loc.line_number, end_loc.column_number, @line, @column) < 0
    end

    private def starts_before_or_at_cursor?(node : Crystal::ASTNode)
      start_loc = node.location
      return false unless start_loc

      compare_position(start_loc.line_number, start_loc.column_number, @line, @column) <= 0
    end

    private def compare_position(line_a : Int32, col_a : Int32, line_b : Int32, col_b : Int32)
      return line_a <=> line_b unless line_a == line_b
      col_a <=> col_b
    end
  end
end
