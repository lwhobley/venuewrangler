import { readFileSync } from 'fs';
import { join } from 'path';
import { describe, expect, it } from 'vitest';

const readSite = (path: string) => readFileSync(join(__dirname, path), 'utf8');

describe('website onboarding routes', () => {
  it('does not load the retired Create analytics script', () => {
    expect(readSite('index.html')).not.toContain('createcdn.com');
    expect(readSite('_headers')).not.toContain('createcdn.com');
  });

  it('routes every workspace entry point into the Flutter web app', () => {
    // Self-serve sign-up lives in the Flutter app (features/auth/sign_up_screen.dart),
    // which uses hash routing under /app/. The retired start/ page must not come back.
    expect(readSite('index.html')).toContain('href="app/#/sign-up"');
    expect(readSite('index.html')).not.toContain('href="start/"');
    expect(readSite('_redirects')).toMatch(/^\/start\/ \/app\/#\/sign-up 302$/m);
  });

  it('lets the Flutter web app reach Supabase without loosening script-src', () => {
    const worker = readSite('_worker.js');
    expect(worker).toContain("script-src 'self' 'wasm-unsafe-eval' https://browser.sentry-cdn.com;");
    // Pinned to the production project host, not every *.supabase.co project (audit F-06).
    expect(worker).toContain("connect-src 'self' https://puttwjwmwrzmhpsjykuj.supabase.co wss://puttwjwmwrzmhpsjykuj.supabase.co");
    expect(worker).not.toContain('https://*.supabase.co');
    // Flutter's index.html relies on <base href="/app/">.
    expect(worker).toContain("base-uri 'self'");
    expect(worker).not.toContain("'unsafe-eval'");
  });

  it('sends the security headers the join flow depends on', () => {
    // This origin serves the invite/join flow and the tokens with it, so the
    // header set is part of that flow's threat model, not decoration.
    const headers = readSite('_headers');
    expect(headers).toContain('Strict-Transport-Security: max-age=31536000; includeSubDomains');
    expect(headers).toContain('X-Content-Type-Options: nosniff');
    expect(headers).toContain('X-Frame-Options: DENY');
    expect(headers).toContain("frame-ancestors 'none'");
    expect(headers).toContain("object-src 'none'");
    expect(headers).toContain("base-uri 'none'");
  });

  it('does not commit to HSTS preload without a deliberate decision', () => {
    // Preload submission is effectively irreversible for months and binds every
    // present and future subdomain to HTTPS. If this ever becomes intentional,
    // delete this test in the same commit that adds the directive.
    //
    // Asserts on the directive, not the whole file: the comment above the
    // header explains why preload is omitted, and a naive substring match on
    // the file flags that prose as a violation.
    const sts = readSite('_headers')
      .split(/\r?\n/)
      .filter((line) => line.trim().startsWith('Strict-Transport-Security:'));
    expect(sts).toHaveLength(1);
    expect(sts[0]).not.toContain('preload');
  });

  it('does not allow an unpinned third-party script host', () => {
    const headers = readSite('_headers');
    expect(headers).not.toContain('https://unpkg.com');
    for (const file of ['index.html', 'join/index.html', 'billing/index.html']) {
      const source = readSite(file);
      const externalScripts = [...source.matchAll(/<script\b[^>]*\bsrc=["']https?:\/\/[^>]*>/g)];
      for (const [tag] of externalScripts) {
        expect(tag).toMatch(/\bintegrity=["']sha384-/);
      }
    }
  });

  it('does not depend on the retired legacy API', () => {
    // The Cloud Run API was retired; its host must not reappear in pages or the CSP.
    for (const file of ['join/index.html', 'support/index.html', '_headers', '_worker.js']) {
      expect(readSite(file)).not.toContain('run.app');
    }
    expect(readSite('join/index.html')).not.toContain('fetch(');
    expect(readSite('support/index.html')).not.toContain('fetch(');
  });

  it('tells customers to cancel through support; Apple never bills for the service', () => {
    // Subscriptions are not sold through Apple (docs/production-operations.md).
    for (const [file, heading] of [
      ['support/index.html', 'How do I manage or cancel my subscription?'],
      ['terms/index.html', '<h2>Subscriptions</h2>'],
    ]) {
      const answer = readSite(file).split(heading)[1].split(/<\/(?:dd|p)>/)[0];
      expect(answer).toContain('mailto:admin@venuewrangler.com');
      expect(answer).not.toContain('Apple bills');
      expect(readSite(file)).not.toContain('purchased in the iOS app');
    }
  });

  it('does not advertise features the product does not have', () => {
    const marketing = readFileSync(join(__dirname, '../packages/marketing/src/App.tsx'), 'utf8');
    for (const page of [marketing, readSite('faq/index.html')]) {
      expect(page).not.toMatch(/barcode|clover|\bresy\b|opentable|sevenrooms/i);
      expect(page).not.toMatch(/vendor status|alerts for (late|missed)/i);
      expect(page).not.toMatch(/copy (from )?previous|apply (shift )?templates|pay-period windows/i);
    }
  });
});
