module Zane
  # Starting a Windows program from WSL (docs/design/cli.md §2.4). WSL passes
  # such a program none of the variables of its environment but those that
  # `WSLENV` lists, and the program opens no path as Linux spells it.
  module Wsl
    # The environment that gives a Windows program *name* with the path of
    # *file*, as Windows spells it. Nil outside WSL, where there is no
    # `wslpath`, and when `wslpath` cannot translate the path. The file need
    # not exist, but its directory must: some versions of WSL translate no
    # path that names nothing.
    def self.environment(name : String, file : Path) : Hash(String, String)?
      return unless wslpath = Process.find_executable("wslpath")
      said = IO::Memory.new
      status = Process.run(wslpath, ["-w", file.parent.to_s], output: said)
      dir = said.to_s.chomp
      return unless status.success? && !dir.empty?
      listed = (ENV["WSLENV"]? || "").split(':', remove_empty: true).reject { |entry| entry.partition('/')[0] == name }
      # `/w` passes the variable from WSL to Windows alone.
      {name => "#{dir.rchop('\\')}\\#{file.basename}", "WSLENV" => (listed << "#{name}/w").join(':')}
    rescue IO::Error
      nil
    end
  end
end
