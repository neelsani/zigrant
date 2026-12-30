// Sign-in for the browser build (src/client/auth.zig): the token flow
// itself lives in web/shell.html (ZIGRANT_AUTH), which runs before the
// game; these are what the game calls.
addToLibrary({
  // Go to id.neels.dev to sign in (the page reloads when it comes back).
  zigrant_auth_begin: function () {
    function b64url(bytes) {
      return btoa(String.fromCharCode.apply(null, bytes)).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
    }
    const verifier = b64url(crypto.getRandomValues(new Uint8Array(32)));
    const state = b64url(crypto.getRandomValues(new Uint8Array(16)));
    crypto.subtle.digest('SHA-256', new TextEncoder().encode(verifier)).then(function (h) {
      sessionStorage.setItem('zigrant_pkce', JSON.stringify({ verifier: verifier, state: state }));
      const q = new URLSearchParams({
        response_type: 'code',
        client_id: ZIGRANT_AUTH.client,
        redirect_uri: ZIGRANT_AUTH.redirect,
        scope: 'openid profile',
        state: state,
        code_challenge: b64url(new Uint8Array(h)),
        code_challenge_method: 'S256',
      });
      location.href = ZIGRANT_AUTH.issuer + '/oidc/authorize?' + q.toString();
    });
  },

  // The current ID token into buf (its length), or 0. A token about to
  // expire is renewed in the background; ask again later.
  zigrant_auth_token: function (buf, cap) {
    const a = ZIGRANT_AUTH.load();
    if (!a || !a.id_token) return 0;
    const now = Date.now() / 1000;
    if (a.exp - now < 120 && a.refresh_token && !ZIGRANT_AUTH.refreshing) {
      ZIGRANT_AUTH.refreshing = true;
      ZIGRANT_AUTH.tokenRequest({
        grant_type: 'refresh_token',
        refresh_token: a.refresh_token,
        client_id: ZIGRANT_AUTH.client,
      }).then(ZIGRANT_AUTH.store).catch(function (e) {
        console.warn('token refresh failed', e);
        if (a.exp < now) localStorage.removeItem('zigrant_auth');
      }).finally(function () { ZIGRANT_AUTH.refreshing = false; });
    }
    if (a.exp < now) return 0;
    const bytes = new TextEncoder().encode(a.id_token);
    if (bytes.length > cap) return 0;
    HEAPU8.set(bytes, buf);
    return bytes.length;
  },

  // The signed-in username into buf (its length), or 0.
  zigrant_auth_name: function (buf, cap) {
    const a = ZIGRANT_AUTH.load();
    if (!a) return 0;
    const bytes = new TextEncoder().encode(a.name || '');
    const n = Math.min(bytes.length, cap);
    HEAPU8.set(bytes.subarray(0, n), buf);
    return n;
  },

  zigrant_auth_sign_out: function () {
    localStorage.removeItem('zigrant_auth');
  },
});
