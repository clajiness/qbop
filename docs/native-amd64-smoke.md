# Native AMD64 smoke test for qbop v4.0.0

Run this from the repository root on a native x86-64 Ubuntu host with Bash, Git, and a working local Docker Engine. Check out the exact candidate commit first. The script builds from the committed tree at `HEAD` and identifies the local image as v4.0.0.

The build uses the repository's normal package sources. The test container has no network access and uses disposable named volumes. The script removes the test container, volumes, and local image tag on exit. Record the printed commit and Docker Engine version with the result.

```bash
bash <<'BASH'
set -euo pipefail

test "$(uname -m)" = x86_64
grep -qx 'ID=ubuntu' /etc/os-release
case "$(docker info --format '{{.OSType}}/{{.Architecture}}')" in
  linux/x86_64|linux/amd64) ;;
  *) echo 'A Linux AMD64 Docker Engine is required' >&2; exit 1 ;;
esac

smoke_commit=$(git rev-parse --verify HEAD)
smoke_ruby=$(git show "$smoke_commit:.ruby-version")
gemfile_sha=$(git show "$smoke_commit:Gemfile" | sha256sum | cut -d ' ' -f 1)
lockfile_sha=$(git show "$smoke_commit:Gemfile.lock" | sha256sum | cut -d ' ' -f 1)
smoke_dir=$(mktemp -d)
smoke_name="qbop-v4-amd64-${smoke_dir##*.}"
smoke_image="qbop-smoke-local:$smoke_name"

cleanup() {
  if (( $? != 0 )); then
    docker logs "$smoke_name" >&2 || true
  fi
  docker rm -fv "$smoke_name" >/dev/null 2>&1 || true
  docker volume rm "$smoke_name-data" "$smoke_name-log" >/dev/null 2>&1 || true
  docker image rm "$smoke_image" >/dev/null 2>&1 || true
  rmdir "$smoke_dir"
}
trap cleanup EXIT

printf 'Candidate commit %s\n' "$smoke_commit"
docker version --format 'Docker Engine {{.Server.Version}}'
git archive --format=tar "$smoke_commit" |
  docker build --platform linux/amd64 --build-arg VERSION=v4.0.0 \
    --build-arg "COMMIT_SHA=$smoke_commit" --tag "$smoke_image" -

docker run -d --pull never --platform linux/amd64 --name "$smoke_name" \
  --network none --cap-drop ALL --security-opt no-new-privileges:true --read-only \
  --tmpfs /tmp:rw,nosuid,nodev,noexec,size=16m,mode=1777 --stop-timeout 960 \
  --mount "type=volume,src=$smoke_name-data,dst=/opt/qbop/data" \
  --mount "type=volume,src=$smoke_name-log,dst=/opt/qbop/log" \
  -e WEB_AUTH_ENABLED=true -e PORT_SOURCE=gluetun -e OPN_SKIP=true -e QBIT_SKIP=true \
  "$smoke_image"

for ((attempt = 0; attempt < 30; attempt++)); do
  health=$(docker inspect --format '{{.State.Health.Status}}' "$smoke_name")
  [[ "$health" == healthy ]] && break
  sleep 2
done
test "$health" = healthy

docker exec -i "$smoke_name" bundle exec ruby - "$smoke_commit" "$smoke_ruby" \
  "$gemfile_sha" "$lockfile_sha" <<'RUBY'
require 'digest'
require 'net/http'

abort 'Unexpected image architecture or Ruby version' unless
  RUBY_PLATFORM.start_with?('x86_64-linux') && RUBY_VERSION == ARGV[1]
abort 'Unexpected release identity' unless ENV['VERSION'] == 'v4.0.0' && ENV['COMMIT_SHA'] == ARGV[0]
abort 'Gemfile changed' unless Digest::SHA256.file('Gemfile').hexdigest == ARGV[2]
abort 'Lockfile changed' unless Digest::SHA256.file('Gemfile.lock').hexdigest == ARGV[3]

process = File.read('/proc/1/status')
abort 'Unexpected runtime identity or umask' unless
  [Process.uid, Process.gid] == [1234, 1234] && process.match?(/^Umask:\s+0077$/)
abort 'Capabilities present' unless %w[CapInh CapPrm CapEff CapBnd CapAmb].all? { |set| process.match?(/^#{set}:\s+0+$/) }
abort 'New privileges allowed' unless process.match?(/^NoNewPrivs:\s+1$/)

mounts = File.readlines('/proc/self/mountinfo').map(&:split).to_h { |fields| [fields[4], fields] }
abort 'Writable root filesystem' unless mounts.fetch('/')[5].split(',').include?('ro')
tmp = mounts.fetch('/tmp')
abort 'Incorrect tmpfs options' unless
  (%w[rw nosuid nodev noexec] - tmp[5].split(',')).empty? &&
  tmp[-3] == 'tmpfs' && tmp[-1].split(',').include?('size=16384k')
begin
  File.open('/tmp/qbop-smoke-fill', 'wb') { |file| 17.times { file.write("\0" * 1_048_576) } }
  abort 'tmpfs size limit was not enforced'
rescue Errno::ENOSPC
  File.delete('/tmp/qbop-smoke-fill')
end

%W[config.ru #{Gem.dir} #{Gem.loaded_specs.fetch('puma').full_gem_path}].each do |path|
  stat = File.stat(path)
  abort "Unexpected ownership or mode for #{path}" unless stat.uid.zero? && stat.gid.zero? && (stat.mode & 0o022).zero?
end
%w[data/qbop.sqlite3 data/session_secret.txt].each do |path|
  stat = File.stat(path)
  abort "Unexpected owner or mode for #{path}" unless [stat.uid, stat.gid, stat.mode & 0o777] == [1234, 1234, 0o600]
end

http = Net::HTTP.new('127.0.0.1', 4567, nil)
http.open_timeout = http.read_timeout = 2
liveness = http.get('/healthz')
abort 'Liveness failed' unless liveness.code == '204' && liveness.body.to_s.empty?
abort 'Readiness authentication failed' unless http.get('/api/health').code == '401'
abort 'Fresh setup failed' unless http.get('/setup').code == '200'
RUBY

docker exec "$smoke_name" sh -ec '
  test -s /etc/ssl/certs/ca-certificates.crt
  for utility in natpmpc dig wg wg-quick; do command -v "$utility"; done
'
docker stop "$smoke_name"
case "$(docker inspect --format '{{.State.ExitCode}}' "$smoke_name")" in
  0|143) ;;
  *) echo 'Unexpected exit after SIGTERM' >&2; exit 1 ;;
esac
docker logs "$smoke_name" 2>&1 | grep -F 'Gracefully stopping'
printf 'v4.0.0 AMD64 smoke test passed for %s\n' "$smoke_commit"
BASH
```
