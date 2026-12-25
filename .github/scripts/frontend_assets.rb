require 'digest'
require 'json'
require 'net/http'

# Offline verification is independent of the registry and of the web application.
class FrontendAssets
  STABLE = /\A(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)\z/
  # The manifest pins versions and digests. These are the expected publishers and licenses.
  PROJECTS = {
    'htmx.org' => ['bigskysoftware/htmx/blob/master/CHANGELOG.md', '0BSD'],
    'htmx-ext-sse' => ['bigskysoftware/htmx-extensions/commits/main/src/sse', '0BSD'],
    'terminal.css' => ['Gioni06/terminal.css/blob/HEAD/CHANGELOG.md', 'MIT']
  }.freeze
  HEADER = ['## Frontend dependencies', '', '| Package | Installed | Latest compatible | New major | Status |',
            '| --- | --- | --- | --- | --- |'].freeze

  def initialize(root = File.expand_path('../..', __dir__))
    @root = Pathname(root)
    @assets = JSON.parse(@root.join('.github/frontend-assets.json').read)
  end

  def verify
    paths = @assets.map { |name, asset| verify_asset(name, asset) }.sort
    files = @root.glob('public/{js,css}/vendor').flat_map(&:children).map { |file| file.relative_path_from(@root).to_s }
    raise 'Vendored files disagree with manifest' if paths.empty? || paths != files.sort
    raise 'Layout disagrees with manifest' unless paths == layout_paths
  end

  def report
    lines = HEADER.dup
    available = true
    @assets.each do |name, asset|
      link = "[#{name}](#{asset.fetch('upstream')})"
      result = comparison(name, asset)
      available = false unless result
      lines << "| #{link} | #{asset.fetch('version')} | #{result || '— | — | Registry unavailable or invalid'} |"
    end
    lines << '' << 'Review changes, verify the release and update the asset and layout per docs/frontend-assets.md.'
    [lines.join("\n"), available]
  end

  private

  def layout_paths
    layout = @root.join('views/layout.erb').read
    paths = layout.scan(%r{(?:src|href)=["'](/(?:js|css)/vendor/[^"']+)["']}).flatten
    paths.map { |url| "public#{url}" }.sort
  end

  def verify_version(name, asset)
    version = asset.fetch('version')
    raise "Invalid version for #{name}" unless STABLE.match?(version) && version.to_i == asset.fetch('major')

    filename = File.basename(asset.fetch('path')).delete_prefix('htmx-ext-')
    artifact = filename.sub("-#{version}.", '.')
    raise "Stale filename for #{name}" if artifact == filename

    origin = name == 'terminal.css' ? 'https://unpkg.com' : 'https://cdn.jsdelivr.net/npm'
    raise "Stale source for #{name}" unless asset['source'] == "#{origin}/#{name}@#{version}/dist/#{artifact}"
  end

  def verify_project(name, asset)
    upstream, license = PROJECTS.fetch(name)
    raise "Invalid upstream for #{name}" unless asset['upstream'] == "https://github.com/#{upstream}"
    raise "Invalid license for #{name}" unless asset['license'] == license

    path = "licenses/#{name.delete_suffix('.org')}-LICENSE"
    raise "Invalid license path for #{name}" unless asset['license_file'] == path

    file = @root.join(path)
    raise "Missing license for #{name}" unless file.file? && !file.symlink?
  end

  def verify_asset(name, asset)
    verify_version(name, asset)
    verify_project(name, asset)
    path = asset.fetch('path')
    raise "Missing asset: #{path}" unless @root.join(path).file?
    raise "Checksum mismatch: #{path}" unless Digest::SHA256.file(@root.join(path)).hexdigest == asset.fetch('sha256')

    path
  end

  def comparison(name, asset)
    installed = Gem::Version.new(asset.fetch('version'))
    major = asset.fetch('major')
    versions = releases(name)
    return unless versions.include?(installed)

    compatible = versions.select { |version| version.segments.first == major }.max
    latest = versions.max
    newer = latest if latest.segments.first > major
    "#{compatible} | #{newer || '—'} | #{compatible > installed ? 'Update available' : 'Current'}"
  end

  def registry_response(name)
    uri = URI("https://registry.npmjs.org/#{name}")
    Net::HTTP.start(uri.host, uri.port, use_ssl: true, open_timeout: 5, read_timeout: 10) do |http|
      http.get(uri.path, 'Accept' => 'application/vnd.npm.install-v1+json')
    end
  end

  def valid_release?(name, version, record)
    return false unless record.is_a?(Hash) && record.values_at('name', 'version') == [name, version]

    dist = record['dist']
    dist.is_a?(Hash) && dist['tarball'] == "https://registry.npmjs.org/#{name}/-/#{name}-#{version}.tgz" &&
      /\A[0-9a-f]{40}\z/ === dist['shasum'] && %r{\Asha512-[A-Za-z0-9+/]{86}==\z} === dist['integrity']
  end

  def stable_versions(name, data)
    return [] unless data.is_a?(Hash) && data['name'] == name && data['versions'].is_a?(Hash)

    records = data['versions']
    records.keys.grep(STABLE).map do |version|
      return [] unless valid_release?(name, version, records[version])

      Gem::Version.new(version)
    end
  end

  def releases(name)
    response = registry_response(name)
    return [] unless response.is_a?(Net::HTTPOK) && !response.body.to_s.strip.empty?

    stable_versions(name, JSON.parse(response.body))
  rescue JSON::ParserError, Timeout::Error, SocketError, SystemCallError, IOError, OpenSSL::SSL::SSLError, Net::HTTPBadResponse
    []
  end
end

if $PROGRAM_NAME == __FILE__
  abort 'Usage: ruby .github/scripts/frontend_assets.rb verify|check' unless [%w[verify], %w[check]].include?(ARGV)
  assets = FrontendAssets.new
  assets.verify
  puts 'Verified vendored frontend assets'
  if ARGV.first == 'check'
    summary, available = assets.report
    puts summary
    File.open(ENV['GITHUB_STEP_SUMMARY'], 'a') { |file| file.puts(summary) } if ENV['GITHUB_STEP_SUMMARY']
    abort 'Could not check all upstream versions' unless available
  end
end
