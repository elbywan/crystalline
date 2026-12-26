require "lsp/server"
require "../source_mask"
require "../position_utils"
require "./occurrences"
require "./index"
require "./query"
require "./resolver"

module Crystalline::Lightweight
  # Highlights the occurrences of the symbol at a position.
  #
  # Locals/parameters come from `Occurrences` (exact parser scopes).
  # Instance variables are matched within their enclosing type, and methods
  # are matched against calls whose inferred receiver type is the method's
  # owner. The lightweight engine still has no general reference index for
  # arbitrary cross-file symbols.
  class DocumentHighlight
    def self.highlights(source : String, line_number : Int32, column_number : Int32) : Array(LSP::DocumentHighlight)?
      occurrences = Occurrences.at(source, line_number, column_number)
      if occurrences
        return occurrences.occurrences.map do |occurrence|
          LSP::DocumentHighlight.new(
            range: occurrence.range,
            kind: occurrence.write ? LSP::DocumentHighlightKind::Write : LSP::DocumentHighlightKind::Read,
          )
        end
      end

      new(source, line_number, column_number).non_local_highlights
    end

    @query : Query? = nil
    @query_built = false

    def initialize(@source : String, @line_number : Int32, @column_number : Int32)
    end

    def non_local_highlights : Array(LSP::DocumentHighlight)?
      line = @source.lines(chomp: false)[@line_number]?
      return unless line
      span = Resolver.token_span(line, @column_number)
      return unless span
      start_index, end_index = span
      return if SourceMask.new(@source).comment_or_string?(@line_number, start_index)
      token = line[start_index, end_index - start_index]?
      return unless token
      char_column = Resolver.normalized_column(line, @column_number) || start_index

      if Resolver.instance_var_name?(token)
        return field_highlights(token)
      end

      ast = parse_source
      return unless ast

      if method_definition_at(ast, token)
        return method_highlights(ast, token)
      end

      nil
    rescue Crystal::SyntaxException
      nil
    end

    private def query : Query?
      return @query if @query_built
      @query_built = true
      if index = Index.from_source(@source)
        @query = Query.new(index)
      end
      @query
    end

    private def parse_source : Crystal::ASTNode?
      Crystal::Parser.new(@source).parse
    rescue Crystal::SyntaxException
      nil
    end

    # Collect all occurrences of an instance variable inside the class
    # that owns the cursor's type (including shorthand initialize args and
    # `note.@field` / `&.@field` forms).
    private def field_highlights(token : String) : Array(LSP::DocumentHighlight)?
      ast = parse_source
      return unless ast
      start_line, end_line = enclosing_type_lines(ast, @line_number)
      start_line ||= 0
      end_line ||= @source.lines.size - 1

      pattern = /(?<![\w@])#{Regex.escape(token)}(?![\w?!])/
      highlights = [] of LSP::DocumentHighlight
      lines = @source.lines(chomp: false)
      (start_line..Math.min(end_line, lines.size - 1)).each do |line_index|
        line_text = lines[line_index]
        offset = 0
        while match = pattern.match(line_text, offset)
          match_start = match.begin.not_nil!
          match_end = match.end.not_nil!
          offset = match_end
          next if SourceMask.new(@source).comment_or_string?(line_index, match_start)
          start_character = PositionUtils.char_to_utf16_index(line_text, match_start)
          end_character = PositionUtils.char_to_utf16_index(line_text, match_end)
          highlights << LSP::DocumentHighlight.new(
            range: LSP::Range.new(
              start: LSP::Position.new(line: line_index, character: start_character),
              end: LSP::Position.new(line: line_index, character: end_character),
            ),
            kind: LSP::DocumentHighlightKind::Read,
          )
        end
      end
      return nil if highlights.empty?
      if highlights.any? { |highlight|
           highlight.range.start.line == @line_number &&
           @column_number >= highlight.range.start.character &&
           @column_number <= highlight.range.end.character
         }
        return highlights
      end
      nil
    end

    private def method_definition_at(ast : Crystal::ASTNode, token : String) : Bool
      finder = MethodDefinitionFinder.new(@line_number, @column_number, token)
      ast.accept(finder)
      finder.found
    end

    private def method_highlights(ast : Crystal::ASTNode, token : String) : Array(LSP::DocumentHighlight)?
      current_query = self.query || return
      # Find the owning type of the method definition at the cursor.
      owner_finder = EnclosingTypeFinder.new(@line_number, @column_number)
      ast.accept(owner_finder)
      owner = owner_finder.name || return
      namespace = owner_finder.namespace

      highlights = [] of LSP::DocumentHighlight
      # The definition itself (and same-named definitions on the same owner).
      def_finder = MethodDefinitionCollector.new(token)
      ast.accept(def_finder)
      def_finder.definitions.each do |definition, definition_owner|
        resolved_owner = definition_owner || namespace
        next unless resolved_owner == owner || resolved_owner.try(&.split("::").last) == owner.split("::").last
        if loc = definition.name_location || definition.location
          start_line = loc.line_number - 1
          start_col = loc.column_number - 1
          end_col = start_col + definition.name.size
          highlights << highlight_range(start_line, start_col, end_col, :text_utf16)
        end
      end

      # Calls resolving to that owner/method.
      call_finder = MethodCallCollector.new(token)
      ast.accept(call_finder)
      lines = @source.lines(chomp: false)
      call_finder.calls.each do |call|
        next unless call.name_location
        call_line = call.name_location.not_nil!.line_number - 1
        next unless line_text = lines[call_line]?
        call_col = call.name_location.not_nil!.column_number - 1

        matches_owner = if object = call.obj
                          receiver_text = object.to_s
                          # Use the source prefix up to the dot directly.
                          dot_index = line_text.rindex('.', call_col)
                          next unless dot_index
                          receiver_prefix = line_text[0, dot_index]
                          receiver = Resolver.receiver_from_line_prefix(@source, call_line, receiver_prefix)
                          types, _ = Resolver.receiver_types(@source, call_line, dot_index, receiver, current_query)
                          types.any? { |type_name| type_name == owner || type_name.split("::").last == owner.split("::").last }
                        else
                          infer = Inference.for(@source, call_line + 1, call_col + 1, current_query)
                          types = infer.try(&.self_types[0]) || [] of String
                          types.any? { |type_name| type_name == owner || type_name.split("::").last == owner.split("::").last }
                        end
        next unless matches_owner

        start_character = PositionUtils.char_to_utf16_index(line_text, call_col)
        end_character = PositionUtils.char_to_utf16_index(line_text, call_col + token.size)
        highlights << LSP::DocumentHighlight.new(
          range: LSP::Range.new(
            start: LSP::Position.new(line: call_line, character: start_character),
            end: LSP::Position.new(line: call_line, character: end_character),
          ),
          kind: LSP::DocumentHighlightKind::Read,
        )
      end

      return nil if highlights.empty?
      highlights
    end

    private def highlight_range(line : Int32, start_col : Int32, end_col : Int32, _kind) : LSP::DocumentHighlight
      line_text = @source.lines(chomp: false)[line]? || ""
      start_character = PositionUtils.char_to_utf16_index(line_text, start_col)
      end_character = PositionUtils.char_to_utf16_index(line_text, end_col)
      LSP::DocumentHighlight.new(
        range: LSP::Range.new(
          start: LSP::Position.new(line: line, character: start_character),
          end: LSP::Position.new(line: line, character: end_character),
        ),
        kind: LSP::DocumentHighlightKind::Read,
      )
    end

    private def enclosing_type_lines(ast : Crystal::ASTNode, line : Int32) : {Int32?, Int32?}
      finder = TypeSpanFinder.new(line)
      ast.accept(finder)
      {finder.start_line, finder.end_line}
    end

    class MethodDefinitionFinder < Crystal::Visitor
      getter found = false

      def initialize(@line : Int32, @character : Int32, @token : String)
      end

      def visit(node : Crystal::Def)
        if loc = node.name_location
          if loc.line_number - 1 == @line
            col = loc.column_number - 1
            if node.name == @token && @character.in?(col...(col + @token.size))
              @found = true
            end
          end
        end
        true
      end

      def visit(node : Crystal::ASTNode)
        true
      end
    end

    class EnclosingTypeFinder < Crystal::Visitor
      getter name : String? = nil
      getter namespace : String? = nil

      def initialize(@line : Int32, @character : Int32)
      end

      def visit(node : Crystal::ClassDef | Crystal::ModuleDef | Crystal::EnumDef | Crystal::LibDef | Crystal::CStructOrUnionDef | Crystal::AnnotationDef)
        if contains?(node, @line, @character)
          parent = @name
          node_name = node.responds_to?(:name) ? node.name.to_s : ""
          @name = parent ? "#{parent}::#{node_name}" : node_name
          @namespace = @name
        end
        true
      end

      def visit(node : Crystal::ASTNode)
        true
      end

      private def contains?(node : Crystal::ASTNode, line : Int32, character : Int32) : Bool
        start_loc = node.location
        end_loc = node.end_location
        return false unless start_loc
        start_line = start_loc.line_number - 1
        return false if line < start_line
        if end_loc
          end_line = end_loc.line_number - 1
          return false if line > end_line
        end
        true
      end
    end

    class TypeSpanFinder < Crystal::Visitor
      getter start_line : Int32? = nil
      getter end_line : Int32? = nil

      def initialize(@line : Int32)
      end

      def visit(node : Crystal::ClassDef | Crystal::ModuleDef | Crystal::EnumDef | Crystal::LibDef | Crystal::CStructOrUnionDef)
        if loc = node.location
          end_loc = node.end_location
          if end_loc && (@line + 1) >= loc.line_number && (@line + 1) <= end_loc.line_number
            @start_line = loc.line_number - 1
            @end_line = end_loc.line_number - 1
          end
        end
        true
      end

      def visit(node : Crystal::ASTNode)
        true
      end
    end

    class MethodDefinitionCollector < Crystal::Visitor
      getter definitions = [] of {Crystal::Def, String?}

      def initialize(@name : String)
        @scopes = [] of String
      end

      def visit(node : Crystal::ClassDef | Crystal::ModuleDef)
        name = node.responds_to?(:name) ? node.name.to_s : ""
        @scopes << (@scopes.empty? ? name : "#{@scopes.last}::#{name}")
        true
      end

      def end_visit(node : Crystal::ClassDef | Crystal::ModuleDef)
        @scopes.pop
      end

      def visit(node : Crystal::Def)
        if node.name == @name
          @definitions << {node, @scopes.last?}
        end
        true
      end

      def visit(node : Crystal::ASTNode)
        true
      end
    end

    class MethodCallCollector < Crystal::Visitor
      getter calls = [] of Crystal::Call

      def initialize(@name : String)
      end

      def visit(node : Crystal::Call)
        if node.name == @name
          @calls << node
        end
        true
      end

      def visit(node : Crystal::ASTNode)
        true
      end
    end
  end
end
