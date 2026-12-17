// Live updates reach the streaming container through Traefik:
//   bun test tests/streaming.test.ts
//   MASTODON_URL=https://mastodon-test.fsd.team bun test tests/streaming.test.ts
import { expect, test } from 'bun:test'

const HTTP_OK = 200
const BASE_URL = process.env.MASTODON_URL ?? 'https://social.epfl.ch'

test('the streaming server answers behind Traefik', async () => {
  const response = await fetch(`${BASE_URL}/api/v1/streaming/health`, {
    redirect: 'manual',
  })

  expect(response.status).toBe(HTTP_OK)
  expect(await response.text()).toBe('OK')
})
