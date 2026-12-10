# frozen_string_literal: true

require "fileutils"
require "open3"

# A throwaway git repository for specs. Identity and branch name go through -c, so no global or repo
# configuration is touched beyond `git init`.
class GitRepo
  attr_reader :dir

  def initialize(dir)
    @dir = dir
    git("init", "-q", "-b", "main")
  end

  def write(path, content)
    full = File.join(@dir, path)
    FileUtils.mkdir_p(File.dirname(full))
    File.write(full, content)
  end

  def remove(path)
    FileUtils.rm_f(File.join(@dir, path))
  end

  def commit(message = "commit")
    git("add", "-A")
    git("commit", "-q", "--allow-empty", "-m", message)
    git("rev-parse", "HEAD").strip
  end

  def git(*args)
    out, status = Open3.capture2e(
      "git", "-c", "user.name=Spec", "-c", "user.email=spec@example.com", "-c", "commit.gpgsign=false",
      *args, chdir: @dir
    )
    raise "git #{args.join(' ')} failed: #{out}" unless status.success?

    out
  end
end
