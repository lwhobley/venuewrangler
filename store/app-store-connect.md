# App Store Connect metadata stub

- App name: Venue Wrangler
- Subtitle: Venue operations for teams on the floor
- Category: Business
- Bundle ID: com.venuewrangler.app
- SKU: venue-wrangler-ios
- Privacy policy URL: https://venuewrangler.com/privacy
- Support URL: https://venuewrangler.com/support/
- Screenshots: iPhone portrait, `site/assets/screen-*.png` (1242x2688) or `site/assets/0*-*.png` (1284x2778). There are no iPad screenshots (2064x2752) in the repository; capture them before submitting if the build supports iPad.
- Review notes: Venue Wrangler is a restaurant operations app for scheduling, reservations, floor management, team communication, bar stock, and manager reporting. Users can create an individual account without a venue, then join a venue later by invite from a venue owner or admin.
- Review account: create a dedicated admin/manager account in production before submission and include the email/password in App Review notes. The account should belong to a seeded venue with staff, shifts, floor tables, reservations, chat messages, and an active/trialing subscription.

## App Privacy Summary

Keep this in step with section 2 of `site/privacy/index.html`, and use it for the App Privacy answers here and the Data safety form in Google Play. All of it is linked to the user, used for app functionality, and never used for tracking or advertising.

- Contact info: name, email address; guest names, phone numbers and email addresses that a venue enters.
- Location: precise location at the moment of clocking in or out, never in the background.
- Photos: profile photos, incident evidence, chat attachments. Bottle photos are sent to the AI provider when a venue has turned AI on, and are not stored.
- User content: chat messages, incident reports, notes, documents, schedules, tasks, inventory counts.
- Health: dietary and allergy notes that a venue enters for a guest.
- Financial info: hourly rate and PTO balance that a venue enters; subscription status. Card numbers go to Stripe and never reach the app.
- Purchases and sales: point-of-sale checks, tips and sales by employee, when a venue connects a POS.
- Identifiers: user ID, push token, device integrity result.
- Diagnostics: crash and error reports (Sentry), app version, device type.
