// APNs requires HTTP/2, which is provided by the private Node bridge.
// Other outbound requests (e.g. manual Notion feedback) keep native fetch behavior.
export default {
  fetch(request, env) {
    const url = new URL(request.url);
    if (url.protocol === 'https:' && ['api.push.apple.com', 'api.sandbox.push.apple.com'].includes(url.hostname)) {
      const headers = new Headers(env.INTERNET ? request.headers : undefined);
      if (!env.INTERNET) {
        if (request.method !== 'POST' || !/^\/3\/device\/[0-9a-f]{16,512}$/i.test(url.pathname) ||
            url.port || url.search || url.hash) return new Response(null, { status: 403 });
        for (const field of ['authorization', 'content-type', 'apns-topic', 'apns-push-type',
          'apns-priority', 'apns-expiration', 'apns-collapse-id']) {
          if (request.headers.has(field)) headers.set(field, request.headers.get(field));
        }
      }
      headers.set('x-airsim-apns-origin', url.origin);
      return env.APNS_HTTP.fetch(new Request(request, { headers }));
    }
    return env.INTERNET ? env.INTERNET.fetch(request) : new Response(null, { status: 403 });
  },
};
