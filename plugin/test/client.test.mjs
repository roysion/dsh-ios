import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'
import { test } from 'node:test'

/**
 * The browser bundle is loaded exactly as the Client module table loads it: one
 * `window.__ModuleLoader__.load({id, factory})` call, React from the module
 * table. Rendering itself needs a browser and is not verified here.
 */
let loaded
globalThis.window = {
  __ModuleLoader__: {
    load(module) { loaded = module },
  },
}
await import('../client.mjs')

const React = {
  createElement: (type, props, ...children) => ({ type, props, children }),
  useCallback: (fn) => fn,
  useEffect: () => {},
  useMemo: (fn) => fn(),
  useRef: (value) => ({ current: value }),
  useState: (value) => [value, () => {}],
}

/**
 * @param {string} specifier - module id the bundle asks for.
 * @returns {unknown} the module table entry.
 */
function requireStub(specifier) {
  if (specifier === 'react') return React
  throw new Error(`unexpected module-table request: ${specifier}`)
}

test('the bundle registers one settings section for the settings page', () => {
  assert.equal(loaded.id, 'dsh-ios-access')
  const module = loaded.factory(requireStub)
  assert.deepEqual(module.inject, ['slots', 'locale'])

  const registered = []
  const dictionaries = {}
  let effects = 0
  const ctx = {
    effect(callback) { effects += 1; return callback() },
    locale: {
      register(namespace, locale, dictionary) {
        assert.equal(namespace, 'settings.iosAccess')
        dictionaries[locale] = dictionary
        return () => {}
      },
      bind: () => (key) => key,
    },
    slots: {
      inject(key, callback) {
        assert.equal(key, 'settings.section')
        return callback()
      },
      register(options, component) {
        registered.push({ options, component })
        return () => {}
      },
    },
  }
  module.apply(ctx)

  assert.equal(effects, 2, 'both dictionaries are owned effects')
  assert.equal(registered.length, 1)
  const [{ options, component }] = registered
  assert.equal(options.name, 'settings.section')
  assert.equal(options.id, 'ios-access')
  assert.equal(options.locale, 'settings.iosAccess')
  assert.equal(typeof options.order, 'number')
  assert.equal(typeof options.label(), 'string')
  assert.equal(typeof component, 'function')
})

test('the runtime dictionaries match the package locale resources', async () => {
  const module = loaded.factory(requireStub)
  const dictionaries = {}
  module.apply({
    effect: callback => callback(),
    locale: {
      register: (namespace, locale, dictionary) => { dictionaries[locale] = dictionary; return () => {} },
      bind: () => key => key,
    },
    slots: { inject: (_key, callback) => callback(), register: () => () => {} },
  })
  for (const locale of ['en', 'zh']) {
    const resource = JSON.parse(await readFile(new URL(`../locale/${locale}.json`, import.meta.url), 'utf8'))
    assert.deepEqual(Object.keys(dictionaries[locale]).sort(), Object.keys(resource.ui).sort(), `${locale} key set`)
    for (const [key, value] of Object.entries(resource.ui)) {
      assert.equal(dictionaries[locale][key], value, `${locale}.${key}`)
    }
  }
})

test('the advertised plugin version matches package.json', async () => {
  const { VERSION } = await import('../lib/util.js')
  const pkg = JSON.parse(await readFile(new URL('../package.json', import.meta.url), 'utf8'))
  assert.equal(VERSION, pkg.version, 'lib/util.js VERSION and package.json must not drift')
})

test('package locale resources carry the display metadata the plugin manager reads', async () => {
  for (const locale of ['en', 'zh']) {
    const resource = JSON.parse(await readFile(new URL(`../locale/${locale}.json`, import.meta.url), 'utf8'))
    assert.equal(typeof resource.meta.title, 'string')
    assert.ok(resource.meta.title.length > 0)
    assert.equal(typeof resource.meta.description, 'string')
    assert.ok(resource.meta.description.length > 0)
    assert.equal(resource.meta.detail, 'docs/DETAIL.md')
  }
})
