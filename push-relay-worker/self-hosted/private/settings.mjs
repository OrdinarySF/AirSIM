function validOrigin(value) {
  try {
    const url = new URL(value);
    return url.origin === value && url.protocol === 'https:';
  } catch { return false; }
}

export function matchesID(hex, id) {
  if (typeof hex !== 'string' || !/^[a-f0-9]{64}$/.test(hex)) return false;
  const variant = (8 | (parseInt(hex[16], 16) & 3)).toString(16);
  return id === [hex.slice(0, 8), hex.slice(8, 12), '4' + hex.slice(13, 16),
    variant + hex.slice(17, 20), hex.slice(20, 32)].join('-');
}

export function checkSettings(settings, mock = false) {
  const { PRIVATE_ORIGIN: origin, PRIVATE_DEVICE_ID: id, APNS_ENVIRONMENT: environment,
    APNS_TEAM_ID: team, APNS_KEY_ID: key, ALLOWED_BUNDLE_ID: bundle } = settings;
  const aliases = String(settings.PRIVATE_ORIGIN_ALIASES || '').split(',').map(value => value.trim()).filter(Boolean);
  const url = new URL(origin);
  const verifier = settings.PRIVATE_DEVICE_VERIFIER;
  if ((settings.ALLOW_PLAINTEXT_SMS_OUT ?? false) !== false || ![origin, ...aliases].every(validOrigin) ||
      (verifier !== undefined && !matchesID(verifier, id)) ||
      !/^[a-f0-9]{8}-[a-f0-9]{4}-4[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}$/.test(id) ||
      !/^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$/.test(bundle) ||
      ['com.example.airsim', 'com.eric3u.airsim'].includes(bundle) ||
      ![team, key].every(value => typeof value === 'string' && /^[A-Z0-9]{10}$/.test(value)) ||
      !(mock ? environment === 'mock' && url.hostname === '127.0.0.1'
              : ['sandbox', 'production'].includes(environment))) {
    throw new Error('Invalid private configuration');
  }
  return { PRIVATE_ORIGIN: origin, PRIVATE_ORIGIN_ALIASES: aliases.join(','),
    PRIVATE_DEVICE_ID: id, APNS_ENVIRONMENT: environment,
    ...(verifier !== undefined ? { PRIVATE_DEVICE_VERIFIER: verifier } : {}),
    APNS_TEAM_ID: team, APNS_KEY_ID: key, ALLOWED_BUNDLE_ID: bundle,
    ALLOW_PLAINTEXT_SMS_OUT: 'false' };
}
