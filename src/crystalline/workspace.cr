require "uri"
require "yaml"
require "./text_document"
require "./progress"
require "./project"
require "./result_cache"
require "./lightweight/completion"
require "./lightweight/hover"
require "./lightweight/definitions"
require "./analysis/*"

class Crystalline::Workspace
  # The previous compilation results, indexed by compilation entry point.
  @result_cache : Crystalline::ResultCache = Crystalline::ResultCache.new
  # Last successful semantic analysis results, used as a fast fallback for interactive features.
  # The cache survives document edits (only the compile-result dedup cache is invalidated);
  # semantic_cache_allowed? refuses to serve files that changed on disk after the compile.
  @semantic_cache : Hash(String, Crystal::Compiler::Result) = {} of String => Crystal::Compiler::Result
  # On-disk modification time of every source file at the last successful compile.
  @compiled_source_mtimes : Hash(String, Time) = {} of String => Time
  # Lightweight queries per open document, keyed by (uri, version). Each one
  # shares the project index and overlays only the document's own source, so
  # rebuilding one is cheap and must not happen per request.
  @query_cache = {} of String => {Int32, Crystalline::Lightweight::Query}
  @query_cache_lock = Mutex.new
  # Guards @opened_documents against the background query warm-up, which runs
  # on the compile execution context while the main context mutates the map.
  @documents_mutex = Mutex.new
  # The workspace filesystem uri.
  getter root_uri : URI?
  # A list of documents that are openened in the text editor.
  getter opened_documents = {} of String => TextDocument
  # A list of projects in this workspace
  getter projects = [] of Project

  def initialize(server : LSP::Server, root_uri : String?)
    if (@root_uri = root_uri.try &->URI.parse(String))
      @projects = Project.find_in_workspace_root @root_uri.not_nil!
      if @projects.size > 0
        LSP::Log.info {
          <<-LOG
          "[workspace] Found projects:
          #{@projects.map(&.root_uri.decoded_path).join('\n')}
          LOG
        }
      end
    end
  end

  def open_document(params : LSP::DidOpenTextDocumentParams)
    raw_uri = params.text_document.uri
    uri = URI.parse(raw_uri)
    project = project_for_file(uri)
    document = TextDocument.new(uri, project, params.text_document.text)
    @documents_mutex.synchronize { @opened_documents[raw_uri] = document }
  end

  def update_document(server : LSP::Server, params : LSP::DidChangeTextDocumentParams)
    file_uri = params.text_document.uri
    parsed_uri = URI.parse(file_uri)
    document = @opened_documents[file_uri]?

    document.try { |opened_document|
      content_changes = params.content_changes.map { |change|
        {change.text, change.range}
      }
      opened_document.update_contents(content_changes, version: params.text_document.version)
    }

    @result_cache.invalidate(file_uri)
    invalidate_project_caches(parsed_uri, document)
    # Any open document can contribute declarations consumed by another
    # document's lightweight query, so invalidate every cached query.
    @query_cache_lock.synchronize { @query_cache.clear }
  end

  def close_document(server : LSP::Server, params : LSP::DidCloseTextDocumentParams)
    file_uri = params.text_document.uri
    parsed_uri = URI.parse(file_uri)
    document = @documents_mutex.synchronize { @opened_documents.delete(params.text_document.uri) }
    @result_cache.invalidate(file_uri)
    # The parsed source index snapshots disk state: a saved or closed file
    # may have changed on disk, so the next query rebuilds it.
    project_for_file(parsed_uri).try(&.source_index = nil)
    invalidate_project_caches(parsed_uri, document)
    @query_cache_lock.synchronize { @query_cache.clear }
    Diagnostics.new.init_value(file_uri).publish(server) unless document.try(&.project?)
  end

  def save_document(server : LSP::Server, params : LSP::DidSaveTextDocumentParams)
    file_uri = params.text_document.uri
    parsed_uri = URI.parse(file_uri)
    document = @opened_documents[file_uri]?

    document.try &.mark_saved
    @result_cache.invalidate(file_uri)
    # The file changed on disk: the parsed source index is stale until it
    # is rebuilt (or the compile replaces it with the semantic index).
    project_for_file(parsed_uri).try(&.source_index = nil)
    invalidate_project_caches(parsed_uri, document)
    @query_cache_lock.synchronize { @query_cache.clear }
  end

  def format_document(params : LSP::DocumentFormattingParams) : {String, TextDocument}?
    @opened_documents[params.text_document.uri]?.try { |document|
      {Crystal.format(document.contents), document}
    }
  rescue e
    # swallow exceptions silently
  end

  def format_document(params : LSP::DocumentRangeFormattingParams) : {String, TextDocument}?
    @opened_documents[params.text_document.uri]?.try { |document|
      range = params.range
      contents_lines = document.contents.lines(chomp: false)[range.start.line..range.end.line]
      contents_lines[-1] = contents_lines.last[...range.end.character] if range.end.character > 0
      contents_lines[0] = contents_lines.first[range.start.character...]
      {Crystal.format(contents_lines.join), document}
    }
  rescue e
    # swallow exceptions silently
  end

  # Run a top level semantic analysis to compute dependencies.
  def recalculate_dependencies(server, project)
    return unless (target = project.entry_point?)

    LSP::Log.info { "[compile] dependency recalculation: #{target.decoded_path}" }
    lib_path = project.default_lib_path
    Analysis.compile(server, target, lib_path: lib_path, ignore_diagnostics: true, wants_doc: true, top_level: true, compiler_flags: project.flags).try { |result|
      project.dependencies = result.program.requires
      # Build the summary and index off the event loop: they walk the whole
      # typed program. The top-level pass gives the compiler-derived method
      # restrictions and block contracts within seconds, before the full
      # compile finishes.
      summary, index = Analysis.run_dedicated do
        {
          Crystalline::Lightweight::Summary.from_result(result),
          Crystalline::Lightweight::Index.from_program(result.program),
        }
      end
      project.semantic_summary = summary
      project.lightweight_index = index
      @query_cache_lock.synchronize { @query_cache.clear }
      warm_query_cache
    }
  rescue
    nil
  end

  # Allow one compilation at a time.
  class_getter compilation_lock = Mutex.new

  # Use the crystal compiler to typecheck the program.
  def compile(
    server : LSP::Server,
    file_uri : URI,
    *,
    ignore_diagnostics = server.client_capabilities.ignore_diagnostics?,
    ignore_cached_result = false,
    wants_doc = false,
    top_level = false,
    discard_nil_cached_result = false,
  )
    @projects.each do |project|
      # If the project has less than 1 dependency, it could mean that the last
      # dependency calculation failed (likely because of a syntax error). So we
      # try again.
      recalculate_dependencies(server, project) if project.dependencies.size < 2
    end

    project = Project.best_fit_for_file(@projects, file_uri)

    # LSP::Log.info { "Compiling #{file_uri}, project: #{project.try(&.root_uri.decoded_path)}" }

    if project && (entry_point = project.entry_point?)
      target = entry_point
      progress = Progress.new(
        token: "workspace/compile",
        title: "Building project",
        message: target.decoded_path
      )
    else
      # The file is not a project dependency.
      target = file_uri.not_nil!
      progress = Progress.new(
        token: "workspace/compile",
        title: "Building",
        message: target.decoded_path
      )
    end

    target_string = target.to_s
    LSP::Log.info do
      source_kind = if top_level
                      "top-level"
                    else
                      "filesystem"
                    end
      "[compile] request: target=#{target.decoded_path} source=#{source_kind} ignore_cached=#{ignore_cached_result} discard_nil_cached=#{discard_nil_cached_result}"
    end
    # Check if we can serve the result from the cache.
    if !ignore_cached_result && @result_cache.exists?(target_string) && !@result_cache.invalidated?(target_string)
      cached_result = @result_cache.get(target_string)
      LSP::Log.info { "[compile] cache hit: #{target.decoded_path}" }
      return cached_result unless cached_result.nil? && discard_nil_cached_result
    end

    # Wait for pending compilations to finish…
    @@compilation_lock.synchronize do
      # Check again the cache in case some previous compilation that ran while waiting for the mutex to unlock is still valid.
      if !ignore_cached_result && @result_cache.exists?(target_string) && !@result_cache.invalidated?(target_string)
        cached_result = @result_cache.get(target_string)
        LSP::Log.info { "[compile] cache hit after wait: #{target.decoded_path}" }
        return cached_result unless cached_result.nil? && discard_nil_cached_result
      end

      # Buffered: when the compilation outlives the timeout below, nobody is left
      # to receive the result and an unbuffered channel would block its fiber forever.
      sync_channel = Channel(Crystal::Compiler::Result?).new(1)

      progress.report(server) do
        # Store the start of the compilation.
        compilation_start = @result_cache.monotonic_now

        lib_path = project.try(&.default_lib_path)
        LSP::Log.info { "[compile] analysis start: #{target.decoded_path}" }
        result = Analysis.compile(server, target, lib_path: lib_path, ignore_diagnostics: ignore_diagnostics, wants_doc: wants_doc, top_level: top_level, compiler_flags: project.try(&.flags) || [] of String)
        # Store the result in the cache, unless a client event invalided the previous cache.
        # For instance if a compilation is running, but the user saved the document in the meantime (before completion)
        # then we discard the result because it is already outdated.
        @result_cache.set(target_string, result, unless_invalidated_since: compilation_start)

        if result && !top_level && !@result_cache.invalidated?(target_string)
          # Build the summary and index off the event loop: they walk the
          # whole typed program.
          summary, index = Analysis.run_dedicated do
            {
              Crystalline::Lightweight::Summary.from_result(result),
              Crystalline::Lightweight::Index.from_program(result.program),
            }
          end

          # A client event may have invalidated the compile while the
          # index/summary were being built: only publish when still relevant.
          unless @result_cache.invalidated?(target_string)
            @semantic_cache[target_string] = result
            stamp_compiled_sources(result)
            project.try &.semantic_summary = summary
            project.try { |p| p.lightweight_index = index }
            # The project index changed: cached lightweight queries are stale.
            @query_cache_lock.synchronize { @query_cache.clear }
            warm_query_cache
          end
        end

        if result
          if project.try(&.entry_point?)
            # Store the project dependencies.
            project.not_nil!.dependencies = result.program.requires
          end
          "Completed successfully."
        else
          "Completed with errors."
        end
      ensure
        sync_channel.send(result)
      end

      select
      when result = sync_channel.receive
        result
        # Just in case…
      when timeout 120.seconds
        progress.send_progress_end(server)
        nil
      end
    end
  end

  private def project_for_file(file_uri : URI) : Project?
    Project.best_fit_for_file(@projects, file_uri)
  end

  private def lightweight_query_for(document : TextDocument) : Crystalline::Lightweight::Query?
    cache_key = document.uri.to_s
    @query_cache_lock.synchronize do
      if cached = @query_cache[cache_key]?
        return cached[1] if cached[0] == document.version_number
      end
    end

    project = document.project? || Project.best_fit_for_file(@projects, document.uri, require_dependency: false)
    current_path = document.uri.decoded_path
    compiled = project.try(&.lightweight_index)

    query = if project && (project_index = compiled)
              overlay = lightweight_overlay_for(document, project, include_current: document.dirty?)
              if overlay
                Crystalline::Lightweight::Query.new(project_index, project.semantic_summary, secondary: Crystalline::Lightweight::PreludeIndex.get, overlay: overlay, current_path: current_path)
              else
                # A clean document matches the compiled sources: the project
                # index is authoritative, no overlay needed.
                Crystalline::Lightweight::Query.new(project_index, project.semantic_summary, secondary: Crystalline::Lightweight::PreludeIndex.get, current_path: current_path)
              end
            end

    overlay = lightweight_overlay_for(document, project, include_current: true) unless query

    query ||= begin
      # Before the project index exists (no compile yet), the base index is
      # the project's own source files parsed from disk (or from dirty open
      # buffers via the overlay), so project receivers resolve from the very
      # first keystroke. The stdlib prelude is layered underneath.
      project_index = project.try(&.source_index)
      if overlay
        if project_index
          if prelude = Crystalline::Lightweight::PreludeIndex.get
            Crystalline::Lightweight::Query.new(project_index, secondary: prelude, overlay: overlay, current_path: current_path)
          else
            Crystalline::Lightweight::Query.new(project_index, overlay: overlay, current_path: current_path)
          end
        elsif prelude = Crystalline::Lightweight::PreludeIndex.get
          Crystalline::Lightweight::Query.new(prelude, overlay: overlay, current_path: current_path)
        else
          Crystalline::Lightweight::Query.new(overlay, current_path: current_path)
        end
      elsif project_index
        if prelude = Crystalline::Lightweight::PreludeIndex.get
          Crystalline::Lightweight::Query.new(project_index, secondary: prelude, current_path: current_path)
        else
          Crystalline::Lightweight::Query.new(project_index, current_path: current_path)
        end
      else
        source_index = Crystalline::Lightweight::Index.from_source(fix_source(document.contents), document.uri.decoded_path)
        if source_index
          if prelude = Crystalline::Lightweight::PreludeIndex.get
            Crystalline::Lightweight::Query.new(prelude, overlay: source_index, current_path: current_path)
          else
            Crystalline::Lightweight::Query.new(source_index, current_path: current_path)
          end
        end
      end
    end

    @query_cache_lock.synchronize do
      if query
        @query_cache[cache_key] = {document.version_number, query}
      else
        @query_cache.delete(cache_key)
      end
    end
    query
  end

  # Build a combined overlay from every dirty open document belonging to the
  # same project. Parsing all dirty buffers together keeps cross-file edits
  # (e.g. a helper method edited in a required file) visible in the querying
  # document. The overlay keeps the current document's path for file-local
  # visibility checks while its declarations carry per-file origins.
  private def lightweight_overlay_for(document : TextDocument, project : Project?, *, include_current : Bool) : Crystalline::Lightweight::Index?
    current_path = document.uri.decoded_path
    project_root = project.try(&.root_uri.decoded_path)
    documents = @documents_mutex.synchronize { @opened_documents.values.dup }
    indexes = [] of Crystalline::Lightweight::Index

    documents.each do |doc|
      path = doc.uri.decoded_path
      is_current = path == current_path
      next unless is_current ? include_current : doc.dirty?
      if project_root && !is_current && !path.starts_with?(project_root + File::SEPARATOR)
        next
      end
      source = fix_source(doc.contents)
      if index = Crystalline::Lightweight::Index.from_source(source, path, follow_requires: false)
        index.source_texts[File.expand_path(path)] = source
        indexes << index
      end
    end

    return if indexes.empty?
    merged = indexes.size == 1 ? indexes.first : Crystalline::Lightweight::Index.merge(indexes)
    merged.source_path = current_path
    merged
  end

  # Rebuild the cached lightweight query of every opened document in the
  # background, so the first interactive request after a compile does not pay
  # the project-index merge. Runs on the compile context: snapshot the open
  # documents under a lock before touching them.
  private def warm_query_cache
    spawn do
      documents = @documents_mutex.synchronize { @opened_documents.values.dup }
      documents.each do |document|
        lightweight_query_for(document)
      end
    end
  end

  private def semantic_cache_key(file_uri : URI) : String
    if (project = project_for_file(file_uri)) && (entry_point = project.entry_point?)
      entry_point.to_s
    else
      file_uri.to_s
    end
  end

  private def invalidate_project_caches(file_uri : URI, document : TextDocument?)
    cache_keys = Set(String).new

    document.try(&.project?).try(&.entry_point?).try { |entry|
      cache_keys << entry.to_s
    }

    project_for_file(file_uri).try(&.entry_point?).try { |entry|
      cache_keys << entry.to_s
    }

    # The semantic cache is intentionally kept across edits: it holds the
    # last successful compile and semantic_cache_allowed? refuses to serve
    # it for files that changed since.
    cache_keys.each do |cache_key|
      @result_cache.invalidate(cache_key)
    end
  end

  private def semantic_cache_allowed?(file_uri : URI) : Bool
    document = @opened_documents[file_uri.to_s]?
    return false if document.try(&.dirty?)

    # The semantic cache holds the last successful compile. Only serve it
    # for files whose on-disk content is the one that was compiled, so a
    # save whose compile failed (or an external edit) cannot poison other
    # files' requests with stale results.
    return true unless file_uri.scheme == "file"

    path = file_uri.decoded_path
    mtime = @compiled_source_mtimes[path]?
    return true unless mtime

    File.info(path).modification_time == mtime
  rescue File::NotFoundError
    false
  end

  private def stamp_compiled_sources(result : Crystal::Compiler::Result)
    stamps = {} of String => Time
    result.program.requires.each do |filename|
      begin
        stamps[filename] = File.info(filename).modification_time
      rescue File::NotFoundError
      end
    end
    @compiled_source_mtimes = stamps
  end

  private def append_markdown_doc(contents : Array(String), doc : String?)
    if doc
      contents << "----------"
      contents << <<-MARKDOWN
      #{doc}
      MARKDOWN
    end
  end

  private def code_markdown(str : String?, *, language = "") : String
    if str
      <<-MARKDOWN
      ```#{language}
      #{str}
      ```
      MARKDOWN
    else
      ""
    end
  end

  def hover(server : LSP::Server, file_uri : URI, position : LSP::Position)
    if text_document = @opened_documents[file_uri.to_s]?
      source = fix_source(text_document.contents)
      if query = lightweight_query_for(text_document)
        hover, reason = Crystalline::Lightweight::Hover.hover_and_reason(source, position.line, position.character, query)
        if hover
          LSP::Log.info { "[hover] lightweight hit: #{file_uri.decoded_path}:#{position.line}:#{position.character}" }
          return hover
        end

        LSP::Log.info { "[hover] lightweight miss: #{file_uri.decoded_path}:#{position.line}:#{position.character} reason=#{reason}" }
      else
        LSP::Log.info { "[hover] lightweight miss: #{file_uri.decoded_path}:#{position.line}:#{position.character} reason=no lightweight query" }
      end
    end

    unless semantic_cache_allowed?(file_uri)
      LSP::Log.info { "[hover] bail on dirty buffer: #{file_uri.decoded_path}:#{position.line}:#{position.character}" }
      return
    end

    result = @semantic_cache[semantic_cache_key(file_uri)]?
    unless result
      LSP::Log.info { "[hover] bail without compile: #{file_uri.decoded_path}:#{position.line}:#{position.character}" }
      return
    end

    LSP::Log.info { "[hover] semantic cache hit: #{file_uri.decoded_path}:#{position.line}:#{position.character}" }
    location = Crystal::Location.new(
      file_uri.decoded_path,
      line_number: position.line + 1,
      column_number: position.character + 1
    )
    result.try { |r|
      Analysis.nodes_at_cursor(r, location)
    }.try do |nodes, _context|
      n = nodes.last?
      contents = [] of String

      # LSP::Log.info { "Node at cursor: #{n}" }
      # LSP::Log.info { "Node class: #{n.class}" }
      # LSP::Log.info { "Node expansion: #{n.expanded if n.responds_to? :expanded}" }
      # LSP::Log.info { "Node type: #{n.try &.type?}" }
      # LSP::Log.info { "Node type class: #{n.try &.type?.try &.class}" }
      # LSP::Log.info { "Nodes classes: #{nodes.map &.class}" }
      # LSP::Log.info { "Context: #{_context}" }

      if n.is_a? Crystal::Def || n.is_a? Crystal::Macro
        contents << code_markdown(Utils.format_def(n), language: "crystal")
        append_markdown_doc contents, n.doc
      elsif (n.is_a? Crystal::MacroExpression || n.is_a? Crystal::MacroIf) && n.expanded
        contents << code_markdown(n.expanded.to_s, language: "crystal")
      elsif n.responds_to? :resolved_type
        str = ""
        if n.responds_to? :name
          str += "#{n.name}: #{n.resolved_type}"
        else
          str += n.resolved_type.to_s
          str = n.to_s if str.empty?
        end
        contents << code_markdown(str, language: "crystal")
        append_markdown_doc contents, n.resolved_type.doc
      elsif n.is_a? Crystal::Call
        if (definition = n.target_defs.try &.first?)
          contents << code_markdown(Utils.format_def(definition), language: "crystal")
        elsif n.expanded && n.expanded_macro
          contents << code_markdown(n.expanded.to_s, language: "crystal")
        end
        append_markdown_doc contents, (definition || n.expanded_macro).try &.doc
      elsif n.is_a? Crystal::Path
        node_type = n.type? || Utils.resolve_path(n, nodes)
        if node_type
          contents << code_markdown(node_type.to_s, language: "crystal")
          append_markdown_doc contents, node_type.doc
        end
      elsif n
        str = ""
        if n.responds_to? :name
          str += "#{n.name}: #{n.type? || "?"}"
        else
          str += n.type?.to_s
          str = n.to_s if str.empty?
        end
        contents << code_markdown(str, language: "crystal")
        append_markdown_doc contents, n.doc
      end

      LSP::Hover.new(
        contents: LSP::MarkupContent.new(
          kind: LSP::MarkupKind::MarkDown,
          value: contents.join "\n",
        ),
      )
    end
  rescue
    nil
  end

  def definitions(server : LSP::Server, file_uri : URI, position : LSP::Position)
    if text_document = @opened_documents[file_uri.to_s]?
      source = fix_source(text_document.contents)
      query = lightweight_query_for(text_document)
      locations, reason = Crystalline::Lightweight::Definitions.definitions_and_reason(source, file_uri, position.line, position.character, query)
      if locations
        LSP::Log.info { "[definitions] lightweight hit: #{file_uri.decoded_path}:#{position.line}:#{position.character}" }
        return locations
      end

      LSP::Log.info { "[definitions] lightweight miss: #{file_uri.decoded_path}:#{position.line}:#{position.character} reason=#{reason}" }
    end

    unless semantic_cache_allowed?(file_uri)
      LSP::Log.info { "[definitions] bail on dirty buffer: #{file_uri.decoded_path}:#{position.line}:#{position.character}" }
      return
    end

    result = @semantic_cache[semantic_cache_key(file_uri)]?
    unless result
      LSP::Log.info { "[definitions] bail without compile: #{file_uri.decoded_path}:#{position.line}:#{position.character}" }
      return
    end

    LSP::Log.info { "[definitions] semantic cache hit: #{file_uri.decoded_path}:#{position.line}:#{position.character}" }

    location = Crystal::Location.new(
      file_uri.decoded_path,
      line_number: position.line + 1,
      column_number: position.character + 1
    )
    result.try { |r|
      Analysis.definitions_at_cursor(r, location)
    }.try do |definitions|
      node = definitions.node
      definitions.locations.try &.map { |start_loc, end_loc|
        if node.is_a? Crystal::Path || node.is_a? Crystal::Require
          target_uri = "file://#{start_loc.original_filename}"
          origin_location = node.location.not_nil!
          origin_end_location = definitions.node.end_location || Crystal::Location.new(
            file_uri.decoded_path,
            line_number: origin_location.line_number + 1,
            column_number: 0
          )

          origin_selection_range = LSP::Range.new(
            start: LSP::Position.new(line: origin_location.line_number - 1, character: origin_location.column_number - 1),
            end: LSP::Position.new(line: origin_end_location.line_number - 1, character: origin_end_location.column_number),
          )
          target_range = LSP::Range.new(
            start: LSP::Position.new(line: start_loc.line_number - 1, character: start_loc.column_number - 1),
            end: LSP::Position.new(line: end_loc.line_number - 1, character: end_loc.column_number),
          )

          LSP::LocationLink.new(
            target_uri: target_uri,
            origin_selection_range: origin_selection_range,
            target_range: target_range,
            target_selection_range: target_range,
          )
        else
          LSP::Location.new(
            uri: "file://#{start_loc.original_filename}",
            range: LSP::Range.new(
              start: LSP::Position.new(line: start_loc.line_number - 1, character: start_loc.column_number - 1),
              end: LSP::Position.new(line: end_loc.line_number - 1, character: end_loc.column_number),
            ),
          )
        end
      }
    end
  rescue
    nil
  end

  def completion(server : LSP::Server, file_uri : URI, position : LSP::Position, trigger_character : String?)
    text_document = @opened_documents[file_uri.to_s]?
    return unless text_document

    document_lines = fix_source(text_document.contents).lines(chomp: false)
    completion_context = CompletionContext.detect(document_lines[position.line], position.character, trigger_character)
    return unless completion_context

    trigger_character = completion_context.trigger_character

    if query = lightweight_query_for(text_document)
      completion_items, reason = Crystalline::Lightweight::Completion.complete_and_reason(document_lines.join, position.line, completion_context, query)
      if completion_items
        # A resolved completion may legitimately be empty (e.g. no ivars
        # match a fragment): only a miss (nil) falls through to the
        # compiled fallback.
        LSP::Log.info { "[completion] lightweight hit: #{file_uri.decoded_path}:#{position.line}:#{position.character} items=#{completion_items.size}" }
        return build_completion_list(completion_items)
      end

      LSP::Log.info { "[completion] lightweight miss: #{file_uri.decoded_path}:#{position.line}:#{position.character} reason=#{reason}" }
    else
      LSP::Log.info { "[completion] lightweight miss: #{file_uri.decoded_path}:#{position.line}:#{position.character} reason=no lightweight query" }
    end

    location = Crystal::Location.new(
      file_uri.decoded_path,
      line_number: position.line + 1,
      column_number: completion_context.analysis_column,
    )

    unless semantic_cache_allowed?(file_uri)
      LSP::Log.info { "[completion] bail on dirty buffer: #{file_uri.decoded_path}:#{position.line}:#{position.character}" }
      return
    end

    result = @semantic_cache[semantic_cache_key(file_uri)]?
    unless result
      LSP::Log.info { "[completion] bail without compile: #{file_uri.decoded_path}:#{position.line}:#{position.character}" }
      return
    end

    LSP::Log.info { "[completion] semantic cache hit: #{file_uri.decoded_path}:#{position.line}:#{position.character}" }

    nodes, _ = Analysis.nodes_at_cursor(result, location)
    nodes.last?.try do |n|
      completion_items = [] of LSP::CompletionItem

      # LSP::Log.info { "Node at cursor: #{n}" }
      # LSP::Log.info { "Node class: #{n.class}" }
      # LSP::Log.info { "Node type: #{n.type?}" }
      # LSP::Log.info { "Node type class: #{n.type?.try &.class}" }
      # LSP::Log.info { "Node type defs: #{n.type?.try &.defs}" }

      range = completion_context.completion_range(position.line)

      case trigger_character
      when "."
        node_type = n.type?
        node_type = node_type.base_type if node_type.responds_to? :base_type

        # We are looking for methods…
        if node_type.responds_to? :defs
          Analysis.all_defs(node_type.not_nil!).each { |def_name, definition, owner_type, nesting|
            owner_prefix = "*Inherited from: #{owner_type.name}*\n\n" if owner_type.responds_to? :name && owner_type != n.type
            owner_prefix ||= ""
            documentation = (owner_prefix + (definition.doc || ""))

            text_edit = LSP::TextEdit.new(
              range: range,
              new_text: def_name,
            )

            completion_items << LSP::CompletionItem.new(
              label: Utils.format_def(definition, short: true),
              insert_text: def_name,
              kind: LSP::CompletionItemKind::Function,
              filter_text: def_name,
              detail: Utils.format_def(definition),
              text_edit: text_edit,
              sort_text: (nesting + 1).chr.to_s + def_name,
              documentation: documentation.try { |doc|
                LSP::MarkupContent.new(
                  kind: LSP::MarkupKind::MarkDown,
                  value: doc,
                )
              },
            )
          }

          Analysis.all_macros(n.type).each { |macro_name, macro_def, owner_type, nesting|
            owner_prefix = "*Inherited from: #{owner_type.name}*\n\n" if owner_type.responds_to? :name && owner_type != n.type
            owner_prefix ||= ""
            documentation = (owner_prefix + (macro_def.doc || ""))

            text_edit = LSP::TextEdit.new(
              range: range,
              new_text: macro_name,
            )

            completion_items << LSP::CompletionItem.new(
              label: Utils.format_def(macro_def, short: true),
              insert_text: macro_name,
              kind: LSP::CompletionItemKind::Method,
              filter_text: macro_name,
              detail: Utils.format_def(macro_def),
              text_edit: text_edit,
              sort_text: (nesting + 1).chr.to_s + macro_name,
              documentation: documentation.try { |doc|
                LSP::MarkupContent.new(
                  kind: LSP::MarkupKind::MarkDown,
                  value: doc,
                )
              },
            )
          }
        end
      when ":"
        # We are looking for module types…
        node_type = n.type?

        if n.is_a? Crystal::Path
          node_type ||= Utils.resolve_path(n, nodes)
        end

        if node_type.is_a? Crystal::MetaclassType
          node_type = node_type.instance_type

          Analysis.all_submodules(result, node_type).uniq(&.to_s).each { |type|
            type_string = type.to_s

            text_edit = LSP::TextEdit.new(
              range: range,
              new_text: type_string.lchop(node_type.to_s).lchop(trigger_character || ':'),
            )

            completion_items << LSP::CompletionItem.new(
              label: type_string,
              text_edit: text_edit,
              kind: Crystalline::Utils.map_completion_kind(type, default: LSP::CompletionItemKind::Module),
              documentation: type.doc.try { |doc|
                LSP::MarkupContent.new(
                  kind: LSP::MarkupKind::MarkDown,
                  value: doc,
                )
              },
            )
          }
        end
      else
        # Context autocompletion.
        context = Analysis.context_at(result, location)
        if trigger_character == "@"
          context.try &.select!(&.starts_with?("@"))
        end
        context.try &.each { |name, type|
          label = "#{name} : #{type}"
          text_edit = LSP::TextEdit.new(
            range: range,
            new_text: name.lchop(trigger_character || ""),
          )
          completion_items << LSP::CompletionItem.new(
            label: label,
            text_edit: text_edit,
            kind: LSP::CompletionItemKind::Variable,
            documentation: type.doc.try { |doc|
              LSP::MarkupContent.new(
                kind: LSP::MarkupKind::MarkDown,
                value: doc,
              )
            },
          )
        }
      end

      build_completion_list(completion_items)
    end
  rescue
    nil
  end

  private def build_completion_list(completion_items : Array(LSP::CompletionItem)) : LSP::CompletionList
    selected_element_index = nil
    completion_items.each_with_index do |elt, i|
      sort_text = elt.sort_text || elt.label
      selected_element_index ||= i
      target = completion_items[selected_element_index].try { |e| e.sort_text || e.label }
      if (sort_text <=> target) < 0
        selected_element_index = i
      end
    end

    if selected_element_index
      selected_element = completion_items[selected_element_index]
      selected_element.preselect = true
      completion_items[selected_element_index] = selected_element
    end

    LSP::CompletionList.new(
      is_incomplete: false,
      items: completion_items,
    )
  end

  def document_symbols(server : LSP::Server, file_uri : URI)
    @opened_documents[file_uri.to_s]?.try { |text_document|
      parser = Crystal::Parser.new(fix_source(text_document.contents))
      parser.filename = file_uri.decoded_path
      parser.wants_doc = false

      Analysis::DocumentSymbolsVisitor.new.tap { |visitor|
        parser.parse.accept(visitor)
      }.symbols
    }
  end

  # The semantic tokens of an open document. Computed from the buffer itself:
  # the edits and ranges of the client apply to it, not to the repaired text.
  def semantic_tokens(file_uri : URI) : LSP::SemanticTokens?
    @opened_documents[file_uri.to_s]?.try { |text_document|
      Crystalline::Lightweight::SemanticTokens.tokens(text_document.contents)
    }
  end

  def folding_ranges(file_uri : URI) : Array(LSP::FoldingRange)?
    @opened_documents[file_uri.to_s]?.try { |text_document|
      Crystalline::Lightweight::FoldingRange.ranges(text_document.contents)
    }
  end

  def selection_ranges(file_uri : URI, positions : Array(LSP::Position)) : Array(LSP::SelectionRange)?
    @opened_documents[file_uri.to_s]?.try { |text_document|
      lines = text_document.contents.lines(chomp: false)
      Crystalline::Lightweight::SelectionRange.ranges(text_document.contents, positions, lines)
    }
  end

  def document_highlights(file_uri : URI, position : LSP::Position) : Array(LSP::DocumentHighlight)?
    @opened_documents[file_uri.to_s]?.try { |text_document|
      Crystalline::Lightweight::DocumentHighlight.highlights(text_document.contents, position.line, position.character)
    }
  end

  def signature_help(file_uri : URI, position : LSP::Position) : LSP::SignatureHelp?
    return unless text_document = @opened_documents[file_uri.to_s]?
    return unless query = lightweight_query_for(text_document)

    Crystalline::Lightweight::SignatureHelp.help(text_document.contents, position.line, position.character, query)
  end

  # The symbols of the project sources matching *query*.
  def workspace_symbols(query : String) : Array(LSP::SymbolInformation)
    @projects.flat_map { |project|
      if index = project.lightweight_index || project.source_index
        Crystalline::Lightweight::WorkspaceSymbol.symbols(index, project.root_uri.decoded_path, query)
      else
        [] of LSP::SymbolInformation
      end
    }.uniq
  end

  private def fix_source(source : String) : String
    # LSP::Log.info { "Fixing source: #{source}" }
    Crystal::Parser.parse(source)
    # LSP::Log.info { "No need to fix source!" }
    source
  rescue
    fixed_source = BrokenSourceFixer.fix(source)
    # LSP::Log.info { "Fixed source: #{fixed_source}" }
    fixed_source
  end
end
