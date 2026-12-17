// Run migrate-host.sh against fake hosts: `bun test tests/migrate-host.test.ts`
//
// A fake `ssh` runs each command locally, with /srv mapped to <root>/<host>/srv
// and logs "<caller> > <host>: <command>". A fake `docker` only answers.
import { afterEach, beforeEach, expect, test } from 'bun:test'
import {
  chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync,
  writeFileSync,
} from 'node:fs'
import { tmpdir } from 'node:os'
import { dirname, join } from 'node:path'

const SCRIPT = join(import.meta.dir, '..', 'migrate-host.sh')
const SRC = 'old'
const DST = 'new'
const WORKSTATION = 'workstation'
const MEDIA = 'srv/mastodon/web/public/system'
const REDIS = 'srv/mastodon/redis/data'

const FAKE_SSH = `#!/usr/bin/env bash
while [[ "$1" == -* ]]; do
  if [ "$1" = -o ]; then shift; fi
  shift
done
host="\${1#*@}"
shift
echo "\${FAKE_HOST:-${WORKSTATION}} > $host: $*" >> "$FAKE_ROOT/log"
if [ "$host" = "$FAKE_UNREACHABLE" ] && [ -n "$FAKE_HOST" ]; then exit 255; fi
command="$(sed -E "s#($FAKE_ROOT/[^/]*)?/srv/#$FAKE_ROOT/$host/srv/#g" <<< "$*")"
FAKE_HOST="$host" exec bash -c "$command"
`

const FAKE_DOCKER = `#!/usr/bin/env bash
case "$*" in
  *pg_dump*) echo dump ;;
  *pg_restore*) cat > "$FAKE_ROOT/$FAKE_HOST/restored" ;;
  *SELECT*) echo '1 accounts' ;;
esac
`

let root: string

function put(path: string, content: string, mode = 0o644) {
  const file = join(root, path)
  mkdirSync(dirname(file), { recursive: true })
  writeFileSync(file, content)
  chmodSync(file, mode)
}

function migrate(args: string[], env: Record<string, string> = {}) {
  return Bun.spawnSync([SCRIPT, ...args], {
    env: {
      ...process.env,
      PATH: `${join(root, 'bin')}:${process.env.PATH}`,
      FAKE_ROOT: root,
      FAKE_HOST: '',
      FAKE_UNREACHABLE: '',
      ...env,
    },
  })
}

const read = (path: string) => readFileSync(join(root, path), 'utf8')
const logLines = () => read('log').split('\n')

beforeEach(() => {
  root = mkdtempSync(join(tmpdir(), 'migrate-host-'))
  put('bin/ssh', FAKE_SSH, 0o755)
  put('bin/docker', FAKE_DOCKER, 0o755)

  put(`${SRC}/${MEDIA}/accounts/avatar.png`, 'avatar')
  put(`${SRC}/${MEDIA}/cache/remote.png`, 'not copied by this script')
  put(`${SRC}/${REDIS}/dump.rdb`, 'redis')

  put(`${DST}/${MEDIA}/stale.png`, 'stale')
  put(`${DST}/${MEDIA}/cache/precopied.png`, 'precopied')
  put(`${DST}/${REDIS}/dump.rdb`, 'stale')
})

afterEach(() => rmSync(root, { recursive: true, force: true }))

test('replaces database, media and Redis on the destination', () => {
  expect(migrate([SRC, DST]).exitCode).toBe(0)

  expect(read(`${DST}/restored`)).toBe('dump\n')
  expect(read(`${DST}/${MEDIA}/accounts/avatar.png`)).toBe('avatar')
  expect(existsSync(join(root, DST, MEDIA, 'stale.png'))).toBe(false)
  expect(read(`${DST}/${REDIS}/dump.rdb`)).toBe('redis')
})

test('leaves the pre-copied media cache alone', () => {
  expect(migrate([SRC, DST]).exitCode).toBe(0)

  expect(existsSync(join(root, DST, MEDIA, 'cache/precopied.png'))).toBe(true)
  expect(existsSync(join(root, DST, MEDIA, 'cache/remote.png'))).toBe(false)
})

test('sends the data directly from source to destination', () => {
  expect(migrate([SRC, DST]).exitCode).toBe(0)

  const receivers = logLines().filter(
    (line) => line.includes(` > ${DST}: `) && /pg_restore|-xpf/.test(line))
  expect(receivers.length).toBe(3)
  for (const line of receivers) {
    expect(line).toStartWith(`${SRC} > `)
  }
})

test('starts the apps on the destination by default', () => {
  expect(migrate([SRC, DST]).exitCode).toBe(0)

  expect(read('log')).toContain(`> ${DST}: docker start mastodon-web`)
})

test('--no-start leaves the apps stopped, but restarts Redis', () => {
  expect(migrate(['--no-start', SRC, DST]).exitCode).toBe(0)

  expect(read('log')).not.toContain('docker start mastodon-web')
  expect(read('log')).toContain('docker start mastodon-redis')
})

test('stops nothing when the source cannot reach the destination', () => {
  const run = migrate([SRC, DST], { FAKE_UNREACHABLE: DST })

  expect(run.exitCode).not.toBe(0)
  expect(read('log')).not.toContain('docker stop')
})
