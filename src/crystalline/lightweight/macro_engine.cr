require "compiler/crystal/syntax"

module Crystalline::Lightweight
  # Small compile-time macro_info evaluator for the lightweight engine. It
  # evaluates the Crystal macro_info constructs used to generate declarations and
  # expression results (loops, conditionals, interpolation, hooks, simple
  # reflection) without invoking the full compiler.
  class MacroEngine(T)
    class Value
      getter kind : Symbol
      getter text : String
      getter list : Array(Value)?
      getter ast : Crystal::ASTNode?
      getter owner : String?
      getter field_name : String?
      getter annotation : AnnotationInfo?

      def initialize(@kind : Symbol, @text : String = "", @list : Array(Value)? = nil,
                     @ast : Crystal::ASTNode? = nil, @owner : String? = nil,
                     @field_name : String? = nil, @annotation : AnnotationInfo? = nil)
      end

      def render : String
        case @kind
        when :string then @text.inspect
        when :symbol then ":#{@text}"
        when :list   then (@list || [] of Value).map(&.render).join(", ")
        else              @text
        end
      end

      def semantic_text : String
        case @kind
        when :string then @text
        when :symbol then @text
        when :ast
          if ast = @ast
            case ast
            when Crystal::StringLiteral then ast.value
            when Crystal::SymbolLiteral then ast.value
            else                             ast.to_s
            end
          else
            @text
          end
        else @text
        end
      end

      def truthy? : Bool
        case @kind
        when :nil                       then false
        when :bool                      then @text == "true"
        when :list                      then !(@list || [] of Value).empty?
        when :annotation, :type, :field then true
        else                                 !@text.empty?
        end
      end
    end

    getter query : T
    getter owner_type : String?
    getter env = {} of String => Value
    @call_block : Crystal::Block?

    def initialize(@query : T, @owner_type : String?, @call_block = nil, type_env : Hash(String, String) = {} of String => String)
      type_env.each do |name, type_name|
        @env[name] = Value.new(:type, type_name)
      end
    end

    def self.expand_macro(macro_info, call : Crystal::Call, query, owner_type : String?, type_env : Hash(String, String) = {} of String => String) : String
      engine = new(query, owner_type, call.block, type_env)
      engine.bind_macro_call(macro_info, call)
      engine.expand_node(macro_info.node.body)
    end

    def self.expand_hook(macro_info, query, owner_type : String?, method_node : Crystal::ASTNode? = nil, extras : Hash(String, String) = {} of String => String) : String
      engine = new(query, owner_type, nil, extras)
      if method_node
        macro_info.node.args.each do |arg|
          next if arg.name.empty?
          if arg.name == "method"
            engine.env[arg.name] = Value.new(:ast, method_node.to_s, ast: method_node)
          end
        end
      end
      engine.expand_node(macro_info.node.body)
    end

    def self.expand_method_missing(macro_info, call : Crystal::Call, query, owner_type : String?) : String
      engine = new(query, owner_type, call.block)
      macro_info.node.args.each do |arg|
        next if arg.name.empty?
        if arg.name == "call"
          engine.env[arg.name] = Value.new(:ast, call.to_s, ast: call)
        elsif arg.name == "args"
          engine.env[arg.name] = Value.new(:list, "", list: call.args.map { |a| Value.new(:ast, a.to_s, ast: a) })
        end
      end
      engine.expand_node(macro_info.node.body)
    end

    def self.expand_body(node : Crystal::ASTNode, query, owner_type : String?, type_env : Hash(String, String) = {} of String => String, block : Crystal::Block? = nil) : String
      new(query, owner_type, block, type_env).expand_node(node)
    end

    def self.contains_macro?(node : Crystal::ASTNode) : Bool
      case node
      when Crystal::MacroExpression, Crystal::MacroIf, Crystal::MacroFor, Crystal::MacroVerbatim, Crystal::MacroLiteral
        true
      when Crystal::Expressions
        node.expressions.any? { |e| contains_macro?(e) }
      when Crystal::Def
        contains_macro?(node.body)
      else
        false
      end
    end

    def self.find_matching_macro(candidates : Array(MacroInfo), call : Crystal::Call) : MacroInfo?
      candidates.each do |macro_info|
        return macro_info if accepts_call?(macro_info, call)
      end
      nil
    end

    private def self.accepts_call?(macro_info : MacroInfo, call : Crystal::Call) : Bool
      node = macro_info.node
      args = node.args
      splat_index = node.splat_index
      named_args = call.named_args || [] of Crystal::NamedArgument
      named_keys = named_args.map(&.name)
      positional_count = call.args.size

      positional_params = [] of Crystal::Arg
      named_only = false
      args.each_with_index do |arg, index|
        if arg.name.empty?
          named_only = true
          next
        end
        if splat_index == index
          positional_params << arg
          named_only = true
        elsif named_only
          # named-only
        else
          positional_params << arg
        end
      end

      if named_only && splat_index.nil?
        named_keys.each do |key|
          return false unless args.any? { |arg| (arg.external_name.empty? ? arg.name : arg.external_name) == key }
        end
      end

      has_splat = splat_index && (arg = args[splat_index]?) && !arg.name.empty?
      if has_splat
        required = positional_params.size - 1
        return false if positional_count < required
      else
        return false if positional_count > positional_params.size
        required = positional_params.count { |arg| arg.default_value.nil? }
        return false if positional_count < required
      end

      # Named-only params after a bare star (or after a splat) must be supplied.
      if splat_index
        args.each_with_index do |arg, index|
          next if index <= splat_index
          next if arg.name.empty?
          ext = arg.external_name.empty? ? arg.name : arg.external_name
          if arg.default_value.nil? && !named_keys.includes?(ext)
            return false
          end
        end
      end
      true
    end

    def bind_macro_call(macro_info : MacroInfo, call : Crystal::Call)
      node = macro_info.node
      args = node.args
      splat_index = node.splat_index
      positional = call.args
      named_args = call.named_args || [] of Crystal::NamedArgument
      pos_index = 0
      named_only = false
      args.each_with_index do |arg, index|
        if arg.name.empty?
          named_only = true
          next
        end
        if splat_index == index
          items = [] of Value
          while pos_index < positional.size
            items << Value.new(:ast, positional[pos_index].to_s, ast: positional[pos_index])
            pos_index += 1
          end
          @env[arg.name] = Value.new(:list, "", list: items)
          named_only = true
          next
        end
        ext = arg.external_name.empty? ? arg.name : arg.external_name
        if named_only
          if named = named_args.find { |n| n.name == ext || n.name == arg.name }
            @env[arg.name] = value_from_node(named.value)
          elsif default = arg.default_value
            @env[arg.name] = eval_expr(default)
          else
            @env[arg.name] = Value.new(:nil, "nil")
          end
        else
          if pos_index < positional.size
            @env[arg.name] = value_from_node(positional[pos_index])
            pos_index += 1
          elsif named = named_args.find { |n| n.name == ext || n.name == arg.name }
            @env[arg.name] = value_from_node(named.value)
          elsif default = arg.default_value
            @env[arg.name] = eval_expr(default)
          else
            @env[arg.name] = Value.new(:nil, "nil")
          end
        end
      end

      if block_arg = node.block_arg
        has_block = !@call_block.nil?
        @env[block_arg.name] = Value.new(:bool, has_block ? "true" : "false")
      end
    end

    private def value_from_node(node : Crystal::ASTNode) : Value
      Value.new(:ast, node.to_s, ast: node)
    end

    def expand_node(node : Crystal::ASTNode) : String
      String.build do |io|
        append_expanded(io, node)
      end
    end

    private def append_expanded(io : IO, node : Crystal::ASTNode) : Nil
      case node
      when Crystal::MacroLiteral
        io << node.value
      when Crystal::MacroExpression
        value = eval_expr(node.exp)
        io << value.render if node.output?
      when Crystal::MacroIf
        cond = eval_expr(node.cond)
        truthy = node.is_unless? ? !cond.truthy? : cond.truthy?
        append_expanded(io, truthy ? node.then : node.else)
      when Crystal::MacroFor
        items = eval_list(node.exp)
        items.each_with_index do |item, index|
          bind_loop_vars(node, item, index)
          append_expanded(io, node.body)
        end
      when Crystal::MacroVerbatim
        append_expanded(io, node.exp)
      when Crystal::Expressions
        node.expressions.each { |expression| append_expanded(io, expression) }
      when Crystal::Nop
        # nothing
      else
        io << render_source(node)
      end
    end

    private def bind_loop_vars(node : Crystal::MacroFor, item : Value, index : Int32)
      if node.vars.size >= 2
        if item.kind == :list && (parts = item.list) && parts.size >= node.vars.size
          node.vars.each_with_index { |var, i| @env[var.name] = parts[i] }
        else
          @env[node.vars[0].name] = item
          @env[node.vars[1].name] = Value.new(:number, index.to_s)
        end
      elsif var = node.vars.first?
        @env[var.name] = item
      end
    end

    private def render_source(node : Crystal::ASTNode) : String
      case node
      when Crystal::MacroExpression, Crystal::MacroIf, Crystal::MacroFor, Crystal::MacroVerbatim, Crystal::MacroLiteral
        expand_node(node)
      when Crystal::Expressions
        node.expressions.map { |e| render_source(e) }.join("\n")
      when Crystal::Call
        obj = node.obj
        args = node.args.map { |arg| render_source(arg) }
        if obj
          obj_src = render_source(obj)
          if node.name.in?("<<", "+", "-", "*", "/", "//", "%", "==", "!=", "<", ">", "<=", ">=", "&&", "||", "|", "&", "[]", "[]?", "[]=")
            if node.name == "[]"
              "#{obj_src}[#{args.join(", ")}]"
            elsif node.name == "[]="
              "#{obj_src}[#{args[0...-1].join(", ")}] = #{args.last?}"
            else
              "#{obj_src} #{node.name} #{args.join(", ")}"
            end
          else
            "#{obj_src}.#{node.name}(#{args.join(", ")})"
          end
        else
          node.name == "[]" ? "[#{args.join(", ")}]" : "#{node.name}(#{args.join(", ")})"
        end
      when Crystal::Return
        exp = node.exp
        exp ? "return #{render_source(exp)}" : "return"
      when Crystal::TupleLiteral
        "{ #{node.elements.map { |e| render_source(e) }.join(", ")} }"
      when Crystal::NamedTupleLiteral
        "{ #{node.entries.map { |e| "#{e.key}: #{render_source(e.value)}" }.join(", ")} }"
      when Crystal::HashLiteral
        "{ #{node.entries.map { |e| "#{render_source(e.key)} => #{render_source(e.value)}" }.join(", ")} }"
      when Crystal::ArrayLiteral
        "[#{node.elements.map { |e| render_source(e) }.join(", ")}]"
      when Crystal::Assign
        "#{render_source(node.target)} = #{render_source(node.value)}"
      else
        node.to_s
      end
    end

    private def eval_list(node : Crystal::ASTNode) : Array(Value)
      case node
      when Crystal::RangeLiteral
        from = eval_expr(node.from)
        to = eval_expr(node.to)
        begin
          first_i = from.text.to_i
          last_i = to.text.to_i
          (first_i..last_i).map { |i| Value.new(:number, i.to_s) }
        rescue
          [] of Value
        end
      else
        value = eval_expr(node)
        case value.kind
        when :list then value.list || [] of Value
        when :ast
          if ast = value.ast
            if ast.is_a?(Crystal::ArrayLiteral)
              ast.elements.map { |e| value_from_node(e) }
            else
              [value]
            end
          else
            [value]
          end
        else
          [value]
        end
      end
    end

    private def eval_expr(node : Crystal::ASTNode) : Value
      case node
      when Crystal::MacroExpression
        eval_expr(node.exp)
      when Crystal::Var
        @env[node.name]? || Value.new(:raw, node.name)
      when Crystal::InstanceVar
        name = node.name
        if name == "@type" || name == "@type_id"
          Value.new(:type, @owner_type || "")
        else
          Value.new(:raw, name)
        end
      when Crystal::Path, Crystal::Generic
        if bound = @env[node.to_s]?
          bound
        else
          Value.new(:type, node.to_s)
        end
      when Crystal::StringLiteral
        Value.new(:string, node.value)
      when Crystal::SymbolLiteral
        Value.new(:symbol, node.value)
      when Crystal::NumberLiteral
        Value.new(:number, node.to_s)
      when Crystal::BoolLiteral
        Value.new(:bool, node.value ? "true" : "false")
      when Crystal::NilLiteral
        Value.new(:nil, "nil")
      when Crystal::ArrayLiteral
        Value.new(:list, "", list: node.elements.map { |e| eval_expr(e) })
      when Crystal::Assign
        value = eval_expr(node.value)
        if target = node.target.as?(Crystal::Var)
          @env[target.name] = value
        end
        value
      when Crystal::Call
        eval_call(node)
      when Crystal::IsA
        if (ast = eval_expr(node.obj).ast)
          other = node.const.to_s
          return Value.new(:bool, ast.class.name.ends_with?(other) ? "true" : "false")
        end
        Value.new(:bool, "false")
      when Crystal::RespondsTo
        Value.new(:bool, "false")
      when Crystal::Yield
        eval_yield(node)
      when Crystal::Expressions
        last = Value.new(:nil, "nil")
        node.expressions.each { |expression| last = eval_expr(expression) }
        last
      else
        Value.new(:raw, node.to_s)
      end
    end

    private def eval_yield(node : Crystal::Yield) : Value
      block = @call_block
      return Value.new(:raw, "") unless block
      if block.is_a?(Crystal::Block)
        bindings = [] of {String, Value}
        node.exps.each_with_index do |exp, index|
          if arg = block.args[index]?
            bindings << {arg.name, eval_expr(exp)}
          end
        end
        block_env = @env.dup
        bindings.each { |name, value| block_env[name] = value }
        saved = @env
        begin
          @env = block_env
          rendered = render_source(block.body)
          Value.new(:raw, rendered)
        ensure
          @env = saved
        end
      else
        # A `&.method` / proc pointer block (`&.size`) is represented as a
        # block_arg rather than a Block; render the shorthand call.
        if block.is_a?(Crystal::ProcPointer)
          yielded = node.exps.first?.try { |first| eval_expr(first) }
          target = yielded ? yielded.render : ""
          return Value.new(:raw, block.obj ? block.obj.to_s : target)
        end
        Value.new(:raw, "")
      end
    end

    private def eval_call(call : Crystal::Call) : Value
      if call.obj.nil?
        if call.name == "flag?"
          arg = call.args.first?
          flag = arg ? eval_expr(arg).semantic_text : ""
          return Value.new(:bool, compile_flag?(flag) ? "true" : "false")
        end
      end

      obj = call.obj.try { |o| eval_expr(o) }
      case call.name
      when "id"
        return Value.new(:raw, raw_identifier(obj)) if obj
      when "stringify"
        return Value.new(:string, plain_text(obj)) if obj
      when "symbolize"
        return Value.new(:symbol, plain_text(obj).lchop('@')) if obj
      when "downcase"
        return transform_case(obj) { |s| s.downcase } if obj
      when "camelcase"
        return transform_case(obj) { |s| s.camelcase } if obj
      when "underscore"
        return transform_case(obj) { |s| s.underscore } if obj
      when "splat"
        if obj
          if list = obj.list
            return Value.new(:raw, list.map(&.render).join(", "))
          end
          return Value.new(:raw, obj.render)
        end
      when "size"
        if obj
          case obj.kind
          when :list         then return Value.new(:number, (obj.list || [] of Value).size.to_s)
          when :string, :raw then return Value.new(:number, obj.text.size.to_s)
          when :ast
            if ast = obj.ast
              if ast.is_a?(Crystal::Def)
                return Value.new(:number, ast.args.size.to_s)
              end
            end
          end
        end
      when "name"
        if obj
          case obj.kind
          when :type  then return Value.new(:raw, obj.text)
          when :field then return Value.new(:raw, (obj.field_name || "").lchop('@'))
          when :ast
            if ast = obj.ast
              case ast
              when Crystal::Def  then return Value.new(:raw, ast.name)
              when Crystal::Call then return Value.new(:raw, ast.name)
              end
            end
          end
        end
      when "args"
        if obj && (ast = obj.ast) && ast.is_a?(Crystal::Def)
          items = ast.args.map { |arg| Value.new(:raw, arg.name) }
          return Value.new(:list, "", list: items)
        end
      when "type"
        if obj && obj.kind == :field
          if (owner = obj.owner) && (field_name = obj.field_name)
            if info = @query.find_type_info(owner)
              if types = info.ivars[field_name]?
                return Value.new(:raw, types.first? || "Nil")
              end
            end
          end
        end
      when "instance_vars"
        if obj && obj.kind == :type
          if info = @query.find_type_info(obj.text)
            fields = [] of Value
            info.ivars.each do |ivar_name, types|
              fields << Value.new(:field, ivar_name, owner: obj.text, field_name: ivar_name)
            end
            return Value.new(:list, "", list: fields)
          end
          return Value.new(:list, "", list: [] of Value)
        end
      when "annotation"
        tag_name = call.args.first?.try(&.to_s) || ""
        if obj
          info = case obj.kind
                 when :type
                   @query.find_type_info(obj.text).try(&.annotations[tag_name]?)
                 when :field
                   owner = obj.owner
                   field_name = obj.field_name
                   if owner && field_name
                     @query.find_type_info(owner).try(&.ivar_annotations[field_name]?.try(&.[tag_name]?))
                   end
                 end
          return info ? Value.new(:annotation, "", annotation: info) : Value.new(:nil, "nil")
        end
      when "has_method?"
        if obj && obj.kind == :type
          method_name = call.args.first?.try { |arg| eval_expr(arg).semantic_text } || ""
          info = @query.find_type_info(obj.text)
          found = info && info.methods.any? { |method| method.name == method_name }
          return Value.new(:bool, found ? "true" : "false")
        end
      when "[]"
        arg = call.args.first?
        if obj && arg
          index_value = eval_expr(arg)
          case obj.kind
          when :annotation
            if ann_info = obj.annotation
              if index_value.kind == :symbol
                key = index_value.text
                if raw_value = ann_info.named[key]?
                  return Value.new(:raw, raw_value)
                end
              else
                position = index_value.text.to_i?
                if position && (raw_value = ann_info.args[position]?)
                  return Value.new(:raw, raw_value)
                end
              end
            end
            return Value.new(:nil, "nil")
          when :list
            position = index_value.text.to_i?
            if position && (items = obj.list) && (item = items[position]?)
              return item
            end
          end
        end
      when "=="
        if obj && (arg = call.args.first?)
          other = eval_expr(arg)
          return Value.new(:bool, obj.semantic_text == other.semantic_text ? "true" : "false")
        end
      when "is_a?"
        if obj && (ast = obj.ast)
          other = call.args.first?.try(&.to_s) || ""
          matches = ast.class.name.ends_with?(other)
          return Value.new(:bool, matches ? "true" : "false")
        end
      when "<"
        if obj && (arg = call.args.first?)
          other = eval_expr(arg)
          if obj.kind == :type && other.kind == :type
            accepted = @query.type_accepts?(obj.text, other.text)
            return Value.new(:bool, accepted ? "true" : "false")
          end
        end
      when "nil?"
        return Value.new(:bool, obj && obj.kind == :nil ? "true" : "false") if obj
      end

      Value.new(:nil, "nil")
    end

    private def compile_flag?(flag : String) : Bool
      {% if flag?(:darwin) %}
        return true if flag == "darwin"
      {% end %}
      {% if flag?(:linux) %}
        return true if flag == "linux"
      {% end %}
      {% if flag?(:bits64) %}
        return true if flag == "bits64"
      {% end %}
      return true if flag == "preview_mt"
      false
    end

    private def raw_identifier(value : Value?) : String
      return "" unless value
      case value.kind
      when :type, :raw, :string, :symbol
        value.text.lchop('@').split("::").last
      when :field
        (value.field_name || "").lchop('@')
      when :ast
        if ast = value.ast
          case ast
          when Crystal::StringLiteral then ast.value
          when Crystal::SymbolLiteral then ast.value
          when Crystal::CharLiteral   then ast.value.to_s
          else                             ast.to_s.lchop('@').split("::").last
          end
        else
          value.text
        end
      else
        plain_text(value)
      end
    end

    private def plain_text(value : Value?) : String
      return "" unless value
      case value.kind
      when :string then value.text
      when :symbol then value.text
      when :type   then value.text
      when :raw    then value.text
      when :field  then (value.field_name || "").lchop('@')
      when :ast
        if ast = value.ast
          case ast
          when Crystal::StringLiteral then ast.value
          when Crystal::SymbolLiteral then ast.value
          else                             ast.to_s
          end
        else
          value.text
        end
      else
        value.render
      end
    end

    private def transform_case(value : Value, &block : String -> String) : Value
      transformed = block.call(plain_text(value))
      kind = case value.kind
             when :string then :string
             when :symbol then :symbol
             else              :raw
             end
      Value.new(kind, transformed)
    end
  end
end
