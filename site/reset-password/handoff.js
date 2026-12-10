// Password-reset hand-off. The reset email links to https://venuewrangler.com/reset-password,
// which iOS and Android open straight in the app when the link is verified. When Android has not
// verified the App Link (for example a Play-signed build whose certificate is not yet listed in
// /.well-known/assetlinks.json) the link lands here instead; this button passes the same query
// and fragment to the app's own scheme. The code only works on the device that asked for the
// reset (PKCE), so handing it on reveals nothing useful to anyone else.
(function () {
  var params = window.location.search || '';
  var fragment = window.location.hash || '';
  if (!params && !fragment) return;
  var link = document.getElementById('open-app');
  if (!link) return;
  link.href = 'venuewrangler://reset-password' + params + fragment;
  link.hidden = false;
})();
