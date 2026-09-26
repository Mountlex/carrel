# App Store submission preparation

App Store Connect contains **Carrel App**, Apple ID **6758618954**, bundle ID **app.carrel.Carrel**, under team **5B22W5F9J7**. Build **1.1.0 (7)** was uploaded and processed on September 12, 2026. Its export-compliance questionnaire is complete; the Missing Compliance warning cleared after France was excluded on September 12, 2026. This iOS version is separate from the repository/web release v0.7.0.

The English listing copy is in [en-US.json](en-US.json). The support URL uses the existing public GitHub issue tracker. Review the copy before submitting it for publication.

## Current preparation

- The app builds and archives with its existing Apple Development signing identity using Xcode 26.6 and the iOS 26.5 SDK. The local archive is `/private/tmp/Carrel-1.1.0-7.xcarchive`.
- The account holder accepted the updated agreement. Automatic App Store distribution signing and upload succeeded. The exported IPA is `/private/tmp/Carrel-1.1.0-7-export/Carrel.ipa`; its profile has `get-task-allow=false` and production push entitlement. The upload log is `/private/tmp/carrel-app-store-upload.log`. The build has not been submitted to App Review or published.
- Production backend, website, and LaTeX services were deployed with v0.7.0; their read-only health checks passed.
- The App Store draft is now **1.1.0**, with build **7** attached. Its English promotional text, description, keywords, support/marketing URLs, copyright, subtitle, Productivity category, and privacy-policy URL have been saved. Four approved screenshots have been uploaded: Library followed by Repositories for iPhone 6.9-inch and iPad 13-inch. Both sets and their order were verified after reloading App Store Connect. A dedicated review account and sign-in instructions have been saved in App Review details. Review contact details have been entered. The 4+ age rating is saved. The nine-category App Privacy label was approved by the account holder, published, and verified after reloading on September 12, 2026. Pricing is free. Current release availability covers 174 countries/regions; France was excluded at the account holder's request. The personal, non-commercial EU non-trader declaration is saved and its compliance status is Active.

## Current submission readiness

1. Apple's latest validation accepted version 1.1.0 (7) into a submission draft and displays “Element bereit zur Übermittlung” (item ready to submit). Content rights are no longer reported as a blocker. The assistant did not edit the content-rights declaration during the France-exclusion step. The final “Zur Prüfung übermitteln” button has not been clicked.
2. Encryption is complete for the current release: the account holder subsequently chose to exclude France. App Store Connect now lists 174 available countries/regions and France as unavailable. The build questionnaire was saved with standard encryption beyond Apple OS and no distribution in France; its Missing Compliance warning cleared. The prepared French paperwork remains unsigned and unsent for possible future use; see [encryption-review.md](encryption-review.md).

## Review account verification

The account holder approved a separate production review account, provisioned through Convex Auth on September 12, 2026, with a generated strong password and no email-code requirement. Its credentials and sign-in instructions are saved in App Store Connect; never put credentials in this repository. The account holder added one repository-backed sample paper, “NeurIPS submission”. Normal password sign-in and an authenticated library query succeeded. The latest check found build status `idle`, a PDF URL, and no sync error. A range request returned HTTP 206 and a `%PDF-` header. The verification session was signed out. App Review contact details are also entered.

## Submission validation

The first September 12, 2026 validation identified five requirements: age rating, export compliance, App Privacy, pricing, and content rights. After publishing App Privacy, a second “Add for Review” validation reported only two blockers: export-compliance documentation and content-rights information. Age rating, privacy, and pricing are complete. EU non-trader compliance is Active, and availability is configured for 174 countries/regions, excluding France. After France was excluded and encryption answers saved, the next validation succeeded: version 1.1.0 (7) was added to a submission draft and is marked ready to submit. The app has not been submitted to App Review.

## Assets and declarations still to finish

- Six local screenshot drafts were captured from the signed-in iPhone 17 Pro Max (1320 × 2868) and iPad Pro 13-inch (2064 × 2752). After reviewing them, the account holder approved only Library and Repositories for upload. On September 12, 2026, `iphone-01-library.png`, `iphone-02-repositories.png`, `ipad-01-library.png`, and `ipad-02-repositories.png` were uploaded to the English (USA) listing and verified as saved. Neither PDF reader screenshot was uploaded. All six local originals and `review.html` remain in `/private/tmp/carrel-app-store-screenshots`; they contain personal content and are not stored in the repository. The existing isolated card-preview images under `docs/ios-improvements` are development illustrations and are not submission screenshots.
- The published App Privacy declaration and source evidence are recorded in [privacy-review.md](privacy-review.md). The public privacy policy should be brought into alignment with the additional mobile and operational disclosures recorded there. The native privacy manifest alone does not establish the complete App Store privacy label.
- Confirm the app's encryption declaration using Apple's questionnaire and the shipped SDKs. Carrel uses Apple CryptoKit for SHA-256, but Convex Swift 0.8.1 also bundles Rust TLS code. Symbol inspection of `libconvexmobile.a` found `tokio_rustls` and `rustls` encryption routines; strings in the archived app confirmed `rustls-0.23.32` and `tokio-rustls-0.26.4`. Do not claim the build uses only Apple's operating-system encryption. For standard encryption beyond the OS and distribution in France, Apple's questionnaire displayed an instruction to upload export-compliance documentation and await approval. The questionnaire was cancelled without asserting an exemption. The account holder subsequently excluded France and the corresponding questionnaire answers cleared the compliance warning for build 7.
- Validate sign-in, repository access, and PDF reading before submitting the build. Account-deletion testing requires a disposable test account; do not delete the personal account used for screenshots.

## Simulator preparation

The previous simulator installation was a 1.0.5 (5) build without the required simulator signing entitlements. Sign-in reached local session storage but failed with Keychain status `-34018` (missing entitlement). Rebuilding 1.1.0 (7) with normal Xcode simulator signing generated the simulated `application-identifier` entitlement, and the rebuilt app was installed without erasing its data. The account holder then signed in successfully; the populated paper library was verified on the iPhone 17 Pro.

Use the project defaults for signing when building a simulator app for authenticated flows. Do not pass `CODE_SIGNING_ALLOWED=NO`. The prepared build is `/private/tmp/carrel-app-store-simulator-build/Build/Products/Debug-iphonesimulator/Carrel.app`, with its build log at `/private/tmp/carrel-app-store-simulator-build.log`.

The exported App Store IPA was checked separately: its distribution signature already contains `application-identifier=5B22W5F9J7.app.carrel.Carrel`, the team identifier, production push entitlement, and `get-task-allow=false`. The simulator signing repair did not change the uploaded build.

On the final iOS 26.5 screenshot devices, both personal-account sign-ins were verified, followed by app termination/relaunch and successful restoration of the populated library. PDF loading and local cache indicators were also verified on each device. No personal account or repository was deleted, and screenshot preparation did not change paper-sharing permissions.

Apple references: [upload builds](https://developer.apple.com/help/app-store-connect/manage-builds/upload-builds), [submit an app](https://developer.apple.com/help/app-store-connect/manage-submissions-to-app-review/submit-an-app), [screenshot sizes](https://developer.apple.com/help/app-store-connect/reference/app-information/screenshot-specifications), [export-compliance questionnaire](https://developer.apple.com/help/app-store-connect/manage-app-information/overview-of-export-compliance/).
