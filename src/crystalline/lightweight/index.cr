require "compiler/crystal/syntax"
require "./macro_engine"
require "./type_utils"

module Crystalline::Lightweight
  record AnnotationInfo, args : Array(String) = [] of String, named : Hash(String, String) = {} of String => String

  record MacroInfo,
    name : String,
    owner : String,
    node : Crystal::Macro,
    namespace : String? = nil,
    origin : String? = nil,
    visibility : String = "public",
    location : Crystal::Location? = nil,
    name_location : Crystal::Location? = nil,
    doc : String? = nil

  enum TypeKind
    Class
    Module
    Struct
    Enum
    Annotation
    Alias
    Lib
    Constant
    Unknown
  end

  record ArgInfo,
    name : String,
    restriction : String?,
    # True for a splat argument (`*args`).
    splat : Bool = false,
    external_name : String? = nil,
    has_default : Bool = false

  record MethodInfo,
    name : String,
    owner : String,
    args : Array(ArgInfo),
    return_type : String?,
    class_method : Bool = false,
    macro : Bool = false,
    doc : String? = nil,
    location : Crystal::Location? = nil,
    name_location : Crystal::Location? = nil,
    name_size : Int32 = 0,
    free_vars : Array(String) = [] of String,
    block_restriction : String? = nil,
    # `**args` and `&block` arguments, which `Def#args` does not include.
    double_splat : ArgInfo? = nil,
    block_arg : ArgInfo? = nil,
    visibility : String = "public",
    origin : String? = nil

  class TypeInfo
    getter name : String
    getter kind : TypeKind
    getter doc : String?
    property visibility : String = "public"
    property origin : String? = nil
    getter annotations = {} of String => AnnotationInfo
    getter ivar_annotations = {} of String => Hash(String, AnnotationInfo)
    getter methods = [] of MethodInfo
    getter subtypes = [] of String
    getter parent_types = [] of String
    getter location : Crystal::Location?
    getter name_location : Crystal::Location?
    getter ivars = {} of String => Array(String)
    getter class_vars = {} of String => Array(String)
    # `delegate foo, bar, to: @array` — macro-generated passthrough
    # methods: method name -> delegate target expression (`@array`). The
    # query resolves them against the target's indexed type.
    getter delegates = {} of String => String
    # `forward_missing_to @array` — every unknown method delegates.
    property forward_missing_to : String?

    def initialize(@name : String, @kind : TypeKind, @doc : String? = nil, @location : Crystal::Location? = nil, @name_location : Crystal::Location? = nil)
    end
  end

  class Index
    getter types = {} of String => TypeInfo
    getter top_level_methods = [] of MethodInfo
    getter macros = [] of MacroInfo
    property source_path : String? = nil
    property current_origin : String? = nil
    # Dirty-buffer source snapshots used to evaluate cross-file method
    # bodies without touching the stale on-disk copy.
    getter source_texts = {} of String => String
    @current_visibility : String? = nil
    @macro_expansion_guard : Set(String)? = nil
    # Word-list constants (`COLORS = %w(...)`) that `{% for name in COLORS %}`
    # loops iterate: filled while walking this index's own source.
    @constant_word_lists = {} of String => Array(String)

    # Merges several indexes into one (e.g. the project's source files).
    # A type defined in several indexes (e.g. `Crystal::ASTNode` split
    # across compiler files) keeps the union of its methods, parents,
    # subtypes and ivars instead of letting the last definition win.
    def self.merge(indexes : Array(Index)) : Index
      merged = Index.new
      indexes.each do |index|
        index.source_texts.each { |path, source| merged.source_texts[path] = source }
        index.types.each do |name, type|
          if existing = merged.types[name]?
            # Same-named private declarations in different files are
            # file-local and must not be merged together.
            if (existing.visibility != "public" || type.visibility != "public") &&
               existing.origin != type.origin
              next
            end
            type.methods.each do |method|
              if existing_index = existing.methods.index { |m| same_method?(m, method) }
                # The compiled (semantic) def often drops the block
                # restriction (`(T -> _)`); the source-derived one carries
                # the real declaration. Prefer the richer method.
                existing_restriction = existing.methods[existing_index].block_restriction
                if existing_restriction.nil? || existing_restriction.includes?('_')
                  new_restriction = method.block_restriction
                  if new_restriction && !new_restriction.includes?('_')
                    existing.methods[existing_index] = method
                  end
                end
                # The semantic def also drops typed return types on free-var
                # methods (`group_by` keeps `(T -> U)` but loses
                # `Hash(U, Array(T))`): the source declaration wins.
                if existing.methods[existing_index].return_type.nil? && method.return_type
                  existing.methods[existing_index] = method
                end
                # The compiler expands splat arguments when it specializes a
                # method (`push(*values)` becomes `push(value : Int32)`): the
                # signature a user wrote is the useful one.
                existing_method = existing.methods[existing_index]
                if method.args.any?(&.splat) && existing_method.args.none?(&.splat)
                  existing.methods[existing_index] = method
                elsif method.double_splat && existing_method.double_splat.nil?
                  existing.methods[existing_index] = method
                end
              else
                existing.methods << method
              end
            end
            type.parent_types.each { |p| existing.parent_types << p unless existing.parent_types.includes?(p) }
            type.subtypes.each { |s| existing.subtypes << s unless existing.subtypes.includes?(s) }
            type.ivars.each { |k, v| (existing.ivars[k] ||= [] of String).concat(v).uniq! }
            type.class_vars.each { |k, v| (existing.class_vars[k] ||= [] of String).concat(v).uniq! }
            type.delegates.each { |k, v| existing.delegates[k] = v unless existing.delegates.has_key?(k) }
            existing.forward_missing_to ||= type.forward_missing_to
          else
            merged.types[name] = type
          end
        end
        merged.top_level_methods.concat(index.top_level_methods)
        index.macros.each do |macro_info|
          next if merged.macros.any? { |existing| existing.name == macro_info.name && existing.owner == macro_info.owner && existing.location == macro_info.location }
          merged.macros << macro_info
        end
      end
      merged
    end

    # True when two method infos share the same name, owner and signature,
    # so an overlay redefinition can be matched against an indexed one.
    # The location is deliberately not compared: a same-signature method
    # from a newer source wins when its location differs.
    def self.same_method?(left : MethodInfo, right : MethodInfo) : Bool
      left.name == right.name &&
        left.owner == right.owner &&
        left.class_method == right.class_method &&
        left.macro == right.macro &&
        left.args.map(&.restriction) == right.args.map(&.restriction) &&
        left.block_arg.nil? == right.block_arg.nil? &&
        left.block_restriction == right.block_restriction &&
        left.double_splat.nil? == right.double_splat.nil?
    end

    def self.from_program(program : Crystal::Program) : self
      new.tap do |index|
        program.types.each_value do |type|
          index.index_type(type)
        end

        if defs = program.defs
          defs.each_value do |items|
            items.each do |item|
              index.top_level_methods << index.method_info_for(item.def, owner: "::")
            end
          end
        end
      end
    end

    def self.from_source(source : String, filename : String? = nil, *, follow_requires : Bool = true, track_origin : Bool = true, visited : Set(String)? = nil) : self?
      parser = Crystal::Parser.new(source)
      parser.wants_doc = true
      # The parser defaults locations to an empty filename: leave it alone
      # unless a real one is given, so same-source locations stay comparable.
      parser.filename = filename if filename
      ast = parser.parse

      file_key = filename ? File.expand_path(filename) : nil
      seen = visited || Set(String).new
      seen << file_key if file_key

      new.tap do |index|
        index.source_path = file_key if track_origin
        index.current_origin = track_origin ? file_key : nil
        index.index_syntax_node(ast)
        index.resolve_documentation_directives
        index.stamp_origin(file_key) if track_origin
        index.current_origin = nil
        if follow_requires && file_key
          index.merge_required_files(ast, File.dirname(file_key), seen)
        end
      end
    rescue Crystal::SyntaxException
      nil
    end

    protected def stamp_origin(file_key : String?)
      return unless file_key
      @types.each_value do |type|
        type.origin ||= file_key
        type.methods.each_with_index do |method, index|
          next if method.origin
          type.methods[index] = method_with_origin(method, file_key)
        end
      end
      @top_level_methods.each_with_index do |method, index|
        next if method.origin
        @top_level_methods[index] = method_with_origin(method, file_key)
      end
      @macros.each_with_index do |macro_info, index|
        next if macro_info.origin
        @macros[index] = MacroInfo.new(
          name: macro_info.name,
          owner: macro_info.owner,
          node: macro_info.node,
          namespace: macro_info.namespace,
          origin: file_key,
          visibility: macro_info.visibility,
          location: macro_info.location,
          name_location: macro_info.name_location,
          doc: macro_info.doc,
        )
      end
    end

    private def method_with_origin(method : MethodInfo, origin : String?) : MethodInfo
      MethodInfo.new(
        name: method.name,
        owner: method.owner,
        args: method.args,
        return_type: method.return_type,
        class_method: method.class_method,
        macro: method.macro,
        doc: method.doc,
        location: method.location,
        name_location: method.name_location,
        name_size: method.name_size,
        free_vars: method.free_vars,
        block_restriction: method.block_restriction,
        double_splat: method.double_splat,
        block_arg: method.block_arg,
        visibility: method.visibility,
        origin: origin,
      )
    end

    protected def merge_required_files(ast : Crystal::ASTNode, base_dir : String, visited : Set(String))
      requires = [] of String
      finder = RequireCollector.new
      ast.accept(finder)
      finder.names.each do |name|
        next unless name.starts_with?("./") || name.starts_with?("../")
        pattern = File.expand_path(name, base_dir)
        if pattern.ends_with?("/**")
          requires.concat(Dir.glob(pattern[0...-3] + "/**/*.cr").sort)
        elsif pattern.ends_with?("/*")
          requires.concat(Dir.glob(pattern[0...-2] + "/*.cr").sort)
        else
          path = pattern.ends_with?(".cr") ? pattern : "#{pattern}.cr"
          requires << path if File.file?(path)
        end
      end

      requires.each do |path|
        expanded = File.expand_path(path)
        next if visited.includes?(expanded)
        visited << expanded
        begin
          source = File.read(expanded)
        rescue
          next
        end
        child = Index.from_source(source, expanded, follow_requires: true, visited: visited)
        next unless child
        merged = Index.merge([self, child])
        @types.clear
        child.types.each { |name, type| @types[name] = type }
        merged.types.each { |name, type| @types[name] = type }
        @top_level_methods.clear
        merged.top_level_methods.each { |method| @top_level_methods << method }
      end
    end

    class RequireCollector < Crystal::Visitor
      getter names = [] of String

      def visit(node : Crystal::Require)
        @names << node.string
        false
      end

      def visit(node : Crystal::ASTNode)
        true
      end
    end

    private def current_visibility : String
      @current_visibility || "public"
    end

    # Lightweight query surface used by MacroEngine during index-time
    # expansion (mirrors the corresponding Query methods).
    def find_type_info(name : String) : TypeInfo?
      types[name]? || generic_candidate_type(name)
    end

    private def generic_candidate_type(name : String) : TypeInfo?
      base = name.split('(').first
      return unless base
      candidate = types.keys.find { |key| key.starts_with?("#{base}(") }
      candidate ? types[candidate]? : nil
    end

    def type_accepts?(actual : String, expected : String) : Bool
      return true if actual == expected
      visited = Set(String).new
      queue = [actual]
      until queue.empty?
        current = queue.shift
        next unless visited.add?(current)
        info = types[current]? || generic_candidate_type(current)
        next unless info
        info.parent_types.each do |parent|
          return true if parent == expected || parent.split('(').first == expected.split('(').first
          queue << parent
        end
      end
      false
    end

    def macros_named(name : String) : Array(MacroInfo)
      @macros.select(&.name.==(name))
    end

    def current_source_path : String?
      source_path
    end

    protected def index_syntax_node(node : Crystal::ASTNode, namespace : String? = nil)
      case node
      when Crystal::Expressions
        pending = [] of Crystal::Annotation
        node.expressions.each do |expression|
          if expression.is_a?(Crystal::Annotation)
            pending << expression
            next
          end
          index_syntax_node(expression, namespace)
          apply_annotations(pending, expression, namespace, nil) unless pending.empty?
          pending.clear
        end
      when Crystal::Assign
        # `COLORS = %w(...)` — a top-level word-list constant that macro
        # loops iterate (`{% for name in COLORS %}`).
        index_constant_word_list(node)
        index_constant(node, namespace)
      when Crystal::VisibilityModifier
        if assign = node.exp.as?(Crystal::Assign)
          index_constant_word_list(assign)
          index_constant(assign, namespace, visibility: "private")
        end
        previous_visibility = @current_visibility
        @current_visibility = "private"
        begin
          index_syntax_node(node.exp, namespace)
        ensure
          @current_visibility = previous_visibility
        end
      when Crystal::ClassDef
        type_name = qualify_type_name(generic_type_name(node.name, node.type_vars, node.splat_index), namespace)
        type_info = (@types[type_name] ||= TypeInfo.new(type_name, node.struct? ? TypeKind::Struct : TypeKind::Class, node.doc, node.location, node.name_location))
        type_info.visibility = current_visibility
        type_info.origin ||= current_origin
        superclass_for_hook : String? = nil
        if superclass = node.superclass
          superclass_name = superclass.to_s
          superclass_for_hook = superclass_name
          type_info.parent_types << superclass_name unless type_info.parent_types.includes?(superclass_name)
        elsif node.struct?
          # A struct without a superclass implicitly extends Struct
          # (and thus Reference/Object): record it so `try`,
          # `not_nil!`, ... resolve on structs.
          type_info.parent_types << "Struct" unless type_info.parent_types.includes?("Struct")
        else
          # A class without a superclass implicitly extends Reference (and
          # thus Object): record it so Object's methods (`not_nil!`, `try`,
          # ...) resolve on every class.
          type_info.parent_types << "Reference" unless type_info.parent_types.includes?("Reference")
        end
        index_syntax_type_body(type_info, node.body, type_name)
        resolve_untyped_accessor_returns(type_info)
        # `new` is compiler-synthesized from `initialize`: synthesize a
        # class method so `Class.` completion and hovers offer it.
        index_new_method(type_info, type_name)
        if superclass_name = superclass_for_hook
          expand_hook_for("inherited", superclass_name, type_info, type_name)
        end
        expand_hook_for("finished", type_name, type_info, type_name)
      when Crystal::ModuleDef
        type_name = qualify_type_name(generic_type_name(node.name, node.type_vars, node.splat_index), namespace)
        type_info = (@types[type_name] ||= TypeInfo.new(type_name, TypeKind::Module, node.doc, node.location, node.name_location))
        type_info.visibility = current_visibility
        type_info.origin ||= current_origin
        index_syntax_type_body(type_info, node.body, type_name)
        resolve_untyped_accessor_returns(type_info)
        expand_hook_for("finished", type_name, type_info, type_name)
      when Crystal::EnumDef
        index_enum(node, namespace)
      when Crystal::LibDef
        index_lib_def(node, namespace)
      when Crystal::MacroIf
        index_macro_if_branches(node, namespace)
      when Crystal::AnnotationDef
        type_name = qualify_type_name(node.name.to_s, namespace)
        @types[type_name] ||= TypeInfo.new(type_name, TypeKind::Annotation, node.doc, node.location, node.name_location)
      when Crystal::Alias
        # An alias is a first-class type name: methods resolve through the
        # aliased type (its parent), so `Alias.` completes like the target.
        type_name = qualify_type_name(node.name.to_s, namespace)
        name_location = node.name.location || node.name_location || node.location
        type_info = (@types[type_name] ||= TypeInfo.new(type_name, TypeKind::Alias, node.doc, node.location, name_location))
        aliased_name = node.value.to_s
        type_info.parent_types << aliased_name unless type_info.parent_types.includes?(aliased_name)
      when Crystal::Def
        return if node.receiver
        @top_level_methods << method_info_for(node, owner: "::")
      when Crystal::FunDef
        fun_info = fun_method_info(node, "::")
        @top_level_methods << MethodInfo.new(
          name: fun_info.name,
          owner: "::",
          args: fun_info.args,
          return_type: fun_info.return_type,
          class_method: false,
          macro: false,
          doc: fun_info.doc,
          location: fun_info.location,
          name_location: fun_info.name_location,
          name_size: fun_info.name_size,
        )
      when Crystal::Macro
        @macros << MacroInfo.new(
          name: node.name,
          owner: "::",
          node: node,
          namespace: namespace,
          origin: current_origin,
          visibility: current_visibility,
          location: node.location,
          name_location: node.name_location || node.location,
          doc: node.doc,
        )
        @top_level_methods << method_info_for(node, owner: "::", is_macro: true)
        # `macro finished` bodies (the LSP shard's request classes)
        # expand at compile time into real classes under the current
        # namespace. The body is raw macro text (MacroLiterals):
        # re-parse each literal and index whatever parses cleanly, so
        # those classes and their accessors (`property params`) resolve
        # before the first compile.
        index_macro_body(node.body, namespace)
      when Crystal::Call
        # A top-level `record Foo, ...` or macro call parses as a call.
        index_record_call(node, namespace)
        expand_top_level_macro_call(node, namespace)
      end
    end

    private def expand_top_level_macro_call(call : Crystal::Call, namespace : String?)
      return if call.obj
      return if call.name.in?("record", "delegate", "forward_missing_to")
      candidates = @macros.select do |macro_info|
        macro_info.name == call.name && (macro_info.owner == "::" || (namespace && macro_info.owner == namespace))
      end
      return if candidates.empty?
      macro_info = MacroEngine.find_matching_macro(candidates, call)
      return unless macro_info
      guard_macro_expansion(macro_info, call, nil, namespace) do
        code = MacroEngine.expand_macro(macro_info, call, self, namespace)
        expanded = Crystal::Parser.new(code).parse
        index_syntax_node(expanded, namespace)
      end
    end

    private def expand_type_macro_call(call : Crystal::Call, type_info : TypeInfo, type_name : String)
      return if call.obj
      return if call.name.in?("record", "delegate", "forward_missing_to")
      return if ACCESSOR_MACROS.includes?(call.name.to_s)
      candidates = @macros.select do |macro_info|
        macro_info.name == call.name && (macro_info.owner == "::" || macro_info.owner == type_name || ((ns = macro_info.namespace) ? type_name.starts_with?(ns + "::") : false))
      end
      return if candidates.empty?
      macro_info = MacroEngine.find_matching_macro(candidates, call)
      return unless macro_info
      guard_macro_expansion(macro_info, call, type_info, type_name) do
        code = MacroEngine.expand_macro(macro_info, call, self, type_name)
        expanded = Crystal::Parser.new(code).parse
        index_syntax_type_body(type_info, expanded, type_name)
      end
    end

    private def guard_macro_expansion(macro_info : MacroInfo, call : Crystal::Call, type_info : TypeInfo?, type_name : String?, &)
      key = "#{macro_info.name}@#{call.location.try(&.line_number)}:#{call.location.try(&.column_number)}:#{type_name}"
      guard = (@macro_expansion_guard ||= Set(String).new)
      return if guard.includes?(key)
      guard << key
      begin
        yield
      rescue Crystal::SyntaxException
        # An expansion that cannot parse on its own is skipped.
      ensure
        guard.delete(key)
      end
    end

    private def expand_hook_for(hook_name : String, source_owner : String, type_info : TypeInfo, type_name : String, method_node : Crystal::Def? = nil)
      source_name = source_owner.split("::").last
      candidates = @macros.select do |macro_info|
        macro_info.name == hook_name &&
          (macro_info.owner == source_owner || macro_info.owner.split("::").last == source_name ||
            (!macro_info.namespace.nil? && macro_info.namespace.try(&.split("::").last) == source_name))
      end
      return if candidates.empty?
      guard = (@macro_expansion_guard ||= Set(String).new)
      candidates.each do |macro_info|
        key = "hook:#{hook_name}:#{macro_info.location.try(&.line_number)}:#{type_name}:#{method_node.try(&.name)}"
        next if guard.includes?(key)
        guard << key
        begin
          code = MacroEngine.expand_hook(macro_info, self, type_name, method_node)
          next if code.strip.empty?
          expanded = Crystal::Parser.new(code).parse
          index_syntax_type_body(type_info, expanded, type_name)
        rescue Crystal::SyntaxException
          # skip unparseable hook expansion
        ensure
          guard.delete(key)
        end
      end
    end

    private def expand_method_hooks(type_info : TypeInfo, type_name : String, method_node : Crystal::Def)
      expand_hook_for("method_added", type_name, type_info, type_name, method_node)
    end

    protected def index_macro_body(node : Crystal::ASTNode, namespace : String?)
      return unless node.is_a?(Crystal::Expressions)
      # The macro body parses as a sequence of MacroLiterals whose
      # boundaries do not align with the code's own structure (a
      # `class ... end` may span several literals): concatenate the raw
      # text and parse it as one unit.
      text = String.build do |io|
        node.expressions.each do |expression|
          io << expression.value if expression.is_a?(Crystal::MacroLiteral)
        end
      end
      return if text.strip.empty?
      reparsed = Crystal::Parser.new(text).parse
      index_syntax_node(reparsed, namespace)
    rescue Crystal::SyntaxException
      # Spliced interpolations (`{{ ... }}`) may not parse on their
      # own: skip macros that do not parse cleanly.
    end

    private def index_constant(node : Crystal::Assign, namespace : String?, *, visibility = "public")
      target = node.target
      return unless target.is_a?(Crystal::Path)
      name = qualify_type_name(target.to_s, namespace)
      value_type = syntax_value_type_name(node.value, namespace)
      info = (@types[name] ||= TypeInfo.new(name, TypeKind::Constant, node.doc, node.location, target.location || node.location))
      info.visibility = visibility == "public" ? current_visibility : visibility
      info.origin ||= current_origin
      if value_type && !value_type.empty? && !info.parent_types.includes?(value_type)
        info.parent_types << value_type
      end
    end

    # Top-level `{% if flag? ... %}` branches are raw macro text; parse and
    # index each branch so platform-selected constants exist in the index.
    protected def index_macro_if_branches(node : Crystal::MacroIf, namespace : String?)
      [node.then, node.else].each do |branch|
        next unless branch
        if branch.is_a?(Crystal::MacroIf)
          index_macro_if_branches(branch, namespace)
          next
        end
        text = macro_branch_source(branch)
        next unless text
        begin
          index_syntax_node(Crystal::Parser.new(text).parse, namespace)
        rescue Crystal::SyntaxException
          # Spliced interpolation: skip the branch.
        end
      end
    end

    private def macro_branch_source(branch : Crystal::ASTNode) : String?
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
        end
      end
      text.strip.empty? ? nil : text
    end

    private def index_enum(node : Crystal::EnumDef, namespace : String?)
      type_name = qualify_type_name(node.name.to_s, namespace)
      type_info = (@types[type_name] ||= TypeInfo.new(type_name, TypeKind::Enum, node.doc, node.location, node.name.location || node.location))
      type_info.visibility = current_visibility
      type_info.origin ||= current_origin
      type_info.parent_types << "Enum" unless type_info.parent_types.includes?("Enum")

      base_type = node.base_type.try(&.to_s) || "Int32"
      node.members.each do |member|
        member_name = case member
                      when Crystal::Arg
                        member.name
                      when Crystal::Path
                        member.to_s
                      when Crystal::Assign
                        member.target.is_a?(Crystal::Path) ? member.target.to_s : nil
                      end
        next unless member_name
        type_info.subtypes << member_name unless type_info.subtypes.includes?(member_name)

        member_full = "#{type_name}::#{member_name}"
        member_location = member.location
        member_info = (@types[member_full] ||= TypeInfo.new(member_full, TypeKind::Constant, nil, member_location, member_location))
        member_info.parent_types << type_name unless member_info.parent_types.includes?(type_name)

        predicate = "#{member_name.underscore}?"
        next if type_info.methods.any? { |m| m.name == predicate }
        type_info.methods << MethodInfo.new(
          name: predicate,
          owner: type_name,
          args: [] of ArgInfo,
          return_type: "Bool",
        )
      end

      unless type_info.methods.any? { |m| m.name == "value" && m.args.empty? }
        type_info.methods << MethodInfo.new(name: "value", owner: type_name, args: [] of ArgInfo, return_type: base_type)
      end
      unless type_info.methods.any? { |m| m.name == "includes?" }
        type_info.methods << MethodInfo.new(name: "includes?", owner: type_name, args: [ArgInfo.new("other", type_name)], return_type: "Bool")
      end
      unless type_info.methods.any? { |m| m.name == "|" }
        type_info.methods << MethodInfo.new(name: "|", owner: type_name, args: [ArgInfo.new("other", type_name)], return_type: type_name)
      end
    end

    private def index_lib_def(node : Crystal::LibDef, namespace : String?)
      lib_name = qualify_type_name(node.name.to_s, namespace)
      lib_info = (@types[lib_name] ||= TypeInfo.new(lib_name, TypeKind::Lib, node.doc, node.location, node.name_location))
      body = node.body
      expressions = case body
                    when Crystal::Expressions then body.expressions
                    else                           [body]
                    end
      expressions.each do |expression|
        case expression
        when Crystal::FunDef
          lib_info.methods << fun_method_info(expression, lib_name)
        when Crystal::ExternalVar
          lib_info.methods << MethodInfo.new(
            name: expression.name,
            owner: lib_name,
            args: [] of ArgInfo,
            return_type: expression.type_spec.to_s,
            class_method: true,
            doc: expression.doc,
            location: expression.location,
            name_location: expression.location,
            name_size: expression.name.size,
          )
        when Crystal::TypeDef
          alias_name = "#{lib_name}::#{expression.name}"
          alias_info = (@types[alias_name] ||= TypeInfo.new(alias_name, TypeKind::Alias, expression.doc, expression.location, expression.name_location || expression.location))
          aliased_name = expression.type_spec.to_s
          alias_info.parent_types << aliased_name unless alias_info.parent_types.includes?(aliased_name)
        when Crystal::Alias
          alias_name = "#{lib_name}::#{expression.name}"
          alias_info = (@types[alias_name] ||= TypeInfo.new(alias_name, TypeKind::Alias, expression.doc, expression.location, expression.name.location || expression.location))
          aliased_name = expression.value.to_s
          alias_info.parent_types << aliased_name unless alias_info.parent_types.includes?(aliased_name)
        when Crystal::CStructOrUnionDef
          index_c_struct(expression, lib_name)
        when Crystal::EnumDef
          index_enum(expression, lib_name)
        when Crystal::Assign
          index_constant(expression, lib_name)
        end
      end
    end

    private def fun_method_info(node : Crystal::FunDef, lib_name : String)
      args = node.args.map_with_index do |arg, _index|
        ArgInfo.new(
          name: arg.name.to_s,
          restriction: arg.restriction.try(&.to_s),
          external_name: arg.external_name,
          has_default: !arg.default_value.nil?,
        )
      end
      if node.varargs?
        args << ArgInfo.new(name: "__varargs", restriction: nil, splat: true)
      end
      MethodInfo.new(
        name: node.name,
        owner: lib_name,
        args: args,
        return_type: node.return_type.try(&.to_s),
        class_method: true,
        doc: node.doc,
        location: node.location,
        name_location: node.name_location || node.location,
        name_size: node.name.size,
      )
    end

    private def index_c_struct(node : Crystal::CStructOrUnionDef, lib_name : String)
      type_name = "#{lib_name}::#{node.name}"
      type_info = (@types[type_name] ||= TypeInfo.new(type_name, TypeKind::Struct, node.doc, node.location, node.location))
      type_info.parent_types << "Struct" unless type_info.parent_types.includes?("Struct")
      body = node.body
      expressions = case body
                    when Crystal::Expressions then body.expressions
                    else                           [body]
                    end
      expressions.each do |expression|
        next unless expression.is_a?(Crystal::TypeDeclaration)
        declared_type = expression.declared_type.try(&.to_s)
        if dt = declared_type
          resolved_name = "#{lib_name}::#{dt}"
          if alias_info = @types[resolved_name]?
            if alias_info.kind == TypeKind::Alias && (parent = alias_info.parent_types.first?)
              declared_type = parent
            end
          end
        end
        vars = case var = expression.var
               when Crystal::Var then [var.name]
               when Crystal::Expressions
                 var.expressions.compact_map { |exp| exp.as?(Crystal::Var).try(&.name) }
               else
                 [] of String
               end
        vars.each do |field_name|
          next if type_info.methods.any? { |m| m.name == field_name && !m.class_method }
          type_info.methods << MethodInfo.new(
            name: field_name,
            owner: type_name,
            args: [] of ArgInfo,
            return_type: declared_type,
            class_method: false,
            doc: nil,
            location: expression.location,
            name_location: expression.var.location,
            name_size: field_name.size,
          )
        end
      end
      unless type_info.methods.any? { |m| m.name == "new" && m.class_method }
        type_info.methods << MethodInfo.new(
          name: "new",
          owner: type_name,
          args: [] of ArgInfo,
          return_type: type_name,
          class_method: true,
        )
      end
    end

    # Macro control-flow branches (`{% if ... %}` / `{% for ... %}`)
    # parse as raw MacroLiteral text: re-parse it and index it as
    # type-body code, so class vars, ivars and defs inside the branch
    # resolve before the first compile.
    protected def index_macro_branch(node : Crystal::ASTNode, type_info : TypeInfo, type_name : String)
      text = String.build do |io|
        case node
        when Crystal::Expressions
          node.expressions.each do |expression|
            io << expression.value if expression.is_a?(Crystal::MacroLiteral)
          end
        when Crystal::MacroLiteral
          io << node.value
        end
      end
      return if text.strip.empty?
      reparsed = Crystal::Parser.new(text).parse
      index_syntax_type_body(type_info, reparsed, type_name)
    rescue Crystal::SyntaxException
      # Spliced interpolations may not parse on their own: skip.
    end

    # `{% for name in %w(...) %}` loops over literal word lists generate
    # one body per iteration (`class {{name.id}}; include ExpandableNode; end`):
    # expand the interpolation per word and index each generated body, so
    # loop-generated reopenings merge into the real types (the raw body
    # cannot re-parse with the interpolation intact).
    protected def index_macro_for(node : Crystal::MacroFor, type_info : TypeInfo, type_name : String)
      words = macro_for_words(node.exp)
      if words.empty?
        index_macro_branch(node.body, type_info, type_name)
        return
      end

      text = String.build do |io|
        node.body.try do |body|
          case body
          when Crystal::Expressions
            body.expressions.each do |expression|
              case expression
              when Crystal::MacroLiteral
                io << expression.value
              when Crystal::MacroExpression
                # `{{ name.id }}` interpolates the loop variable: keep the
                # marker text so the per-word expansion below can replace it.
                io << expression.to_s
              end
            end
          when Crystal::MacroLiteral
            io << body.value
          end
        end
      end
      return if text.strip.empty?

      # Single-variable loops (`{% for name in %w(...) %}`) interpolate
      # `{{name.id}}`; multi-variable loops (a `%w` of pairs) fall back to
      # the raw reparse below.
      if (loop_var = node.vars.first?) && node.vars.size == 1
        interpolation = /\{\{\s*#{Regex.escape(loop_var.name)}\.id\s*\}\}/
        # `{{name.camelcase.id}}` (e.g. `ColorANSI::{{name.camelcase.id}}`)
        # and `{{mode.underscore.id}}` (enum member loops): the reparse
        # would otherwise throw on the macro expression and skip the loop.
        camelcase_interpolation = /\{\{\s*#{Regex.escape(loop_var.name)}\.camelcase\.id\s*\}\}/
        underscore_interpolation = /\{\{\s*#{Regex.escape(loop_var.name)}\.underscore\.id\s*\}\}/
        words.each do |word|
          expanded = text
            .gsub(interpolation, word)
            .gsub(camelcase_interpolation, word.camelcase)
            .gsub(underscore_interpolation, word.underscore)
          reparsed = Crystal::Parser.new(expanded).parse
          index_syntax_type_body(type_info, reparsed, type_name)
        end
        return
      end

      index_macro_branch(node.body, type_info, type_name)
    rescue Crystal::SyntaxException
      # An iteration may not parse on its own: skip the loop.
    end

    # The word list of `{% for x in %w(a b c) %}`: parses as an array
    # literal of strings, or as raw macro text in macro context. The
    # collection may also name a constant (`{% for name in COLORS %}`)
    # whose `%w(...)` value was registered by index_constant_word_list.
    private def macro_for_words(node : Crystal::ASTNode?) : Array(String)
      return [] of String unless node
      case node
      when Crystal::ArrayLiteral
        node.elements.compact_map { |element| element.as?(Crystal::StringLiteral).try(&.value) }
      when Crystal::MacroLiteral
        if match = node.value.match(/^\s*%w\(([^)]*)\)/)
          match[1].split
        elsif words = @constant_word_lists[node.value.strip]?
          words
        else
          [] of String
        end
      when Crystal::Path
        @constant_word_lists[node.to_s]? || [] of String
      when Crystal::Call
        # `{% for mode in Mode.constants.reject {...} %}` — the enum's
        # member names (recorded as subtypes by index_syntax_node) are the
        # words; the stdlib's All/None sentinels never appear as members.
        collection = node
        collection = collection.obj if collection.name == "reject" && collection.obj
        if collection.is_a?(Crystal::Call) && collection.name == "constants"
          if enum_path = collection.obj.as?(Crystal::Path)
            enum_name = @types.keys.find { |key| key == enum_path.to_s || key.ends_with?("::#{enum_path}") }
            if enum_name && (enum_type = @types[enum_name]?)
              return enum_type.subtypes
            end
          end
        end
        [] of String
      else
        [] of String
      end
    end

    # `COLORS = %w(default red ...)` — records the word list under the
    # constant name so `{% for name in COLORS %}` loops (the stdlib's
    # Colorize styles, terminal ANSI names, ...) expand per word.
    private def index_constant_word_list(node : Crystal::Assign)
      return unless node.target.is_a?(Crystal::Path)
      words = case value = node.value
              when Crystal::ArrayLiteral
                value.elements.compact_map { |element| element.as?(Crystal::StringLiteral).try(&.value) }
              when Crystal::MacroLiteral
                value.value.match(/^\s*%w\(([^)]*)\)/).try(&.[1].split) || [] of String
              else
                [] of String
              end
      @constant_word_lists[node.target.to_s] = words unless words.empty?
    end

    protected def index_syntax_type_body(type_info : TypeInfo, node : Crystal::ASTNode, type_name : String)
      case node
      when Crystal::Expressions
        pending = [] of Crystal::Annotation
        node.expressions.each do |expression|
          if expression.is_a?(Crystal::Annotation)
            pending << expression
            next
          end
          index_type_body_expression(expression, type_info, type_name)
          apply_annotations(pending, expression, type_name, type_info) unless pending.empty?
          pending.clear
        end
      when Crystal::Def
        type_info.methods << method_info_for(node, owner: type_name, class_method: !node.receiver.nil?)
        index_ivar_assignments(node.body, type_info)
        index_shorthand_ivar_args(node, type_info)
        expand_method_hooks(type_info, type_name, node)
      when Crystal::VisibilityModifier
        if inner_def = node.exp.as?(Crystal::Def)
          type_info.methods << method_with_visibility(method_info_for(inner_def, owner: type_name, class_method: !inner_def.receiver.nil?), "private")
          index_ivar_assignments(inner_def.body, type_info)
          index_shorthand_ivar_args(inner_def, type_info)
        elsif assign = node.exp.as?(Crystal::Assign)
          index_constant(assign, type_name, visibility: "private")
        elsif inner_enum = node.exp.as?(Crystal::EnumDef)
          index_enum(inner_enum, type_name)
        elsif inner_macro = node.exp.as?(Crystal::Macro)
          register_type_macro(inner_macro, type_info, type_name, "private")
        end
      when Crystal::ClassDef, Crystal::ModuleDef, Crystal::EnumDef, Crystal::AnnotationDef
        # A body consisting of a single nested type is not wrapped in Expressions.
        index_nested_type(node, type_info, type_name)
      when Crystal::Call
        # A body consisting of a single accessor macro call.
        index_accessor_call(node, type_info, type_name)
        index_record_call(node, type_name)
        index_delegate_call(node, type_info)
        expand_type_macro_call(node, type_info, type_name)
      when Crystal::Alias
        index_alias(node, type_name)
      when Crystal::Include, Crystal::Extend
        index_include(node, type_info, type_name)
      when Crystal::Macro
        register_type_macro(node, type_info, type_name, current_visibility)
        # A body consisting of a single `macro finished` block.
        index_macro_body(node.body, type_name)
      when Crystal::MacroIf
        # A body consisting of a single `{% if %}` branch.
        index_macro_branch(node.then, type_info, type_name)
        node.else.try { |e| index_macro_branch(e, type_info, type_name) }
      when Crystal::MacroFor
        # A body consisting of a single `{% for %}` loop.
        index_macro_for(node, type_info, type_name)
      when Crystal::TypeDeclaration
        index_ivar_declaration(node, type_info)
      when Crystal::Assign
        index_ivar_assignment(node, type_info)
        if node.target.is_a?(Crystal::Path)
          index_constant(node, type_name)
        end
      end
    end

    private def index_type_body_expression(expression : Crystal::ASTNode, type_info : TypeInfo, type_name : String)
      case expression
      when Crystal::Def
        type_info.methods << method_info_for(expression, owner: type_name, class_method: !expression.receiver.nil?)
        index_ivar_assignments(expression.body, type_info)
        index_shorthand_ivar_args(expression, type_info)
        expand_method_hooks(type_info, type_name, expression)
      when Crystal::VisibilityModifier
        if inner_def = expression.exp.as?(Crystal::Def)
          type_info.methods << method_with_visibility(method_info_for(inner_def, owner: type_name, class_method: !inner_def.receiver.nil?), "private")
          index_ivar_assignments(inner_def.body, type_info)
          index_shorthand_ivar_args(inner_def, type_info)
          expand_method_hooks(type_info, type_name, inner_def)
        elsif assign = expression.exp.as?(Crystal::Assign)
          index_constant_word_list(assign)
          index_constant(assign, type_name, visibility: "private")
        elsif inner_enum = expression.exp.as?(Crystal::EnumDef)
          index_enum(inner_enum, type_name)
        elsif inner_macro = expression.exp.as?(Crystal::Macro)
          register_type_macro(inner_macro, type_info, type_name, "private")
        end
      when Crystal::ClassDef, Crystal::ModuleDef, Crystal::EnumDef, Crystal::AnnotationDef
        index_nested_type(expression, type_info, type_name)
      when Crystal::Call
        index_accessor_call(expression, type_info, type_name)
        index_record_call(expression, type_name)
        index_delegate_call(expression, type_info)
        expand_type_macro_call(expression, type_info, type_name)
      when Crystal::Alias
        index_alias(expression, type_name)
      when Crystal::Include, Crystal::Extend
        index_include(expression, type_info, type_name)
      when Crystal::Macro
        register_type_macro(expression, type_info, type_name, current_visibility)
        index_macro_body(expression.body, type_name)
      when Crystal::TypeDeclaration
        index_ivar_declaration(expression, type_info)
      when Crystal::Assign
        index_ivar_assignment(expression, type_info)
        if expression.target.is_a?(Crystal::Path)
          index_constant(expression, type_name)
        end
      when Crystal::MacroIf
        index_macro_branch(expression.then, type_info, type_name)
        expression.else.try { |e| index_macro_branch(e, type_info, type_name) }
      when Crystal::MacroFor
        index_macro_for(expression, type_info, type_name)
      end
    end

    private def register_type_macro(node : Crystal::Macro, type_info : TypeInfo, type_name : String, visibility : String)
      macro_info = MacroInfo.new(
        name: node.name,
        owner: type_name,
        node: node,
        namespace: type_name,
        origin: current_origin,
        visibility: visibility,
        location: node.location,
        name_location: node.name_location || node.location,
        doc: node.doc,
      )
      @macros << macro_info
      type_info.methods << method_with_visibility(method_info_for(node, owner: type_name, is_macro: true), visibility)
    end

    private def apply_annotations(annotations : Array(Crystal::Annotation), target : Crystal::ASTNode, namespace : String?, type_info : TypeInfo?)
      annotations.each do |anno|
        info = annotation_info(anno)
        case target
        when Crystal::ClassDef, Crystal::ModuleDef, Crystal::EnumDef, Crystal::LibDef, Crystal::Alias, Crystal::AnnotationDef
          target_name = target.responds_to?(:name) ? qualify_type_name(target.name.to_s, namespace) : nil
          if target_name && (info_type = @types[target_name]?)
            info_type.annotations[anno.path.to_s] = info
          end
        when Crystal::TypeDeclaration
          info_type = type_info || (namespace ? @types[namespace]? : nil)
          if info_type
            if var = target.var
              if var.is_a?(Crystal::InstanceVar) || var.is_a?(Crystal::ClassVar)
                (info_type.ivar_annotations[var.name] ||= {} of String => AnnotationInfo)[anno.path.to_s] = info
              end
            end
          end
        when Crystal::Def
          owner_info = type_info || (namespace ? @types[namespace]? : nil)
          method_name = target.name.to_s
          method_location = target.location
          if owner_info
            owner_info.methods.each_with_index do |method, index|
              next unless method.name == method_name && method.location.try(&.line_number) == method_location.try(&.line_number)
              if anno.path.to_s == "Deprecated"
                message = info.args.first? || info.named["message"]?
                if message && !message.empty?
                  doc = method.doc
                  new_doc = doc ? "#{doc}\n#{unquote_annotation_arg(message)}" : unquote_annotation_arg(message)
                  owner_info.methods[index] = method_with_doc(method, new_doc)
                end
              end
            end
          else
            @top_level_methods.each_with_index do |method, index|
              next unless method.name == method_name && method.location.try(&.line_number) == method_location.try(&.line_number)
              if anno.path.to_s == "Deprecated"
                message = info.args.first? || info.named["message"]?
                if message && !message.empty?
                  doc = method.doc
                  new_doc = doc ? "#{doc}\n#{unquote_annotation_arg(message)}" : unquote_annotation_arg(message)
                  @top_level_methods[index] = method_with_doc(method, new_doc)
                end
              end
            end
          end
        end
      end
    end

    private def annotation_info(anno : Crystal::Annotation) : AnnotationInfo
      args = anno.args.map(&.to_s)
      named = {} of String => String
      anno.named_args.try &.each { |named_arg| named[named_arg.name] = named_arg.value.to_s }
      AnnotationInfo.new(args: args, named: named)
    end

    private def unquote_annotation_arg(value : String) : String
      if value.size >= 2 && value.starts_with?('"') && value.ends_with?('"')
        value[1...-1]
      else
        value
      end
    end

    # Records class-level ivar declarations (`@x : T`), so receivers resolve
    # from the very first keystroke, before any compile.
    private def index_ivar_declaration(node : Crystal::TypeDeclaration, type_info : TypeInfo)
      return unless (declared_type = node.declared_type)
      case var = node.var
      when Crystal::InstanceVar
        (type_info.ivars[var.name] ||= [] of String) << declared_type.to_s
      when Crystal::ClassVar
        (type_info.class_vars[var.name] ||= [] of String) << declared_type.to_s
      end
    end

    # Records class-level ivar assignments (`@x = value`), which are the only
    # declaration form for ivars without a type restriction. `||=` counts too
    # (`@cache ||= {} of ...`).
    private def index_ivar_assignment(node : Crystal::Assign | Crystal::OpAssign, type_info : TypeInfo)
      return unless (value_type = syntax_value_type_name(node.value))
      case target = node.target
      when Crystal::InstanceVar
        (type_info.ivars[target.name] ||= [] of String) << value_type
      when Crystal::ClassVar
        (type_info.class_vars[target.name] ||= [] of String) << value_type
      end
    end

    # Best-effort type name for a class-level ivar initializer (`Mutex.new` →
    # `Mutex`, `"str"` → `String`); the query resolves it against the merged
    # index afterwards.
    private def syntax_value_type_name(node : Crystal::ASTNode, namespace : String? = nil) : String?
      case node
      when Crystal::Call
        if node.name == "new"
          return node.obj.try(&.to_s)
        end
        node.obj.try { |obj| syntax_value_type_name(obj, namespace) }
      when Crystal::Path
        raw = node.to_s
        absolute = raw.starts_with?("::")
        bare = raw.lchop("::")
        if bare =~ /\A[A-Z][A-Z0-9_]*\z/ || (raw =~ /\A[A-Z][A-Z0-9_]*::[A-Z][A-Z0-9_]*\z/)
          candidates = [] of String
          if absolute
            candidates << bare
          else
            if ns = namespace
              parts = ns.split("::")
              while parts.any?
                candidates << (parts + bare.split("::")).join("::")
                parts.pop
              end
            end
            candidates << bare
          end
          candidates.each do |candidate|
            if info = @types[candidate]?
              if info.kind == TypeKind::Constant && (parent = info.parent_types.first?)
                return parent
              end
            end
          end
        end
        raw
      when Crystal::Generic
        node.to_s
      when Crystal::StringLiteral, Crystal::StringInterpolation then "String"
      when Crystal::BoolLiteral                                 then "Bool"
      when Crystal::NumberLiteral                               then number_literal_type_name(node) || "Int32"
      when Crystal::NilLiteral                                  then "Nil"
      when Crystal::SymbolLiteral                               then "Symbol"
      when Crystal::RegexLiteral                                then "Regex"
      when Crystal::RangeLiteral
        from_type = node.from.is_a?(Crystal::Nop) ? "Nil" : (syntax_value_type_name(node.from, namespace) || "Nil")
        to_type = node.to.is_a?(Crystal::Nop) ? "Nil" : (syntax_value_type_name(node.to, namespace) || "Nil")
        "Range(#{from_type}, #{to_type})"
      when Crystal::Cast, Crystal::NilableCast
        node.to.to_s
      when Crystal::ArrayLiteral
        container = node.name.try(&.to_s)
        if of = node.of
          return "Set(#{of})" if container == "Set"
          return "Array(#{of})"
        end
        container == "Set" ? "Set" : "Array"
      when Crystal::HashLiteral
        if entry = node.of
          "Hash(#{entry.key}, #{entry.value})"
        else
          "Hash"
        end
      when Crystal::TupleLiteral
        parts = node.elements.compact_map { |element| syntax_value_type_name(element, namespace) }
        parts.empty? ? "Tuple" : "Tuple(#{parts.join(", ")})"
      when Crystal::NamedTupleLiteral then "NamedTuple"
      end
    end

    # Collects ivar assignments inside method bodies (`@x = value`), so ivars
    # initialized in a method resolve as receivers from any other method too.
    private def index_ivar_assignments(node : Crystal::ASTNode, type_info : TypeInfo)
      case node
      when Crystal::Expressions
        node.expressions.each { |expression| index_ivar_assignments(expression, type_info) }
      when Crystal::Assign, Crystal::OpAssign
        index_ivar_assignment(node, type_info)
      when Crystal::Call
        # A block-carrying call statement (`@items.each do |item| ... end`):
        # descend into the block so ivars assigned inside it are indexed.
        node.block.try { |block| index_ivar_assignments(block, type_info) }
      when Crystal::ExceptionHandler
        index_ivar_assignments(node.body, type_info)
        node.rescues.try { |rescues| rescues.each { |rescue_clause| index_ivar_assignments(rescue_clause.body, type_info) } }
        node.else.try { |else_node| index_ivar_assignments(else_node, type_info) }
      when Crystal::If
        index_ivar_assignments(node.then, type_info)
        index_ivar_assignments(node.else, type_info)
      when Crystal::Unless
        index_ivar_assignments(node.then, type_info)
        index_ivar_assignments(node.else, type_info)
      when Crystal::Case
        node.whens.each { |a_when| index_ivar_assignments(a_when.body, type_info) }
        index_ivar_assignments(node.else.not_nil!, type_info) if node.else
      when Crystal::While, Crystal::Until
        index_ivar_assignments(node.body, type_info)
      when Crystal::Block
        index_ivar_assignments(node.body, type_info)
      end
    end

    ACCESSOR_MACROS = %w[getter setter property getter? setter? property? class_getter class_setter class_property class_getter? class_setter? class_property? getter! setter! property! class_getter! class_setter! class_property!]

    # An alias (`alias Handler = Proc(...)`) inside a type or module body:
    # index it like a top-level alias so receivers of the alias resolve.
    private def index_alias(node : Crystal::Alias, type_name : String)
      alias_name = qualify_type_name(node.name.to_s, type_name)
      alias_info = (@types[alias_name] ||= TypeInfo.new(alias_name, TypeKind::Alias, node.doc, node.location, node.name.location || node.location))
      aliased_name = node.value.to_s
      alias_info.parent_types << aliased_name unless alias_info.parent_types.includes?(aliased_name)
    end

    # `include Foo` / `extend Foo` make the module's methods available on
    # the type: record it as a parent so methods_for walks into it
    # (e.g. `process_result` from `Crystal::TypedDefProcessor`).
    private def index_include(node : Crystal::Include | Crystal::Extend, type_info : TypeInfo, type_name : String)
      name = node.name.to_s
      type_info.parent_types << name unless type_info.parent_types.includes?(name)
      hook = node.is_a?(Crystal::Extend) ? "extended" : "included"
      expand_hook_for(hook, name, type_info, type_name)
    end

    # `new` is compiler-synthesized from `initialize`: synthesize a class
    # method so `Class.` completion and hovers offer it. Args come from
    # the class's own `initialize` when present, otherwise `new` is bare.
    private def index_new_method(type_info : TypeInfo, type_name : String)
      return if type_info.methods.any? { |m| m.class_method && m.name == "new" }
      initializers = type_info.methods.select { |m| !m.class_method && m.name == "initialize" }
      if initializers.empty?
        type_info.methods << MethodInfo.new(
          name: "new",
          owner: type_name,
          args: [] of ArgInfo,
          return_type: type_name,
          class_method: true,
        )
        return
      end
      initializers.each do |initialize_method|
        type_info.methods << MethodInfo.new(
          name: "new",
          owner: type_name,
          args: initialize_method.args,
          return_type: type_name,
          class_method: true,
          doc: initialize_method.doc,
          location: initialize_method.location,
          name_location: initialize_method.name_location,
          name_size: initialize_method.name_size,
        )
      end
    end

    # A `delegate` macro-expanded def is a passthrough
    # (`def shift(*args, **kwargs); @array.shift(*args, **kwargs); end`):
    # the target ivar names it so the query resolves the delegated method
    # through the target's typed methods. Requires the call name to match
    # the def name, an ivar receiver, no block, and every argument to be a
    # bare splat var — anything else is a real method body.
    private def delegate_passthrough_target(definition : Crystal::Def) : String?
      body = definition.body
      body = body.expressions.first? if body.is_a?(Crystal::Expressions) && body.expressions.size == 1
      call = body.as?(Crystal::Call)
      return unless call
      return unless call.name == definition.name.to_s
      return if call.block
      obj = call.obj
      return unless obj.is_a?(Crystal::InstanceVar)
      return unless call.args.all? do |arg|
                      # `*args` / `**options` parse as Splat/DoubleSplat wrappers around
                      # the vars (the semantic def's arg list drops the double-splat
                      # arg, so only the bareness is checked here); plain args must be
                      # bare vars matching a def arg (setter-style passthroughs).
                      case arg
                      when Crystal::Splat, Crystal::DoubleSplat
                        exp = arg.is_a?(Crystal::Splat) ? arg.exp : arg.as(Crystal::DoubleSplat).exp
                        exp.is_a?(Crystal::Var)
                      when Crystal::Var
                        definition.args.any? { |definition_arg| definition_arg.name == arg.name }
                      else
                        false
                      end
                    end
      "@#{obj.name.lchop('@')}"
    end

    # `record Foo, x : Int32, y : String` parses as a call to the `record`
    # macro: synthesize a type with the fields as getters so receivers of
    # records resolve (`Crystal::Compiler::Result#node` etc.).
    private def index_record_call(call : Crystal::Call, type_name : String?)
      return if call.obj
      return unless call.name == "record"

      first = call.args.first?
      return unless first.is_a?(Crystal::Path)

      record_name = qualify_type_name(first.to_s, type_name)
      record_info = (@types[record_name] ||= TypeInfo.new(record_name, TypeKind::Struct, call.doc, call.location, first.name_location))
      # The record macro expands into a `Struct` subclass: record the
      # implicit parent so `Object`/`Reference` methods (`try`,
      # `not_nil!`, ...) resolve on records.
      record_info.parent_types << "Struct" unless record_info.parent_types.includes?("Struct")

      fields = [] of {String, String?}
      call.args[1..].each do |arg|
        field_name = case arg
                     when Crystal::Arg
                       arg.name.to_s
                     when Crystal::TypeDeclaration
                       var = arg.var
                       var.is_a?(Crystal::Var) ? var.name : nil
                     end
        next unless field_name
        restriction = arg.is_a?(Crystal::TypeDeclaration) ? arg.declared_type.to_s : arg.as(Crystal::Arg).restriction.try(&.to_s)
        fields << {field_name, restriction}
        next if record_info.methods.any? { |m| m.name == field_name }
        record_info.methods << MethodInfo.new(
          name: field_name,
          owner: record_name,
          args: [] of ArgInfo,
          return_type: restriction,
          class_method: false,
          doc: nil,
          location: call.location,
        )
      end

      # The record macro also generates `new(field, ...)`: index it so
      # `MethodInfo.new(...)` hovers and resolves its return type.
      return if record_info.methods.any? { |m| m.name == "new" && m.class_method }
      record_info.methods << MethodInfo.new(
        name: "new",
        owner: record_name,
        args: fields.map { |name, restriction| ArgInfo.new(name, restriction) },
        return_type: record_name,
        class_method: true,
        doc: nil,
        location: call.location,
      )
    end

    # Synthesize method entries for `getter`/`setter`/`property` macro calls,
    # which the source index cannot expand without compiling.
    protected def index_accessor_call(call : Crystal::Call, type_info : TypeInfo, type_name : String)
      macro_name = call.name.to_s
      return if call.obj
      return unless ACCESSOR_MACROS.includes?(macro_name)

      class_method = macro_name.starts_with?("class_")
      base_name = macro_name.lchop("class_")
      predicate = base_name.ends_with?("?")
      kind = base_name.rchop("?").rchop("!")

      call.args.each do |arg|
        name, restriction = accessor_arg_info(arg, type_info)
        next unless name

        if kind == "getter" || kind == "property"
          method_name = predicate ? "#{name}?" : name
          type_info.methods << MethodInfo.new(
            name: method_name,
            owner: type_name,
            args: [] of ArgInfo,
            return_type: restriction,
            class_method: class_method,
            doc: call.doc,
            location: call.location,
            name_location: call.location,
            name_size: method_name.size,
          )

          # A getter is backed by `@name`: record the ivar so `@name.`
          # receivers resolve before any assignment is seen (the getter
          # macro declares it, e.g. `getter root_uri : URI?`).
          if !class_method && restriction
            (type_info.ivars["@#{name}"] ||= [] of String) << restriction
          end
          # A class getter is backed by `@@name`: record the cvar too
          # (`class_getter compilation_lock = Mutex.new`).
          if class_method && restriction
            (type_info.class_vars["@@#{name}"] ||= [] of String) << restriction
          end
        end

        if kind == "setter" || kind == "property"
          method_name = "#{name}="
          type_info.methods << MethodInfo.new(
            name: method_name,
            owner: type_name,
            args: [ArgInfo.new(name: "value", restriction: restriction)],
            return_type: restriction,
            class_method: class_method,
            doc: call.doc,
            location: call.location,
            name_location: call.location,
            name_size: method_name.size,
          )
        end
      end
    end

    # Synthesize delegate records for `delegate foo, bar, to: @array` and
    # `forward_missing_to @array`: the macro-generated passthrough methods
    # never appear in the source parse, so the query resolves them against
    # the target's indexed type (e.g. Priority::Queue's `first?`/`shift`
    # delegating to `@array : Array(Item(V))`).
    protected def index_delegate_call(call : Crystal::Call, type_info : TypeInfo)
      return if call.obj
      case call.name.to_s
      when "delegate"
        target = call.named_args.try(&.find { |named| named.name == "to" }).try(&.value.to_s)
        return unless target
        call.args.each do |arg|
          name = case arg
                 when Crystal::Call then arg.name.to_s
                 when Crystal::Var  then arg.name
                 else                    nil
                 end
          next unless name
          next if name.empty? || name == "to"
          type_info.delegates[name] = target unless type_info.delegates.has_key?(name)
        end
      when "forward_missing_to"
        if target = call.args.first?.try(&.to_s)
          type_info.forward_missing_to = target
        end
      end
    end

    # `def initialize(@priority : Value, @value : V)` parses the shorthand
    # args without the sigil and pushes `@priority = priority` as the body's
    # first statement: record the ivar with the arg's restriction, so
    # `property :priority`-style accessors (whose symbols carry no
    # restriction) still get a return type.
    private def index_shorthand_ivar_args(definition : Crystal::Def, type_info : TypeInfo)
      body = definition.body
      expressions = case body
                    when Crystal::Expressions then body.expressions
                    else                           [body]
                    end
      definition.args.each do |arg|
        next if arg.name.empty?
        next unless restriction = arg.restriction
        paired = expressions.any? do |expression|
          expression.is_a?(Crystal::Assign) &&
            expression.target.is_a?(Crystal::InstanceVar) &&
            expression.value.is_a?(Crystal::Var) &&
            expression.value.as(Crystal::Var).name == arg.name
        end
        next unless paired
        ivar_name = "@#{arg.name}"
        restriction_name = restriction.to_s
        ivars = (type_info.ivars[ivar_name] ||= [] of String)
        ivars << restriction_name unless ivars.includes?(restriction_name)
      end
    end

    private def accessor_arg_info(arg : Crystal::ASTNode, type_info : TypeInfo) : {String?, String?}
      case arg
      when Crystal::TypeDeclaration
        var_name = case var = arg.var
                   when Crystal::Var         then var.name
                   when Crystal::InstanceVar then var.name.lchop('@')
                   when Crystal::ClassVar    then var.name.lchop("@@")
                   else                           nil
                   end
        {var_name, arg.declared_type.to_s}
      when Crystal::Assign
        # `getter projects = [] of Project`: the initializer names the var
        # and its `of` clause names the element/key-value types.
        {accessor_target_name(arg.target), accessor_initializer_type(arg.value)}
      when Crystal::Call
        # A bare name parses as a zero-argument call.
        {arg.obj ? nil : arg.name.to_s, nil}
      when Crystal::SymbolLiteral
        # `property :priority` — the symbol names the accessor; the return
        # type falls back to the backing ivar's recorded type (from
        # `def initialize(@priority : Value, ...)` shorthands).
        {arg.value, type_info.ivars["@#{arg.value}"]?.try(&.first?)}
      else
        {nil, nil}
      end
    end

    private def accessor_target_name(target : Crystal::ASTNode) : String?
      case target
      when Crystal::Var         then target.name
      when Crystal::InstanceVar then target.name.lchop('@')
      when Crystal::ClassVar    then target.name.lchop("@@")
      else                           nil
      end
    end

    # `getter x = [] of T` / `= {} of K => V`: the initializer's `of`
    # clause declares the element (or key/value) type of the getter.
    private def accessor_initializer_type(node : Crystal::ASTNode) : String?
      case node
      when Crystal::ArrayLiteral
        node.of.try { |of| "Array(#{of})" }
      when Crystal::HashLiteral
        if entry = node.of
          "Hash(#{entry.key}, #{entry.value})"
        end
      when Crystal::Call
        # `getter requires = Set(String).new`: the receiver of `new`
        # names the getter's type (a Generic or a Path).
        if node.name == "new"
          node.obj.try(&.to_s)
        end
      end
    end

    protected def index_nested_type(node : Crystal::ClassDef | Crystal::ModuleDef | Crystal::EnumDef | Crystal::AnnotationDef, type_info : TypeInfo, type_name : String)
      nested_name = qualify_type_name(node.name.to_s, type_name)
      type_info.subtypes << nested_name unless type_info.subtypes.includes?(nested_name)
      index_syntax_node(node, type_name)
    end

    protected def qualify_type_name(name : String, namespace : String?)
      return name if namespace.nil? || name.includes?("::")
      "#{namespace}::#{name}"
    end

    # `class Set(T)` parses with the type vars detached from the name: rebuild
    # the generic form (`Set(T)`) so source generics match compiled keys.
    protected def generic_type_name(name : Crystal::Path, type_vars : Array(String)?, splat_index : Int32? = nil)
      return name.to_s unless type_vars && type_vars.any?
      rendered = type_vars.map_with_index do |var, index|
        splat_index == index && !var.starts_with?('*') ? "*#{var}" : var
      end
      "#{name}(#{rendered.join(", ")})"
    end

    protected def index_type(type : Crystal::NamedType)
      type_name = type.to_s
      type_info = (@types[type_name] ||= TypeInfo.new(type_name, kind_for(type), type.doc, type.locations.try(&.first?), type.locations.try(&.first?)))

      if defs = type.defs
        defs.each_value do |items|
          items.each do |item|
            type_info.methods << method_info_for(item.def, owner: type_name)
            # `delegate` macro-expanded defs are passthroughs
            # (`def shift(*args, **kwargs); @array.shift(*args, **kwargs); end`)
            # carrying no return type: record them as delegates so the
            # query resolves the target's typed methods instead.
            if type_info.delegates[item.def.name.to_s]?.nil?
              if target = delegate_passthrough_target(item.def)
                type_info.delegates[item.def.name.to_s] = target
              end
            end
          end
        end
      end

      if type.is_a?(Crystal::ModuleType)
        if macros = type.macros
          macros.each_value do |items|
            items.each do |macro_def|
              type_info.methods << method_info_for(macro_def, owner: type_name, is_macro: true)
            end
          end
        end
      end

      if metaclass = type.metaclass
        if defs = metaclass.defs
          defs.each_value do |items|
            items.each do |item|
              type_info.methods << method_info_for(item.def, owner: type_name, class_method: true)
            end
          end
        end
      end

      type.parents.try &.each do |parent_type|
        parent_name = parent_type.to_s
        type_info.parent_types << parent_name unless type_info.parent_types.includes?(parent_name)
      end

      # An alias (`alias Mutex = Sync::Mutex`) carries no defs of its own:
      # method lookups resolve through the aliased type, so record it as the
      # single parent for the hierarchy walk.
      if type.is_a?(Crystal::AliasType)
        if aliased = type.remove_alias
          aliased_name = aliased.to_s
          type_info.parent_types << aliased_name unless type_info.parent_types.includes?(aliased_name)
        end
      end

      if nested_types = type.types?
        nested_types.each_value do |nested_type|
          type_info.subtypes << nested_type.to_s unless type_info.subtypes.includes?(nested_type.to_s)
          index_type(nested_type)
        end
      end

      # A constant (`LSP::Log = ::Log.for(self)`) holds an instance of its
      # value's type: record that type as the single parent so the resolver
      # resolves `LSP::Log.info` through the value type's instance methods
      # instead of the class-method view on the empty shell.
      if type.is_a?(Crystal::Const)
        # `type?` (not `type`): macro-only constants (e.g. `SI_PREFIXES`
        # in stdlib humanize.cr) never get their value bound, and the
        # compiler's `type` getter raises a BUG on them.
        if value_type = type.value.try(&.type?)
          value_type_name = value_type.to_s
          type_info.parent_types << value_type_name unless type_info.parent_types.includes?(value_type_name)
        end
      end
    end

    private def method_with_visibility(method : MethodInfo, visibility : String) : MethodInfo
      MethodInfo.new(
        name: method.name,
        owner: method.owner,
        args: method.args,
        return_type: method.return_type,
        class_method: method.class_method,
        macro: method.macro,
        doc: method.doc,
        location: method.location,
        name_location: method.name_location,
        name_size: method.name_size,
        free_vars: method.free_vars,
        block_restriction: method.block_restriction,
        double_splat: method.double_splat,
        block_arg: method.block_arg,
        visibility: visibility,
        origin: method.origin,
      )
    end

    protected def resolve_documentation_directives
      @types.each_value do |type|
        previous_doc : String? = nil
        type.methods.each_with_index do |method, index|
          doc = method.doc
          next unless doc
          stripped = doc.strip
          case stripped
          when ":nodoc:"
            type.methods[index] = method_with_doc(method, nil)
          when ":ditto:"
            type.methods[index] = method_with_doc(method, previous_doc)
          when ":inherit:"
            inherited = inherited_documentation(type, method)
            type.methods[index] = method_with_doc(method, inherited)
          else
            previous_doc = doc
          end
        end
      end
    end

    private def inherited_documentation(type : TypeInfo, method : MethodInfo) : String?
      visited = Set(String).new
      parents = type.parent_types.dup
      until parents.empty?
        parent = parents.shift
        next if !visited.add?(parent)
        if parent_info = @types[parent]?
          if inherited = parent_info.methods.find { |candidate| candidate.name == method.name && candidate.class_method == method.class_method }
            doc = inherited.doc
            return nil if doc.nil? || doc.strip == ":nodoc:"
            return nil if doc.strip == ":inherit:"
            parents.concat(parent_info.parent_types)
            return doc unless doc.strip == ":ditto:"
          end
          parents.concat(parent_info.parent_types)
        end
      end
      nil
    end

    private def resolve_untyped_accessor_returns(type_info : TypeInfo)
      type_info.methods.each_with_index do |method, index|
        next if method.return_type
        next unless method.args.empty?
        base_name = method.name.rchop('?').rchop('!')
        ivar_key = method.class_method ? "@@#{base_name}" : "@#{base_name}"
        types = (method.class_method ? type_info.class_vars[ivar_key]? : type_info.ivars[ivar_key]?) ||
                type_info.ivars[ivar_key]? || type_info.class_vars[ivar_key]?
        next unless types && !types.empty?
        type_info.methods[index] = MethodInfo.new(
          name: method.name,
          owner: method.owner,
          args: method.args,
          return_type: types.first,
          class_method: method.class_method,
          macro: method.macro,
          doc: method.doc,
          location: method.location,
          name_location: method.name_location,
          name_size: method.name_size,
          free_vars: method.free_vars,
          block_restriction: method.block_restriction,
          double_splat: method.double_splat,
          block_arg: method.block_arg,
          visibility: method.visibility,
          origin: method.origin,
        )
      end
    end

    private def method_with_doc(method : MethodInfo, doc : String?) : MethodInfo
      MethodInfo.new(
        name: method.name,
        owner: method.owner,
        args: method.args,
        return_type: method.return_type,
        class_method: method.class_method,
        macro: method.macro,
        doc: doc,
        location: method.location,
        name_location: method.name_location,
        name_size: method.name_size,
        free_vars: method.free_vars,
        block_restriction: method.block_restriction,
        double_splat: method.double_splat,
        block_arg: method.block_arg,
        visibility: method.visibility,
        origin: method.origin,
      )
    end

    protected def method_info_for(definition : Crystal::Def | Crystal::Macro, *, owner : String, class_method = false, is_macro = false)
      splat_index = definition.responds_to?(:splat_index) ? definition.splat_index : nil
      args = definition.args.map_with_index do |arg, index|
        ArgInfo.new(
          name: arg.name.to_s,
          restriction: arg.restriction.try(&.to_s),
          splat: splat_index == index,
          external_name: arg.external_name,
          has_default: !arg.default_value.nil?,
        )
      end

      double_splat = definition.responds_to?(:double_splat) ? definition.double_splat.try { |arg| arg_info_for(arg) } : nil
      block_arg = definition.responds_to?(:block_arg) ? definition.block_arg.try { |arg| arg_info_for(arg) } : nil

      return_type = definition.responds_to?(:return_type) ? definition.return_type.try(&.to_s) : nil
      if return_type.nil? && definition.is_a?(Crystal::Def)
        # An untyped def: best-effort infer the return type from the body's
        # last expression (`@cache[entry]?.try &.[0]` → the hash value type)
        # so callers resolve before any compile. Bare names are resolved
        # against the merged index by the query afterwards.
        return_type = syntax_return_type_name(definition.body, ivars_for(owner), owner)
        if return_type.nil?
          body = definition.body
          last = body.is_a?(Crystal::Expressions) ? body.expressions.last? : body
          if last.is_a?(Crystal::Var)
            if arg = definition.args.find(&.name.==(last.name))
              return_type = arg.restriction.try(&.to_s)
            end
          end
        end
      end

      free_vars = definition.responds_to?(:free_vars) ? (definition.free_vars || [] of String).map(&.to_s) : [] of String
      block_restriction = definition.responds_to?(:block_arg) ? definition.block_arg.try(&.restriction.try(&.to_s)) : nil

      MethodInfo.new(
        name: definition.name.to_s,
        owner: owner,
        args: args,
        return_type: return_type,
        class_method: class_method,
        macro: is_macro,
        doc: definition.doc,
        location: definition.location,
        name_location: definition.responds_to?(:name_location) ? definition.name_location : nil,
        name_size: definition.name.to_s.size,
        free_vars: free_vars,
        block_restriction: block_restriction,
        double_splat: double_splat,
        block_arg: block_arg,
        visibility: @current_visibility == "private" ? "private" : "public",
        origin: current_origin,
      )
    end

    # `**kwargs` / `&block` arguments, which live outside `Def#args`.
    private def arg_info_for(arg : Crystal::Arg) : ArgInfo
      ArgInfo.new(
        name: arg.name.to_s,
        restriction: arg.restriction.try(&.to_s),
        external_name: arg.external_name,
        has_default: !arg.default_value.nil?,
      )
    end

    private def ivars_for(type_name : String) : Hash(String, Array(String))
      @types[type_name]?.try(&.ivars) || {} of String => Array(String)
    end

    # Best-effort return type of an untyped def, from the body's last
    # expression. Conservative by design: anything it cannot type returns
    # nil, and the caller keeps no return type at all.
    private def syntax_return_type_name(node : Crystal::ASTNode, ivars : Hash(String, Array(String)), owner : String? = nil) : String?
      case node
      when Crystal::Expressions
        node.expressions.last?.try { |last| syntax_return_type_name(last, ivars, owner) }
      when Crystal::Return
        node.exp ? syntax_return_type_name(node.exp.not_nil!, ivars, owner) : "Nil"
      when Crystal::Assign
        syntax_return_type_name(node.value, ivars, owner)
      when Crystal::If
        then_type = node.then ? syntax_return_type_name(node.then.not_nil!, ivars, owner) : nil
        else_type = node.else ? syntax_return_type_name(node.else.not_nil!, ivars, owner) : nil
        if then_type && else_type && then_type != else_type
          "#{then_type} | #{else_type}"
        else
          then_type || else_type
        end
      when Crystal::StringLiteral, Crystal::StringInterpolation
        "String"
      when Crystal::Var
        # A body ending in `self` (macro-generated style setters like
        # Colorize's `def red; @fore = ...; self; end`): the "self"
        # marker is substituted for the owner by the callers.
        node.name == "self" ? "self" : nil
      when Crystal::NumberLiteral
        number_literal_type_name(node)
      when Crystal::BoolLiteral
        "Bool"
      when Crystal::CharLiteral
        "Char"
      when Crystal::SymbolLiteral
        "Symbol"
      when Crystal::NilLiteral
        "Nil"
      when Crystal::RegexLiteral
        "Regex"
      when Crystal::RangeLiteral
        "Range"
      when Crystal::TupleLiteral
        # `{@nodes, @context}` — a tuple-valued last expression: record
        # the element types so multi-assigns (`a, b = ...`) split them.
        parts = node.elements.compact_map do |element|
          if part_type = syntax_return_type_name(element, ivars, owner)
            part_type
          end
        end
        parts.empty? ? nil : "Tuple(#{parts.join(", ")})"
      when Crystal::ArrayLiteral
        if of = node.of
          "Array(#{of.to_s})"
        elsif element = node.elements.first?
          element_type = syntax_return_type_name(element, ivars, owner)
          element_type ? "Array(#{element_type})" : "Array"
        else
          "Array"
        end
      when Crystal::InstanceVar
        ivars[node.name]?.try(&.first?)
      when Crystal::Path
        syntax_value_type_name(node, owner)
      when Crystal::Call
        syntax_call_return_type_name(node, ivars, owner)
      else
        nil
      end
    end

    private def syntax_call_return_type_name(node : Crystal::Call, ivars : Hash(String, Array(String)), owner : String? = nil) : String?
      if (path = node.obj).is_a?(Crystal::Path)
        # `Foo.new` / `Foo(...)` constructors.
        return path.to_s if node.name == "new" || node.name == path.to_s
        return nil
      end

      if node.name.in?("try", "tap", "itself", "not_nil!")
        receiver_type = node.obj ? syntax_return_type_name(node.obj.not_nil!, ivars, owner) : nil
        return nil unless receiver_type
        if node.name == "try" && node.block
          # `x.try { ... }` returns the block's value, never x: do not
          # fall back to the receiver type when the block's return is
          # unknown (a wrong recorded return poisons every caller).
          return syntax_block_return_type_name(node.block.not_nil!, receiver_type)
        end
        return receiver_type
      end

      if node.name.in?("has_key?", "empty?", "includes?", "nil?") && node.obj
        return "Bool"
      end

      if node.name.in?("[]", "[]?", "fetch") && node.obj.is_a?(Crystal::InstanceVar)
        ivar_name = node.obj.as(Crystal::InstanceVar).name
        ivar_type = ivars[ivar_name]?.try(&.first?)
        return nil unless ivar_type
        if value_types = TypeUtils.hash_value_types(ivar_type)
          return value_types.join(" | ")
        elsif element_types = TypeUtils.array_element_types(ivar_type)
          return element_types.join(" | ")
        end
      end

      if node.obj.nil? && owner
        # A bare call as the last expression (`def italic; mode Mode::Italic;
        # end`): resolve the callee's recorded return through the owner's
        # entry so self-returning style setters keep the chain alive.
        if owner_type = @types[owner]?
          if callee = owner_type.methods.find { |m| m.name == node.name && !m.class_method && m.return_type }
            return callee.return_type
          end
        end
      end

      nil
    end

    private def number_literal_type_name(node : Crystal::NumberLiteral) : String?
      case node.kind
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

    # `x.try &.[0]` — apply the block body (`__arg0[0]`) to the receiver's
    # type: a tuple's `[0]` yields its first element type.
    private def syntax_block_return_type_name(block : Crystal::Block, receiver_type : String) : String?
      body = block.body
      return nil unless body.is_a?(Crystal::Call)
      return nil unless body.name == "[]"

      index = body.args.first?.try(&.to_s)
      return nil unless index

      if tuple_types = TypeUtils.tuple_element_types(receiver_type)
        return tuple_types[0]?.try(&.join(" | ")) if index == "0"
        return tuple_types[1]?.try(&.join(" | ")) if index == "1"
      end

      nil
    end

    protected def kind_for(type : Crystal::NamedType)
      case type
      when Crystal::Const
        # A constant (`LSP::Log = ::Log.for(self)`) is a value, not a
        # type: the resolver resolves it through the recorded parent (the
        # value's type) instead of the class-method view.
        TypeKind::Constant
      when Crystal::AnnotationType
        TypeKind::Annotation
      when Crystal::AliasType
        TypeKind::Alias
      when Crystal::EnumType
        TypeKind::Enum
      when Crystal::LibType
        TypeKind::Lib
      when Crystal::ClassType
        type.struct? ? TypeKind::Struct : TypeKind::Class
      when Crystal::ModuleType
        TypeKind::Module
      else
        TypeKind::Unknown
      end
    end
  end
end
