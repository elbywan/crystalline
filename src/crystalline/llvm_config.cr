module Crystalline
  # Crystal's compiler macros (`llvm/lib_llvm`) read `LLVM_CONFIG` whenever
  # a compiled project requires the LLVM bindings (including Crystalline's
  # own sources). Fill it from the build-time path or common locations so
  # users do not have to launch their editor with a custom environment.
  module LLVMConfig
    BUILD_TIME_PATH = {% if path = env("LLVM_CONFIG") %}{{ path }}{% else %}nil{% end %}

    def self.ensure_configured : Nil
      current = ENV["LLVM_CONFIG"]?
      return if current && !current.empty?
      if path = find_llvm_config
        ENV["LLVM_CONFIG"] = path
      end
    end

    def self.find_llvm_config : String?
      candidates = [] of String
      if path = BUILD_TIME_PATH
        candidates << path
      end
      if found = Process.find_executable("llvm-config")
        candidates << found
      end
      {% if flag?(:darwin) %}
        candidates << "/opt/homebrew/opt/llvm/bin/llvm-config"
        candidates << "/usr/local/opt/llvm/bin/llvm-config"
        candidates.concat(Dir.glob("/opt/homebrew/opt/llvm@*/bin/llvm-config").sort.reverse)
        candidates.concat(Dir.glob("/usr/local/opt/llvm@*/bin/llvm-config").sort.reverse)
      {% else %}
        candidates << "/usr/bin/llvm-config"
        candidates << "/usr/local/bin/llvm-config"
        candidates.concat(Dir.glob("/usr/bin/llvm-config-*").sort.reverse)
        candidates.concat(Dir.glob("/usr/lib/llvm-*/bin/llvm-config").sort.reverse)
        candidates.concat(Dir.glob("/usr/local/opt/llvm*/bin/llvm-config").sort.reverse)
      {% end %}
      candidates.uniq.find { |path| usable?(path) }
    end

    private def self.usable?(path : String) : Bool
      return false unless File::Info.executable?(path)
      Process.run(path, ["--version"], output: IO::Memory.new, error: IO::Memory.new).success?
    rescue
      false
    end
  end
end
