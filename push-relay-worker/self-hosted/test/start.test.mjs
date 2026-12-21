import test from 'node:test';
import assert from 'node:assert/strict';
import { checkSettings } from '../private/start.mjs';
import { generateConfig } from '../configure.mjs';

const settings = {
  PRIVATE_ORIGIN: 'https://relay.example.org',
  PRIVATE_ORIGIN_ALIASES: 'https://relay-alt.example.org, https://relay-backup.example.com',
  PRIVATE_DEVICE_ID: 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaa1',
  ALLOWED_BUNDLE_ID: 'org.example.airsim.personal',
  APNS_ENVIRONMENT: 'sandbox',
  APNS_TEAM_ID: 'TESTTEAM01',
  APNS_KEY_ID: 'TESTKEY001',
};

test('private Relay accepts validated HTTPS origin aliases', () => {
  const checked = checkSettings(settings);
  assert.equal(checked.PRIVATE_ORIGIN, settings.PRIVATE_ORIGIN);
  assert.equal(checked.PRIVATE_ORIGIN_ALIASES, 'https://relay-alt.example.org,https://relay-backup.example.com');
  assert.equal(checkSettings({ ...settings, PRIVATE_ORIGIN_ALIASES: undefined }).PRIVATE_ORIGIN_ALIASES, '');
  const generated = generateConfig({ config: { ...checked, DASHBOARD_TOKEN: 'd'.repeat(32) },
    dataDir: '/tmp/airsim-alias-test', privateRelay: true, tls: { key: 'test', cert: 'test', clientCA: 'test' } });
  assert.match(generated, /requireClientCerts = true, trustBrowserCas = false, minVersion = tls1Dot3/);
  assert.doesNotMatch(generated, /0\.0\.0\.0:8787", http =/);
  assert.match(generated, /\(name = "PRIVATE_ORIGIN_ALIASES", text = "https:\/\/relay-alt\.example\.org,https:\/\/relay-backup\.example\.com"\)/);
});

test('private Relay rejects invalid origin aliases', () => {
  assert.throws(() => checkSettings({ ...settings, PRIVATE_ORIGIN_ALIASES: 'http://relay-alt.example.org' }));
  assert.throws(() => checkSettings({ ...settings, PRIVATE_ORIGIN_ALIASES: 'https://relay-alt.example.org/path' }));
});

test('private Relay never enables plaintext outbound SMS', () => {
  assert.equal(checkSettings(settings).ALLOW_PLAINTEXT_SMS_OUT, 'false');
  assert.equal(checkSettings({ ...settings, ALLOW_PLAINTEXT_SMS_OUT: false }).ALLOW_PLAINTEXT_SMS_OUT, 'false');
  assert.throws(() => checkSettings({ ...settings, ALLOW_PLAINTEXT_SMS_OUT: true }));
});

test('private offline verifier must be lowercase, canonical and match the full UUID', () => {
  const digest = settings.PRIVATE_DEVICE_ID.replaceAll('-', '') + '0'.repeat(32);
  const checked = checkSettings({ ...settings, PRIVATE_DEVICE_VERIFIER: digest });
  assert.ok(checked.PRIVATE_DEVICE_VERIFIER === digest);
  for (const value of [null, false, '', digest.toUpperCase(), digest + '0', digest.trim().slice(1), '0'.repeat(64)]) {
    assert.throws(() => checkSettings({ ...settings, PRIVATE_DEVICE_VERIFIER: value }));
  }
});
