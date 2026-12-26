require "lsp/server"
require "compiler/crystal/syntax"
require "../source_mask"
require "./query"
require "./resolver"

module Crystalline::Lightweight
  class Definitions
    record TypeDefInfo, name : String, location : Crystal::Location?, name_location : Crystal::Location?, name_size : Int32
    record DefInfo, owner : String?, definition : Crystal::Def, class_method : Bool

    # Finds the call whose name token contains a cursor span.
    class CallFinder < Crystal::Visitor
      getter best : Crystal::Call? = nil

      def initialize(@line : Int32, @start_col : Int32, @end_col : Int32)
      end

      def visit(node : Crystal::Call)
        matched = false
        if loc = node.name_location
          if loc.line_number - 1 == @line
            column = loc.column_number - 1
            size = node.name_size
            matched = column < @end_col && column + size > @start_col
          end
        end
        if !matched
          if loc = node.location
            end_loc = node.end_location || loc
            start_line = loc.line_number - 1
            end_line = end_loc.line_number - 1
            if @line >= start_line && @line <= end_line
              start_column = @line == start_line ? loc.column_number - 1 : 0
              end_column = @line == end_line ? end_loc.column_number - 1 : Int32::MAX
              matched = start_column < @end_col && end_column > @start_col
            end
          end
        end
        @best = node if matched
        true
      end

      def visit(node : Crystal::ASTNode)
        true
      end
    end

    def self.definitions(source : String, file_uri : URI, line_number : Int32, column_number : Int32, query : Query?) : Array(LSP::Location)?
      definitions_and_reason(source, file_uri, line_number, column_number, query)[0]
    end

    def self.diagnose(source : String, file_uri : URI, line_number : Int32, column_number : Int32, query : Query?) : String
      definitions_and_reason(source, file_uri, line_number, column_number, query)[1]
    end

    # Computes the definitions and their miss reason in a single pass, so
    # that workspace logging does not double the cost of a miss.
    def self.definitions_and_reason(source : String, file_uri : URI, line_number : Int32, column_number : Int32, query : Query?) : {Array(LSP::Location)?, String}
      new(source, file_uri, line_number, column_number, query).definitions_or_reason
    end

    @inference : Inference? = nil
    @inference_built = false

    def initialize(@source : String, @file_uri : URI, @line_number : Int32, @column_number : Int32, @query : Query?)
    end

    def definitions_or_reason : {Array(LSP::Location)?, String}
      line = @source.lines(chomp: false)[@line_number]?
      return {nil, "no line at cursor"} unless line

      # `require "uri"` — jump to the required file.
      if (require_match = line.match(/\A\s*require\s+["']([^"']+)["']/))
        string_start = line.index(require_match[1]).not_nil!
        string_end = string_start + require_match[1].size
        if @column_number >= string_start && @column_number <= string_end
          if locations = locations_for_require(require_match[1])
            return {locations, "resolved require"}
          end
          return {nil, "no lightweight require definition for '#{require_match[1]}'"}
        end
      end

      span = Resolver.token_span(line, @column_number)
      return {nil, "no token at cursor"} unless span

      start_index, end_index = span
      if SourceMask.new(@source).comment_or_string?(@line_number, start_index)
        return {nil, "token inside comment or string"}
      end

      token = line[start_index, end_index - start_index]?
      return {nil, "empty token at cursor"} unless token && !token.empty?

      char_column = Resolver.normalized_column(line, @column_number) || start_index
      call = find_call_at(start_index, end_index)
      inference = inference_at(char_column)

      # Direct field access (`note.@caption`) and ordinary ivar/cvar
      # references: check before treating a preceding dot as a method call.
      if Resolver.instance_var_name?(token) || Resolver.class_var_name?(token)
        if locations = locations_for_instance_var(token)
          return {locations, "resolved"}
        end
      end

      if start_index > 0 && line[start_index - 1] == '.'
        receiver = Resolver.receiver_from_line_prefix(@source, @line_number, line[0, start_index - 1])
        return {nil, "missing query for method definitions"} unless query = @query
        definitions = locations_for_method(receiver, token, start_index - 1, query, call, inference)
        return {definitions, definitions ? "resolved" : "no lightweight method definitions for receiver '#{receiver}' and method '#{token}'"}
      end

      if token == "super" || token == "previous_def"
        if definitions = locations_for_special_call(token, inference)
          return {definitions, "resolved #{token}"}
        end
        return {nil, "no lightweight #{token} definition"}
      end

      lookup_token = token.ends_with?("?") && token.size > 1 ? token[0...-1] : token
      if lookup_token.ends_with?(':') && !lookup_token.ends_with?("::")
        lookup_token = lookup_token[0...-1]
      end
      if call && (named_nodes = call.named_args) && named_nodes.any? { |n| n.name == lookup_token }
        if location = named_argument_location(call, lookup_token)
          end_location = Crystal::Location.new(location.filename, location.line_number, location.column_number + lookup_token.size - 1)
          return {[lsp_location(location, end_location)], "resolved named argument"}
        end
      end
      if lookup_token.includes?("::") || lookup_token.starts_with?("::") || Resolver.type_name?(lookup_token)
        if locations = locations_for_type_token(lookup_token, char_column - start_index, inference)
          return {locations, "resolved type"}
        end
        return {nil, "no lightweight type definition for '#{token}'"}
      end

      if Resolver.local_name?(token)
        call_token_is_name = begin
          if call && (name_loc = call.name_location)
            name_start = name_loc.column_number - 1
            name_end = name_start + call.name_size
            name_loc.line_number - 1 == @line_number && start_index < name_end && end_index > name_start
          else
            false
          end
        end
        unless call && call.has_parentheses? && call_token_is_name
          if location = visit_local_declarations(parsed_ast, lookup_token, @line_number, inference)
            end_location = Crystal::Location.new(
              location.filename,
              location.line_number,
              location.column_number + token.size - 1,
            )
            return {[lsp_location(location, end_location)], "resolved local"}
          end
        end

        if query = @query
          if inference
            if type_names = inference.self_types[0]?
              unless type_names.empty?
                method_infos = type_names.flat_map do |type_name|
                  query.methods_for(type_name, class_method: inference.class_method_context?).select(&.name.==(token))
                end
                if !method_infos.empty?
                  method_infos = inference.select_methods_for_call(method_infos, call, type_names) if call
                  if locations = build_method_locations(method_infos)
                    return {locations, "resolved self-call"}
                  end
                end
              end
            end
          end

          top_methods = query.top_level_methods.select { |method| method.name == token && query.visible_from_file?(method) }
          if call && inference
            top_methods = inference.select_methods_for_call(top_methods, call)
          end
          if locations = build_method_locations(top_methods)
            return {locations, "resolved top-level method"}
          end
        end
      end

      {nil, "unsupported definitions token '#{token}'"}
    end

    private def locations_for_method(receiver : String, method_name : String, analysis_column : Int32, query : Query,
                                     call : Crystal::Call?, inference : Inference?) : Array(LSP::Location)?
      type_names, class_method = Resolver.receiver_types(@source, @line_number, analysis_column, receiver, query)
      return if type_names.empty?

      method_infos = type_names.flat_map do |type_name|
        found = query.methods_named(type_name, method_name, class_method: class_method)
        if found.empty? && !method_name.ends_with?("=")
          found = query.methods_named(type_name, "#{method_name}=", class_method: class_method)
        end
        found
      end
      if call && inference && !method_infos.empty?
        method_infos = inference.select_methods_for_call(method_infos, call, type_names)
      end
      locations = build_method_locations(method_infos)
      return locations if locations

      matches = def_infos.select do |info|
        type_names.includes?(info.owner) && info.class_method == class_method && info.definition.name == method_name
      end
      build_locations(matches.map(&.definition))
    end

    private def locations_for_type(type_name : String) : Array(LSP::Location)?
      if query = @query
        namespace = inference_at(@column_number).try(&.current_type_name)
        if info = resolve_index_type(type_name, namespace, type_name.starts_with?("::"))
          if location = type_info_location(info)
            return [location]
          end
        end
      end

      matches = type_defs.select do |info|
        info.name == type_name || info.name.split("::").last == type_name
      end
      build_type_locations(matches)
    end

    # Resolve a possibly qualified path token where the cursor selects one
    # segment (`Permission` in `Permission::Read`, or `Waiting` in
    # `DispatchState::Waiting`).
    private def locations_for_type_token(token : String, cursor_offset : Int32, inference : Inference?) : Array(LSP::Location)?
      raw = token
      absolute = raw.starts_with?("::")
      body = raw.lchop("::")
      segments = body.split("::")

      selected_segment = segments.size - 1
      offset = absolute ? 2 : 0
      segments.each_with_index do |segment, index|
        segment_end = offset + segment.size
        if cursor_offset < segment_end
          selected_segment = index
          break
        end
        offset = segment_end + 2
      end
      selected = segments[0..selected_segment].join("::")
      namespace = inference.try(&.current_type_name)

      if query = @query
        if info = resolve_index_type(selected, absolute ? nil : namespace, absolute)
          if location = type_info_location(info)
            return [location]
          end
        end

        # A bare enum/const/macro referenced by an expression token can
        # also be a top-level method/macro definition.
        methods = query.top_level_methods.select { |method| method.name == selected.split("::").last && query.visible_from_file?(method) }
        if !methods.empty?
          if locations = build_method_locations(methods)
            return locations
          end
        end
      end

      locations_for_type(selected)
    end

    private def resolve_index_type(name : String, namespace : String?, absolute : Bool) : TypeInfo?
      return unless query = @query
      stripped = name.lchop("::")
      candidates = [] of String
      if absolute
        candidates << stripped
      else
        if ns = namespace
          parts = ns.split("::")
          while parts.any?
            candidates << (parts + [stripped]).join("::")
            parts.pop
          end
        end
        candidates << stripped
      end
      candidates.each do |candidate|
        if info = query.find_type_info(candidate)
          return info
        end
      end
      unless absolute
        if resolved = query.resolve_type_name(stripped, namespace: namespace)
          if info = query.find_type_info(resolved)
            return info
          end
        end
      end
      nil
    end

    private def type_info_location(info : TypeInfo) : LSP::Location?
      start_location = info.name_location || info.location
      return unless start_location
      short_name = info.name.split("::").last || info.name
      name_size = short_name.split("(").first.size
      end_location = Crystal::Location.new(
        start_location.filename,
        start_location.line_number,
        start_location.column_number + name_size - 1,
      )
      lsp_location(start_location, end_location)
    end

    private def locations_for_special_call(token : String, inference : Inference?) : Array(LSP::Location)?
      return unless inference
      return unless current_def = inference.current_def
      type_names = inference.self_types[0]
      return if type_names.empty?
      query = @query || return

      if token == "previous_def"
        methods = type_names.flat_map do |type_name|
          query.methods_for(type_name, class_method: inference.class_method_context?).select do |method|
            method.name == current_def.name.to_s && method.location.try(&.line_number) != current_def.location.try(&.line_number)
          end
        end
        return build_method_locations(methods)
      end

      parents = type_names.flat_map do |type_name|
        info = query.find_type_info(type_name)
        info ? info.parent_types : [] of String
      end
      methods = parents.flat_map do |parent|
        query.methods_for(parent, class_method: inference.class_method_context?).select(&.name.==(current_def.name.to_s))
      end
      build_method_locations(methods)
    end

    private def find_call_at(start_col : Int32, end_col : Int32) : Crystal::Call?
      finder = CallFinder.new(@line_number, start_col, end_col)
      parsed_ast.accept(finder)
      finder.best
    end

    private def inference_at(char_column : Int32) : Inference?
      return @inference if @inference_built
      @inference_built = true
      return unless query = @query
      @inference = Inference.for(@source, @line_number + 1, char_column + 1, query)
    end

    # Jumps to the ivar/class-var declaration in this file (`@server : T`,
    # or the `@server` shorthand argument of initialize). When the variable
    # is never declared, falls back to the definition of its type, which is
    # what hover shows.
    private def locations_for_instance_var(var_name : String) : Array(LSP::Location)?
      if location = visit_ivar_declarations(parsed_ast, var_name)
        end_location = Crystal::Location.new(
          location.filename,
          location.line_number,
          location.column_number + var_name.size - 1,
        )
        return [lsp_location(location, end_location)]
      end

      if query = @query
        line = @source.lines(chomp: false)[@line_number]? || ""
        char_column = Resolver.normalized_column(line, @column_number) || 0
        if inference = Inference.for(@source, @line_number + 1, char_column + 1, query)
          type_names = if Resolver.class_var_name?(var_name)
                         inference.types_for_class_var(var_name)
                       else
                         inference.types_for_instance_var(var_name)
                       end
          type_names = type_names.reject(&.==("Nil"))
          if type_names.size == 1
            if locations = locations_for_type(type_names.first)
              return locations
            end
          end
        end
      end

      nil
    end

    private def visit_ivar_declarations(node : Crystal::ASTNode, var_name : String) : Crystal::Location?
      case node
      when Crystal::Expressions
        node.expressions.each do |expression|
          if location = visit_ivar_declarations(expression, var_name)
            return location
          end
        end
      when Crystal::ClassDef, Crystal::ModuleDef, Crystal::LibDef, Crystal::CStructOrUnionDef
        return visit_ivar_declarations(node.body, var_name)
      when Crystal::Def
        # The `@server` shorthand in `def initialize(@server : T)` parses as
        # an arg named "server" plus a leading `@server = server` assignment
        # in the body; the declaration is the signature argument itself.
        if var_name.starts_with?('@')
          body = node.body
          body_expressions = case body
                             when Crystal::Expressions then body.expressions
                             else                           [body]
                             end
          body_expressions.each do |expression|
            next unless expression.is_a?(Crystal::Assign)
            target = expression.target
            next unless target.is_a?(Crystal::InstanceVar) && target.name == var_name
            if arg = node.args.find(&.name.==(var_name.lchop('@')))
              return arg.location
            end
          end
        end
        return visit_ivar_declarations(node.body, var_name)
      when Crystal::TypeDeclaration
        case var = node.var
        when Crystal::InstanceVar, Crystal::ClassVar
          return node.location if var.name == var_name
        end
      when Crystal::Assign
        # An ivar that is never declared (e.g. `@workspace = Workspace.new`)
        # is defined by its first assignment.
        case target = node.target
        when Crystal::InstanceVar, Crystal::ClassVar
          return target.location if target.name == var_name
        end
      end
      nil
    end

    private def locations_for_top_level_method(method_name : String) : Array(LSP::Location)?
      if query = @query
        method_locations = build_method_locations(query.top_level_methods.select(&.name.==(method_name)))
        return method_locations if method_locations
      end

      matches = def_infos.select do |info|
        info.owner.nil? && info.definition.name == method_name
      end
      build_locations(matches.map(&.definition))
    end

    # Resolves a `require "path"` to the required file, relative to the
    # requiring file first, then through the crystal path (lib + stdlib).
    private def locations_for_require(require_name : String) : Array(LSP::Location)?
      candidates = [] of String
      file_dir = File.dirname(@file_uri.decoded_path)
      if require_name.starts_with?("./") || require_name.starts_with?("../")
        candidates << File.expand_path(require_name, file_dir)
        candidates << File.join(File.expand_path(File.dirname(require_name), file_dir), "#{File.basename(require_name)}.cr")
      else
        (Crystal::CrystalPath.default_paths + [file_dir]).each do |base|
          candidates << File.join(base, "#{require_name}.cr")
          candidates << File.join(base, require_name, "#{File.basename(require_name)}.cr")
          # Shard layout: `require "foo"` resolves to `lib/foo/src/foo.cr`.
          candidates << File.join(base, require_name, "src", "#{File.basename(require_name)}.cr")
        end
      end

      if path = candidates.find { |candidate| File.exists?(candidate) }
        location = Crystal::Location.new(File.expand_path(path), 1, 1)
        return [lsp_location(location, location)]
      end
      nil
    end

    # The declaration of a local: the enclosing def's argument, or a
    # block parameter whose block contains the cursor, else the first
    # assignment to it in the def's body. Top-level code has no enclosing
    # def — assignments anywhere qualify.
    private def visit_local_declarations(node : Crystal::ASTNode, name : String, line : Int32, inference : Inference?) : Crystal::Location?
      if scope = enclosing_scope(node, line)
        if scope.is_a?(Crystal::Def)
          body = scope.body
          if location = visit_local_assignments(body, name, line)
            return location
          end
          if arg = scope.args.find(&.name.==(name))
            return arg_name_location(arg)
          end
          return scope.block_arg.try { |block_arg| block_arg.name == name ? block_arg.location : nil }
        else
          if location = visit_local_assignments(scope, name, line)
            return location
          end
        end
      end
      if location = enclosing_def_arg_location(node, line, name)
        return location
      end
      visit_local_assignments(node, name, line)
    end

    # The innermost def/block/proc scope containing the cursor line.
    private def enclosing_scope(node : Crystal::ASTNode, line : Int32) : Crystal::ASTNode?
      case node
      when Crystal::Expressions
        node.expressions.each do |expression|
          if found = enclosing_scope(expression, line)
            return found
          end
        end
      when Crystal::ClassDef, Crystal::ModuleDef, Crystal::LibDef, Crystal::CStructOrUnionDef
        return enclosing_scope(node.body, line)
      when Crystal::Def, Crystal::Block
        if span_contains_line?(node, line)
          if found = enclosing_scope(node.body, line)
            return found
          end
          return node
        end
      when Crystal::ProcLiteral
        if span_contains_line?(node, line)
          if found = enclosing_scope(node.def.body, line)
            return found
          end
          return node
        end
      when Crystal::Call
        if block = node.block
          if found = enclosing_scope(block, line)
            return found
          end
        end
        node.args.each do |arg|
          if found = enclosing_scope(arg, line)
            return found
          end
        end
      when Crystal::If, Crystal::Unless
        if found = enclosing_scope(node.then, line)
          return found
        end
        if else_branch = node.else
          return enclosing_scope(else_branch, line)
        end
      when Crystal::Case
        node.whens.each do |when_node|
          if found = enclosing_scope(when_node.body, line)
            return found
          end
        end
        if else_branch = node.else
          return enclosing_scope(else_branch, line)
        end
      when Crystal::While, Crystal::Until
        return enclosing_scope(node.body, line)
      when Crystal::ExceptionHandler
        if found = enclosing_scope(node.body, line)
          return found
        end
        node.rescues.try &.each do |rescue_clause|
          if found = enclosing_scope(rescue_clause.body, line)
            return found
          end
        end
        if else_branch = node.else
          return enclosing_scope(else_branch, line)
        end
      end
      nil
    end

    private def span_contains_line?(node : Crystal::ASTNode, line : Int32) : Bool
      start_line = node.location.try(&.line_number)
      return false unless start_line && start_line <= line
      end_line = node.end_location.try(&.line_number)
      end_line.nil? || line <= end_line
    end

    private def rescue_variable_location(rescue_node : Crystal::Rescue, name : String) : Crystal::Location?
      if loc = rescue_node.location
        line = @source.lines(chomp: false)[loc.line_number - 1]?
        if line
          if index = line.index(/(?<![\w@])#{Regex.escape(name)}(?![\w?!])/)
            return Crystal::Location.new(@file_uri.decoded_path, loc.line_number, index + 1)
          end
        end
      end
      nil
    end

    private def arg_name_location(arg : Crystal::Arg) : Crystal::Location?
      return unless loc = arg.location
      if !arg.external_name.empty? && arg.external_name != arg.name
        Crystal::Location.new(loc.filename, loc.line_number, loc.column_number + arg.external_name.size + 1)
      else
        loc
      end
    end

    private def named_argument_location(call : Crystal::Call, name : String) : Crystal::Location?
      found = nil.as(Crystal::Location?)
      walker = uninitialized Proc(Crystal::ASTNode, Nil)
      walker = ->(node : Crystal::ASTNode) do
        return if found
        case node
        when Crystal::Def
          if node.name == call.name
            if arg = node.args.find { |a| (!a.external_name.empty? ? a.external_name : a.name) == name || a.name == name }
              found = arg_name_location(arg)
            end
          end
        when Crystal::Expressions
          node.expressions.each { |e| walker.call(e) }
        when Crystal::ClassDef, Crystal::ModuleDef
          walker.call(node.body)
        when Crystal::VisibilityModifier
          walker.call(node.exp)
        end
      end
      walker.call(parsed_ast)
      found
    end

    private def enclosing_def_arg_location(node : Crystal::ASTNode, line : Int32, name : String) : Crystal::Location?
      found = nil.as(Crystal::Location?)
      walker = uninitialized Proc(Crystal::ASTNode, Nil)
      walker = ->(current : Crystal::ASTNode) do
        case current
        when Crystal::Def
          if span_contains_line?(current, line)
            if arg = current.args.find(&.name.==(name))
              found = arg_name_location(arg)
            elsif block_arg = current.block_arg
              found = block_arg.location if block_arg.name == name
            elsif inner = current.body
              walker.call(inner)
            end
          end
        when Crystal::ClassDef, Crystal::ModuleDef
          walker.call(current.body)
        when Crystal::Expressions
          current.expressions.each { |e| walker.call(e) }
        when Crystal::If, Crystal::Unless
          walker.call(current.then)
          current.else.try { |e| walker.call(e) }
        when Crystal::Block
          walker.call(current.body)
        when Crystal::Call
          current.block.try { |b| walker.call(b) }
        end
      end
      walker.call(node)
      found
    end

    private def visit_local_assignments(node : Crystal::ASTNode?, name : String, line : Int32) : Crystal::Location?
      node || return
      case node
      when Crystal::Expressions
        node.expressions.each do |expression|
          if location = visit_local_assignments(expression, name, line)
            return location
          end
        end
      when Crystal::Def
        return visit_local_assignments(node.body, name, line)
      when Crystal::If
        if location = visit_local_assignments(node.then, name, line)
          return location
        end
        visit_local_assignments(node.else, name, line)
      when Crystal::Unless
        if location = visit_local_assignments(node.then, name, line)
          return location
        end
        visit_local_assignments(node.else, name, line)
      when Crystal::While, Crystal::Until
        visit_local_assignments(node.body, name, line)
      when Crystal::Case
        node.whens.each do |when_node|
          if location = visit_local_assignments(when_node.body, name, line)
            return location
          end
        end
        visit_local_assignments(node.else, name, line)
      when Crystal::ExceptionHandler
        if location = visit_local_assignments(node.body, name, line)
          return location
        end
        if node.rescues
          node.rescues.not_nil!.each do |rescue_node|
            if rescue_node.name == name
              if location = rescue_variable_location(rescue_node, name)
                return location
              end
            end
            if location = visit_local_assignments(rescue_node.body, name, line)
              return location
            end
          end
        end
        visit_local_assignments(node.else, name, line)
      when Crystal::ProcLiteral
        if span_contains_line?(node, line)
          if arg = node.def.args.find(&.name.==(name))
            return arg.location
          end
        end
        visit_local_assignments(node.def.body, name, line)
      when Crystal::Block
        # A block parameter is a declaration only when the block contains
        # the cursor — otherwise the name refers to an outer local.
        if span_contains_line?(node, line)
          if arg = node.args.find(&.name.==(name))
            return arg.location
          end
        end
        visit_local_assignments(node.body, name, line)
      when Crystal::Call
        if block = node.block
          if location = visit_local_assignments(block, name, line)
            return location
          end
        end
        node.args.each do |arg|
          if location = visit_local_assignments(arg, name, line)
            return location
          end
        end
        nil
      when Crystal::Assign
        if target_location = assignment_target_location(node.target, name)
          return target_location
        end
        visit_local_assignments(node.value, name, line)
      when Crystal::OpAssign
        assignment_target_location(node.target, name)
      when Crystal::MultiAssign
        node.targets.each do |target|
          if target_location = assignment_target_location(target, name)
            return target_location
          end
        end
        nil
      when Crystal::TypeDeclaration
        assignment_target_location(node.var, name)
      when Crystal::UninitializedVar
        assignment_target_location(node.var, name)
      else
        nil
      end
    end

    private def assignment_target_location(target : Crystal::ASTNode, name : String) : Crystal::Location?
      case target
      when Crystal::Var
        target.location if target.name == name
      when Crystal::TupleLiteral
        # `(a, b) = tuple` destructures into a tuple of Vars.
        target.elements.each do |element|
          if location = assignment_target_location(element, name)
            return location
          end
        end
        nil
      else
        nil
      end
    end

    private def build_method_locations(methods : Array(MethodInfo)) : Array(LSP::Location)?
      locations = methods.compact_map do |method|
        start_location = method.name_location || method.location
        next unless start_location

        name_size = method.name_size.zero? ? method.name.size : method.name_size
        end_location = Crystal::Location.new(
          start_location.filename,
          start_location.line_number,
          start_location.column_number + name_size - 1,
        )

        lsp_location(start_location, end_location)
      end

      locations.empty? ? nil : locations
    end

    private def build_locations(definitions : Array(Crystal::Def)) : Array(LSP::Location)?
      locations = definitions.compact_map do |definition|
        name_location = definition.name_location || definition.location
        next unless name_location

        end_location = Crystal::Location.new(
          name_location.filename,
          name_location.line_number,
          name_location.column_number + definition.name.size - 1,
        )

        lsp_location(name_location, end_location)
      end

      locations.empty? ? nil : locations
    end

    private def build_type_locations(type_infos : Array(TypeDefInfo)) : Array(LSP::Location)?
      locations = type_infos.compact_map do |info|
        start_location = info.name_location || info.location
        next unless start_location

        end_location = Crystal::Location.new(
          start_location.filename,
          start_location.line_number,
          start_location.column_number + info.name_size - 1,
        )

        lsp_location(start_location, end_location)
      end

      locations.empty? ? nil : locations
    end

    private def lsp_location(start_location : Crystal::Location, end_location : Crystal::Location) : LSP::Location
      LSP::Location.new(
        uri: "file://#{start_location.original_filename}",
        range: LSP::Range.new(
          start: LSP::Position.new(line: start_location.line_number - 1, character: start_location.column_number - 1),
          end: LSP::Position.new(line: end_location.line_number - 1, character: end_location.column_number),
        ),
      )
    end

    private def def_infos : Array(DefInfo)
      infos = [] of DefInfo
      visit_defs(parsed_ast, infos)
      infos
    end

    private def visit_defs(node : Crystal::ASTNode, infos : Array(DefInfo), namespace : String? = nil)
      case node
      when Crystal::Expressions
        node.expressions.each { |expression| visit_defs(expression, infos, namespace) }
      when Crystal::ClassDef
        visit_defs(node.body, infos, qualify_type_name(node.name.to_s, namespace))
      when Crystal::ModuleDef
        visit_defs(node.body, infos, qualify_type_name(node.name.to_s, namespace))
      when Crystal::Def
        infos << DefInfo.new(owner: namespace, definition: node, class_method: !node.receiver.nil?)
      end
    end

    private def type_defs : Array(TypeDefInfo)
      infos = [] of TypeDefInfo
      visit_type_defs(parsed_ast, infos)
      infos
    end

    private def visit_type_defs(node : Crystal::ASTNode, infos : Array(TypeDefInfo), namespace : String? = nil)
      case node
      when Crystal::Expressions
        node.expressions.each { |expression| visit_type_defs(expression, infos, namespace) }
      when Crystal::ClassDef
        type_name = qualify_type_name(node.name.to_s, namespace)
        infos << TypeDefInfo.new(type_name, node.location, node.name_location, node.name.to_s.size)
        visit_type_defs(node.body, infos, type_name)
      when Crystal::ModuleDef
        type_name = qualify_type_name(node.name.to_s, namespace)
        infos << TypeDefInfo.new(type_name, node.location, node.name_location, node.name.to_s.size)
        visit_type_defs(node.body, infos, type_name)
      when Crystal::EnumDef
        type_name = qualify_type_name(node.name.to_s, namespace)
        infos << TypeDefInfo.new(type_name, node.location, node.name_location, node.name.to_s.size)
      when Crystal::AnnotationDef
        type_name = qualify_type_name(node.name.to_s, namespace)
        infos << TypeDefInfo.new(type_name, node.location, node.name_location, node.name.to_s.size)
      end
    end

    # A single definitions request can walk defs, type defs and ivar
    # declarations: parse the source once and reuse the AST.
    @parsed_ast : Crystal::ASTNode? = nil

    private def parsed_ast : Crystal::ASTNode
      @parsed_ast ||= begin
        parser = Crystal::Parser.new(@source)
        parser.wants_doc = false
        parser.filename = @file_uri.decoded_path
        parser.parse
      end
    end

    private def qualify_type_name(name : String, namespace : String?) : String
      return name if namespace.nil? || name.includes?("::")
      "#{namespace}::#{name}"
    end
  end
end
