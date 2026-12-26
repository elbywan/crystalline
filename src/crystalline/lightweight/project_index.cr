require "../project"
require "./index"

module Crystalline
  class Project
    # Extend the project's lightweight source index to root-level .cr files
    # too (standalone files and small folders without a src/ layout), so
    # workspace symbols and pre-compile queries can see them.
    def source_index : Crystalline::Lightweight::Index?
      if existing = previous_def
        return existing
      end
      root = @root_uri.decoded_path
      files = Dir.glob(File.join(root, "**", "*.cr")).sort
      indexes = [] of Crystalline::Lightweight::Index
      files.each do |file|
        next unless File.file?(file)
        if index = Crystalline::Lightweight::Index.from_source(File.read(file), file, follow_requires: false)
          indexes << index
        end
      end
      @source_index = indexes.empty? ? nil : Crystalline::Lightweight::Index.merge(indexes)
    end
  end
end
