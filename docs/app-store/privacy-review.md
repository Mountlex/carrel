# App Privacy declaration

Prepared from the 1.1.0 (7) iOS source, Convex schema, authentication providers, notification registration, compilation-service logging, and the existing privacy policy. The account holder reviewed and approved the nine categories below on September 12, 2026. All nine were configured, published in App Store Connect, and verified after reloading the page that day.

## Published answers

Carrel collects data. All categories below are declared linked to the user's identity, used for **App Functionality**, and not used for tracking. The inspected app code contains no advertising or cross-app tracking integration.

| Category | Evidence in Carrel |
| --- | --- |
| Name | Account display names and repository commit authors are stored. |
| Email Address | Email/password authentication, OAuth profiles, and optional Overleaf connection details. |
| Photos or Videos | OAuth profile-picture URLs are stored in account profiles. This does not indicate camera access or photo-library uploads. |
| User ID | Carrel account IDs and provider account identifiers. |
| Device ID | Device identifiers scope mobile sessions and optional push registrations. |
| Other User Content | Repository names, URLs, tracked paths, paper metadata, PDFs, thumbnails, and version history. |
| Product Interaction | Persisted sign-in, session-use, notification-registration, and refresh/build-attempt timestamps used for operation and security. |
| Performance Data | Compilation-service logs record job duration and process memory measurements with request correlation identifiers. |
| Other Diagnostic Data | Compilation errors and job status are retained with paper/account associations. |

The mobile privacy manifest already declares Name, Email Address, User ID, Device ID, and Other User Content. The App Store answers also need to reflect the service behind the app; the native manifest is not the complete evidence for the label.

## Maintenance notes

- Functional activity timestamps are declared as Product Interaction; the absence of an analytics SDK does not imply these records are absent.
- Photos or Videos includes the stored OAuth profile-picture references. The app does not offer camera capture or a photo-library upload flow.
- Performance and diagnostic categories include service-side operation. Request correlation is retained; no anonymization guarantee has been asserted. No production log contents were inspected for this declaration. Reassess additional hosting/SDK telemetry when those integrations change.
- The schema has optional phone fields inherited from authentication support, but the inspected sign-in providers do not collect a phone number. Schema capacity alone does not establish actual collection.
- The public privacy policy covers mobile device identifiers, push tokens, notification preferences, and account deletion (updated December 28, 2026). Its promise that remaining copies are deleted within 30 days depends on hosting log and backup retention, which this repository does not control.

## Local evidence

- `convex/schema.ts`: account, repository, paper, compilation, mobile-session, device-token, and rate-limit records.
- `convex/auth.ts`: configured email/password, GitHub, and GitLab providers.
- `Carrel/Carrel/Core/Notifications/PushNotificationManager.swift`: optional APNs registration and identifier-for-vendor submission.
- `Carrel/Carrel/PrivacyInfo.xcprivacy`: native collection and required-reason API manifest.
- `latex-service/lib/requestJob.js` and `latex-service/lib/logger.js`: job timing, memory measurements, outcomes, and request-scoped logs.
- `src/routes/privacy.tsx`: current public privacy-policy text.

Apple defines collection as off-device transmission retained beyond servicing a request and includes integrated third-party practices. See [Apple's App Privacy details](https://developer.apple.com/app-store/app-privacy-details/) when reviewing the final categories and purposes.
