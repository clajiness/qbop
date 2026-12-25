require 'fileutils'
require 'open3'
require 'tmpdir'
require 'webmock/rspec'
require_relative '../../.github/scripts/frontend_assets'

RSpec.describe FrontendAssets do # rubocop:disable Metrics/BlockLength
  def release(name, version)
    archive = "#{name}-#{version}.tgz"
    dist = { 'tarball' => "https://registry.npmjs.org/#{name}/-/#{archive}",
             'shasum' => Digest::SHA1.hexdigest(archive), 'integrity' => "sha512-#{Digest::SHA512.base64digest(archive)}" }
    { 'name' => name, 'version' => version, 'dist' => dist }
  end

  it 'verifies the committed assets and template without network access' do
    expect { described_class.new.verify }.not_to raise_error
  end

  it 'includes frontend assets and licenses in the Docker build context and image' do
    dockerfile = File.read('Dockerfile')
    exclusions = File.readlines('.dockerignore', chomp: true).reject { |line| line.start_with?('#', '!') }
    %w[licenses public].each do |directory|
      expect(dockerfile).to include("COPY #{directory}/ /opt/qbop/#{directory}/")
      Dir.glob("#{directory}/**/*").push(directory).each do |path|
        expect(exclusions.none? { |pattern| File.fnmatch?(pattern, path, File::FNM_PATHNAME) }).to be(true), path
      end
    end
  end

  it 'keeps scripts and styles local and avoids external CSS dependencies' do
    Dir['views/**/*.erb'].each do |file|
      File.read(file).scan(/<(?:script|link)\b[^>]*\b(?:src|href)=["']([^"']+)/i).flatten.each do |url|
        expect(url).to match(%r{\A/[^/]})
        expect(File).to exist("public#{url}")
      end
    end
    Dir['public/css/**/*.css'].each do |file|
      css = File.read(file)
      expect(css).not_to match(/@import|sourceMappingURL/i)
      expect(css.scan(/url\(["']?([^)"']+)/i).flatten).to all(start_with('data:'))
    end
  end

  it 'resolves each theme manifest icon locally' do
    Dir['public/images/*/site.webmanifest'].each do |file|
      JSON.parse(File.read(file)).fetch('icons').each do |icon|
        expect(File).to exist("public#{icon.fetch('src')}")
      end
    end
  end

  context 'with a disposable frontend' do # rubocop:disable Metrics/BlockLength
    subject(:assets) { described_class.new(@root) }

    let(:manifest) { @root.join('.github/frontend-assets.json') }
    let(:entry) { JSON.parse(File.read('.github/frontend-assets.json')).fetch('htmx.org') }
    let(:script) { @root.join(entry.fetch('path')) }
    let(:registry) { stub_request(:get, 'https://registry.npmjs.org/htmx.org') }

    around do |example|
      Dir.mktmpdir do |dir|
        @root = Pathname(dir)
        example.run
      end
    end

    before do
      %w[.github views licenses public/js/vendor].each { |path| @root.join(path).mkpath }
      FileUtils.cp(entry.fetch('path'), script)
      FileUtils.cp(entry.fetch('license_file'), @root.join('licenses'))
      @root.join('views/layout.erb').write(%(<script src="/js/vendor/#{script.basename}"></script>))
      manifest.write(JSON.generate('htmx.org' => entry))
    end

    it 'rejects modified files' do
      script.write('changed')
      expect { assets.verify }.to raise_error(/Checksum mismatch/)
    end

    it 'rejects missing files' do
      script.delete
      expect { assets.verify }.to raise_error(/Missing asset/)
    end

    it 'rejects stale upstream references' do
      entry['source'] = entry.fetch('source').sub('htmx.min.js', 'htmx.js')
      manifest.write(JSON.generate('htmx.org' => entry))
      expect { assets.verify }.to raise_error(/Stale source/)
    end

    { 'source' => 'https://example.invalid/npm/', 'upstream' => 'https://github.com/unrelated/project',
      'license' => 'MIT', 'license_file' => 'README.md' }.each do |field, value|
      it "rejects unrelated #{field} metadata" do
        FileUtils.touch(@root.join('README.md'))
        entry[field] = field == 'source' ? entry[field].sub('https://cdn.jsdelivr.net/npm/', value) : value
        manifest.write(JSON.generate('htmx.org' => entry))
        expect { assets.verify }.to raise_error(RuntimeError, /htmx\.org/)
      end
    end

    %w[upstream license].each do |field|
      it "requires the #{field} field during offline verification" do
        entry.delete(field)
        manifest.write(JSON.generate('htmx.org' => entry))
        expect { assets.verify }.to raise_error(RuntimeError, /htmx\.org/)
      end
    end

    it 'requires the referenced license file' do
      @root.join(entry.fetch('license_file')).delete
      expect { assets.verify }.to raise_error(/Missing license/)
    end

    it 'rejects an unrelated file linked from the expected license path' do
      license = @root.join(entry.fetch('license_file'))
      license.delete
      File.symlink(manifest, license)
      expect { assets.verify }.to raise_error(/Missing license/)
    end

    %w[js css].each do |type|
      it "detects hidden vendor files in the #{type} directory" do
        directory = @root.join("public/#{type}/vendor")
        directory.mkpath
        assets.verify
        directory.join(".extra.#{type}").write('unexpected')
        expect { assets.verify }.to raise_error(/Vendored files/)
      end
    end

    it 'rejects a manifest version that disagrees with its filename' do
      entry['version'] = '2.0.0'
      manifest.write(JSON.generate('htmx.org' => entry))
      expect { assets.verify }.to raise_error(/Stale filename/)
    end

    it 'rejects obsolete files and stale layout references' do
      stale = script.dirname.join('unused.js')
      stale.write('obsolete')
      expect { assets.verify }.to raise_error(/Vendored files/)
      stale.delete
      @root.join('views/layout.erb').write('<script src="/js/vendor/unused.js"></script>')
      expect { assets.verify }.to raise_error(/Layout/)
    end

    def publish(*versions)
      releases = versions.to_h { |version| [version, release('htmx.org', version)] }
      yield releases if block_given?
      registry.to_return(body: JSON.generate(name: 'htmx.org', versions: releases))
    end

    it 'rejects invalid stable releases instead of announcing false updates' do
      valid = release('htmx.org', '2.10.0')
      [nil, {}, valid.merge('name' => 'other'), valid.merge('version' => '2.0.0'), valid.except('dist'),
       valid.merge('dist' => nil), valid.merge('dist' => {})].each do |record|
        publish(entry['version']) { |versions| versions['2.10.0'] = record }
        expect(assets.report).to match([include('Registry unavailable or invalid'), false])
      end
    end

    %w[tarball shasum integrity].each do |field|
      it "rejects inconsistent distribution #{field}" do
        publish(entry['version'], '4.0.2') { |versions| versions['4.0.2']['dist'][field] = 'invalid' }
        expect(assets.report).to match([include('Registry unavailable or invalid'), false])
      end
    end

    it 'ignores prereleases and shows higher majors separately' do
      publish(entry['version'], '2.99.0-beta.2', '4.0.2', '5.0.0-rc.1')
      report, available = assets.report
      expect(available).to be(true)
      expect(report).to include("| #{entry['version']} | 4.0.2 | Current")
    end

    it 'reports the highest compatible stable update without failing the run' do
      publish(entry['version'], '2.9.0', '2.10.0', '4.0.0')
      report, available = assets.report
      expect(available).to be(true)
      expect(report).to include('| 2.10.0 | 4.0.0 | Update available')
    end

    it 'distinguishes connection failures from updates' do
      registry.to_timeout
      expect(assets.report).to match([include('Registry unavailable or invalid'), false])
    end

    it 'rejects non-success, malformed and incomplete registry responses' do
      registry.to_return({ status: 503 }, { body: 'invalid' }, { body: '{"name":"htmx.org","versions":[]}' },
                         { body: nil }, { body: '' }, { body: " \t\n" })
      6.times { expect(assets.report).to match([include('Registry unavailable or invalid'), false]) }
      publish('4.0.0')
      expect(assets.report).to match([include('Registry unavailable or invalid'), false])
    end
  end

  { 'HTTP 204' => 204, 'HTTP 206' => 206, 'invalid release metadata' => 200 }.each do |failure, code|
    it "writes all three CLI summary rows and exits unsuccessfully after #{failure}" do
      Dir.mktmpdir do |dir|
        summary = File.join(dir, 'summary.md')
        mock = File.join(dir, 'registry.rb')
        File.write(mock, registry_stubs(code))
        env = { 'GITHUB_STEP_SUMMARY' => summary }
        _, error, status = Open3.capture3(env, RbConfig.ruby, '-rwebmock', '-r', mock,
                                          '.github/scripts/frontend_assets.rb', 'check')
        expect(status.exitstatus).to eq(1)
        expect(error).to include('Could not check all upstream versions')
        rows = File.readlines(summary).grep(/^\| \[/)
        expect(rows.size).to eq(3)
        expect(rows).to contain_exactly(include('htmx.org', 'Registry unavailable or invalid'),
                                        include('htmx-ext-sse', 'Current'), include('terminal.css', 'Current'))
      end
    end
  end

  def registry_reply(name, version, status)
    versions = { version => release(name, version) }
    versions['2.10.0'] = nil if name == 'htmx.org' && status == 200
    body = JSON.generate(name: name, versions: versions) unless status == 204
    { status: status, body: body }
  end

  def registry_stubs(code)
    responses = JSON.parse(File.read('.github/frontend-assets.json')).to_h do |name, asset|
      status = name == 'htmx.org' ? code : 200
      ["https://registry.npmjs.org/#{name}", registry_reply(name, asset.fetch('version'), status)]
    end
    <<~RUBY
      WebMock.enable!
      WebMock.disable_net_connect!
      #{responses.inspect}.each { |url, response| WebMock.stub_request(:get, url).to_return(response) }
    RUBY
  end
end
