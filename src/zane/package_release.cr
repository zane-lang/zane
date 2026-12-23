require "./cache"
require "./errors"
require "./git"
require "./home"
require "./package_url"
require "./progress"

module Zane
  # A version of a repository, checked out in the package cache. *cached* is
  # true when the repository could not be reached, so the version was chosen
  # among those already in the cache.
  record PackageRelease, url : PackageUrl, tag : String, commit : String, cached : Bool, source : Path do
    # Lists the tags of *url*, and puts the checkout of *tag*, or of the
    # newest version tag when *tag* is nil, in the package cache unless it is
    # there already.
    def self.fetch(url : PackageUrl, tag : String? = nil, packages : Path = Home.packages) : PackageRelease
      found, commit = find(url, tag)
      check_out(url, found, commit, packages)
    end

    # The same, except that when the tags of *url* cannot be listed, *tag* or
    # the newest version is taken from the package cache. Only a failure to
    # list the tags falls back: once they are listed, a checkout that fails,
    # or a tag that has moved, is an error.
    def self.pin(url : PackageUrl, tag : String? = nil, packages : Path = Home.packages) : PackageRelease
      found, commit = begin
        find(url, tag)
      rescue error : Unreachable
        if release = cached(url, tag, packages)
          Progress.current.note("Cannot reach #{url}; using #{url.basename} #{release.tag} from the package cache")
          return release
        end
        raise UserError.new("#{error.message}\nThe package cache holds #{tag ? "no #{tag}" : "no release"} of #{url} either")
      end
      check_out(url, found, commit, packages)
    end

    # The version *tag* of *url*, or its newest version when *tag* is nil,
    # among those whose checkout is in the package cache, or nil when there is
    # none. A checkout that cannot be read is passed over.
    def self.cached(url : PackageUrl, tag : String? = nil, packages : Path = Home.packages) : PackageRelease?
      dir = packages.join(url.normalized.split('/'))
      return nil unless Dir.exists?(dir)
      checkouts = Dir.children(dir).select { |t| Dir.exists?(dir / t / "src") && !PackageUrl.tag_error(t) }
      (tag ? checkouts.select(tag) : Git.versions(checkouts)).each do |found|
        source = dir / found / "src"
        begin
          return new(url, found, Git.head(source), true, source)
        rescue UserError
        end
      end
      nil
    end

    # The tags of the repository could not be listed.
    private class Unreachable < UserError
    end

    # *tag* of *url*, or its newest version tag, and the commit it points to.
    private def self.find(url : PackageUrl, tag : String?) : {String, String}
      if tag && (error = PackageUrl.tag_error(tag))
        raise UserError.new(error)
      end
      progress = Progress.current
      progress.step("Finding #{tag || "the newest release"} of #{url}")
      found, commit = begin
        tags = begin
          Git.tags(url.url)
        rescue error : UserError
          raise Unreachable.new(error.message)
        end
        found = tag || Git.newest_version(tags) || raise UserError.new("#{url} has no version tags")
        {found, tags[found]? || raise UserError.new("#{url} has no tag #{found}")}
      rescue error
        progress.fail
        raise error
      end
      progress.done("Found #{url.basename} #{found} (commit #{commit[0, 12]})")
      {found, commit}
    end

    private def self.check_out(url : PackageUrl, tag : String, commit : String, packages : Path) : PackageRelease
      new(url, tag, commit, false, CacheEntry.new(url, tag, packages).source(commit))
    end
  end
end
