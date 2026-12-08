/* eslint test/no-import-node-test: off -- AX contract CLI checks are verified with Node's standalone test runner. */
import assert from 'node:assert/strict'
import { execFileSync } from 'node:child_process'
import { dirname, resolve } from 'node:path'
import { test } from 'node:test'
import { fileURLToPath } from 'node:url'

const ROOT = resolve(dirname(fileURLToPath(import.meta.url)), '..', '..')

test('ax contract generator verifies consistency with Swift sources', () => {
  const output = execFileSync('node', ['scripts/generate-ax-contract.mjs'], {
    cwd: ROOT,
    encoding: 'utf8',
  })
  assert.match(output, /^AX contract OK: \d+ entries, \d+ Swift files, \d+ scenes/m)
})

test('ax review queue confirms locally verifiable v1 batch items are reviewed', () => {
  const output = execFileSync('node', ['scripts/generate-ax-contract.mjs', '--queue'], {
    cwd: ROOT,
    encoding: 'utf8',
  })
  const match = output.match(/第一批建议（最小暴露工具集内、排除高风险写操作的待复核条目，共 (\d+) 条）：\n([\s\S]*?)\n\n按风险排序的完整复核队列/)
  assert(match, 'Expected first-batch review summary in --queue output')
  const count = Number(match[1])
  assert.equal(count, 1, `Expected only project-add-craft-hub unreviewed in first batch, got ${count}:\n${match[2]}`)
  assert.match(match[2], /\bproject-add-craft-hub\b/)
})
