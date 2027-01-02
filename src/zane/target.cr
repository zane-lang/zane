module Zane
  # Target triples, spelled as the compiler's cross-linker, `zig cc`, reads
  # them (compiler docs/design/platforms.md).
  module Target
    # The machine `zane` runs on, which is what a build is for unless
    # `--target` names another target. A build fetches each library's artifact
    # for the build's target, which is this machine by default.
    HOST = {% begin %}
             {% arch = flag?(:aarch64) ? "aarch64" : "x86_64" %}
             {% if flag?(:win32) %}
               "{{ arch.id }}-windows-gnu"
             {% elsif flag?(:darwin) %}
               "{{ arch.id }}-macos"
             {% else %}
               "{{ arch.id }}-linux-gnu"
             {% end %}
           {% end %}

    def self.windows?(target : String) : Bool
      target.includes?("windows")
    end

    # The extension of a dynamic library for *target*.
    def self.library_extension(target : String) : String
      return ".dll" if windows?(target)
      return ".wasm" if target.starts_with?("wasm")
      %w(macos darwin apple).any? { |system| target.includes?(system) } ? ".dylib" : ".so"
    end
  end
end
