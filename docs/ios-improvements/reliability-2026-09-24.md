# iOS reliability and iPad reading — 24 September 2026

The iPad paper reader now opens across the full app window, with Done to close it. It uses the same presentation for library selections, newly added papers, and notification/deep-link navigation. In iPad multitasking, it fills Carrel's allocated window. The iPhone presentation is unchanged.

Downloaded PDFs are associated with their paper and account, so a rebuild changing the server URL does not hide the last readable download. The reader opens that saved copy immediately and keeps it visible if the newer download fails. It explains when a previous version is being shown, and sharing uses the displayed PDF. Download references survive an app restart, exclude other accounts, and are removed by download clearing. Paper revision timestamps prevent stale library metadata or late downloads from replacing a newer saved reference. File validation is reused while the on-disk file remains unchanged.

Adding a paper snapshots the submitted fields, prevents duplicate submissions and accidental dismissal during saving, preserves input after errors, and opens the resulting paper for its initial build. Build failures remain visible with a retry path. Canceled navigation and account changes reject late results. File and folder names wrap at larger text sizes, and file-picker controls have descriptive accessibility labels and sufficient touch areas.

Reader subscriptions recover after disconnection and display a retry state without replacing an existing PDF with an empty screen. Push registration waits for authenticated connectivity, retries temporary failures with bounded delays, and resumes on foreground/reconnection. Logout prevents obsolete registration retries.

Semantic colors now adapt to light, dark, and increased contrast settings. Contrast tests cover text on the main backgrounds, tinted status badges, and filled accent buttons. Repository icons scale with larger text, and meaningful metadata uses stronger contrast. These checks cover the tested components and do not establish complete accessibility conformance.

The iOS CI workflow now runs on both iPhone and iPad simulators and saves separate results. Native integration coverage presents the production reader modifier, checks that the iPad presentation fills its window, searches a local PDF using the actual system find panel, and opens/dismisses the system share sheet.

## Visual checks

Actual iPad simulator captures using production components and local sample data:

- [Light appearance](ipad-components-light-2026-09-24.png)
- [Dark appearance with increased contrast](ipad-components-dark-contrast-2026-09-24.png)
- [Largest accessibility text size](ipad-components-large-text-2026-09-24.png)
- [Full-screen reader presentation with a local test PDF](ipad-full-screen-reader-2026-09-24.png)

The temporary component preview is removed from the delivered app source. The reader capture uses the production presentation modifier and PDF component in a native test host.

## Validation results

- Xcode 27.0, iOS 26.2: **77 tests in 13 suites passed on iPhone 17 Pro and iPad Pro 13-inch (M5)**, using the final source without the temporary preview.
- Coverage includes offline version persistence and revision ordering, failed/in-flight replacements, duplicate creation and account changes, reconnecting subscriptions, bounded push registration retries, settings rollback, native PDF search results, share-controller presentation/dismissal, and adaptive color contrast.
- The native iPad test verifies that the presented reader bounds equal the app window bounds. It also checks PDFKit's actual installed find interaction and search result count; the enabled getter returned false on this simulator despite the working interaction.
- Source formatting checks passed. No app-source compiler warnings were emitted; Xcode reported its usual skipped AppIntents metadata extraction message and simulator system logs.
- The updated GitHub Actions matrix is local and has not run on GitHub.

## Validation limits

The iPadOS simulator's windowing mode rejected programmatic orientation changes, so system rotation and interactive multitasking resizing still require a manual device check. Hardware keyboard traversal, VoiceOver reading order, live authentication/builds, and APNs delivery were not exercised against a physical device in this pass. The automated tests use local PDFs and injected network failures.

These changes are local and require a new iOS build to reach installed apps. No backend or website deployment is required for this round.
