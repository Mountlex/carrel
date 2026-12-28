import { createFileRoute, Link } from "@tanstack/react-router";

export const Route = createFileRoute("/privacy")({
  component: PrivacyPolicy,
});

function PrivacyPolicy() {
  return (
    <div className="mx-auto max-w-3xl py-8">
      <Link
        to="/"
        className="mb-6 inline-flex items-center text-sm text-gray-600 hover:text-gray-900 dark:text-gray-400 dark:hover:text-gray-100"
      >
        <svg className="mr-2 h-4 w-4" fill="none" stroke="currentColor" viewBox="0 0 24 24">
          <path strokeLinecap="round" strokeLinejoin="round" strokeWidth={2} d="M15 19l-7-7 7-7" />
        </svg>
        Back to Gallery
      </Link>

      <h1 className="mb-8 font-serif text-4xl font-normal text-gray-900 dark:text-gray-100">
        Privacy Policy
      </h1>

      <div className="prose prose-gray dark:prose-invert max-w-none">
        <p className="text-sm text-gray-500 dark:text-gray-400">Last updated: December 28, 2026</p>

        <section className="mt-8">
          <h2 className="text-xl font-medium text-gray-900 dark:text-gray-100">Overview</h2>
          <p className="mt-3 text-gray-600 dark:text-gray-400">
            Carrel is a service for previewing and organizing PDF papers from Git repositories.
            This privacy policy explains what data we collect, how we use it, and your rights
            regarding your personal information.
          </p>
        </section>

        <section className="mt-8">
          <h2 className="text-xl font-medium text-gray-900 dark:text-gray-100">Data We Collect</h2>

          <h3 className="mt-4 text-lg font-medium text-gray-800 dark:text-gray-200">Account Information</h3>
          <p className="mt-2 text-gray-600 dark:text-gray-400">
            When you sign in with GitHub or GitLab, we receive and store:
          </p>
          <ul className="mt-2 list-disc pl-6 text-gray-600 dark:text-gray-400">
            <li>Your username and display name</li>
            <li>Your email address</li>
            <li>Your profile picture URL</li>
            <li>OAuth access tokens (encrypted) to access your repositories</li>
          </ul>
          <p className="mt-2 text-gray-600 dark:text-gray-400">
            If you sign in with email/password, we store your email address and a securely
            hashed password.
          </p>
          <p className="mt-2 text-gray-600 dark:text-gray-400">
            If you connect Overleaf or a self-hosted GitLab instance, we store the email address
            or instance address you enter and your access token (encrypted).
          </p>

          <h3 className="mt-4 text-lg font-medium text-gray-800 dark:text-gray-200">Repository Data</h3>
          <p className="mt-2 text-gray-600 dark:text-gray-400">
            When you add a repository to Carrel, we store:
          </p>
          <ul className="mt-2 list-disc pl-6 text-gray-600 dark:text-gray-400">
            <li>Repository URL and name</li>
            <li>File paths you choose to track</li>
            <li>PDF files and thumbnails (cached for performance)</li>
            <li>Paper metadata (titles, authors)</li>
            <li>Commit details (commit identifiers, messages, times, and author names)</li>
            <li>Build results and error logs</li>
          </ul>
          <p className="mt-2 text-gray-600 dark:text-gray-400">
            If you upload a PDF directly, we store the file, its title, and a thumbnail.
          </p>
          <p className="mt-2 text-gray-600 dark:text-gray-400">
            Papers are private unless you make them public. Anyone with the link of a public paper
            can read its PDF and see its title and authors.
          </p>

          <h3 className="mt-4 text-lg font-medium text-gray-800 dark:text-gray-200">Device and Notification Data</h3>
          <p className="mt-2 text-gray-600 dark:text-gray-400">
            When you sign in on a mobile device, we store:
          </p>
          <ul className="mt-2 list-disc pl-6 text-gray-600 dark:text-gray-400">
            <li>A device identifier, so that you can stay signed in on that device</li>
            <li>
              If you allow notifications: a push token, the platform and app version, and when the
              device was last registered
            </li>
            <li>Your notification preferences</li>
          </ul>

          <h3 className="mt-4 text-lg font-medium text-gray-800 dark:text-gray-200">Usage Data</h3>
          <p className="mt-2 text-gray-600 dark:text-gray-400">
            We collect basic usage information to run, secure, and improve the service:
          </p>
          <ul className="mt-2 list-disc pl-6 text-gray-600 dark:text-gray-400">
            <li>When you sign in, and when your sessions start and expire</li>
            <li>When you refresh or build papers, to limit excessive use</li>
            <li>Errors, duration, and memory use of paper builds</li>
          </ul>
        </section>

        <section className="mt-8">
          <h2 className="text-xl font-medium text-gray-900 dark:text-gray-100">How We Use Your Data</h2>
          <ul className="mt-3 list-disc pl-6 text-gray-600 dark:text-gray-400">
            <li>To provide the Carrel service (syncing papers, generating previews)</li>
            <li>To authenticate you and secure your account</li>
            <li>To send the notifications you turn on</li>
            <li>To communicate with you about your account if necessary</li>
            <li>To improve the service and fix bugs</li>
          </ul>
          <p className="mt-3 text-gray-600 dark:text-gray-400">
            We do not sell your personal information to third parties.
          </p>
        </section>

        <section className="mt-8">
          <h2 className="text-xl font-medium text-gray-900 dark:text-gray-100">Third-Party Services</h2>
          <p className="mt-3 text-gray-600 dark:text-gray-400">
            Carrel uses the following third-party services:
          </p>
          <ul className="mt-2 list-disc pl-6 text-gray-600 dark:text-gray-400">
            <li>
              <strong>Convex</strong> - Database and backend hosting (
              <a href="https://www.convex.dev/privacy" className="text-primary-600 hover:underline dark:text-primary-400">
                privacy policy
              </a>
              )
            </li>
            <li>
              <strong>GitHub</strong> - OAuth authentication and repository access (
              <a href="https://docs.github.com/en/site-policy/privacy-policies/github-privacy-statement" className="text-primary-600 hover:underline dark:text-primary-400">
                privacy policy
              </a>
              )
            </li>
            <li>
              <strong>GitLab</strong> - OAuth authentication and repository access (
              <a href="https://about.gitlab.com/privacy/" className="text-primary-600 hover:underline dark:text-primary-400">
                privacy policy
              </a>
              )
            </li>
            <li>
              <strong>Cloudflare</strong> - Website hosting and CDN (
              <a href="https://www.cloudflare.com/privacypolicy/" className="text-primary-600 hover:underline dark:text-primary-400">
                privacy policy
              </a>
              )
            </li>
            <li>
              <strong>Resend</strong> - Delivery of verification and password reset emails (
              <a href="https://resend.com/legal/privacy-policy" className="text-primary-600 hover:underline dark:text-primary-400">
                privacy policy
              </a>
              )
            </li>
            <li>
              <strong>Apple Push Notification service</strong> - Notifications on iPhone and iPad (
              <a href="https://www.apple.com/legal/privacy/" className="text-primary-600 hover:underline dark:text-primary-400">
                privacy policy
              </a>
              )
            </li>
            <li>
              <strong>Firebase Cloud Messaging (Google)</strong> - Notifications on Android (
              <a href="https://policies.google.com/privacy" className="text-primary-600 hover:underline dark:text-primary-400">
                privacy policy
              </a>
              )
            </li>
            <li>
              <strong>Overleaf</strong> and <strong>self-hosted GitLab</strong> - Repository access,
              only if you connect them
            </li>
          </ul>
        </section>

        <section className="mt-8">
          <h2 className="text-xl font-medium text-gray-900 dark:text-gray-100">Data Retention</h2>
          <p className="mt-3 text-gray-600 dark:text-gray-400">
            We retain your data for as long as your account is active. If you delete your account,
            we delete your account data, papers, PDFs, and thumbnails from our database and file
            storage. Any remaining copies, such as server logs and backups, are deleted within
            30 days.
          </p>
          <p className="mt-3 text-gray-600 dark:text-gray-400">
            When you sign out of the mobile app, or your session expires, we remove that
            device&apos;s push token.
          </p>
        </section>

        <section className="mt-8">
          <h2 className="text-xl font-medium text-gray-900 dark:text-gray-100">Your Rights</h2>
          <p className="mt-3 text-gray-600 dark:text-gray-400">
            You have the right to:
          </p>
          <ul className="mt-2 list-disc pl-6 text-gray-600 dark:text-gray-400">
            <li>Access your personal data</li>
            <li>Correct inaccurate data</li>
            <li>Delete your account and associated data</li>
            <li>Export your data</li>
            <li>Revoke OAuth access through GitHub/GitLab settings</li>
          </ul>
        </section>

        <section className="mt-8">
          <h2 className="text-xl font-medium text-gray-900 dark:text-gray-100">Security</h2>
          <p className="mt-3 text-gray-600 dark:text-gray-400">
            We take security seriously. All data is transmitted over HTTPS. Access tokens for
            GitHub, GitLab, and Overleaf are encrypted at rest. We do not store your GitHub or
            GitLab passwords.
          </p>
        </section>

        <section className="mt-8">
          <h2 className="text-xl font-medium text-gray-900 dark:text-gray-100">Mobile App</h2>
          <p className="mt-3 text-gray-600 dark:text-gray-400">
            The Carrel mobile app (Android and iOS) collects the same data as the web app, plus
            the device and notification data described above. On your device:
          </p>
          <ul className="mt-2 list-disc pl-6 text-gray-600 dark:text-gray-400">
            <li>PDFs, your paper list, and your reading position are stored for offline viewing</li>
            <li>Authentication tokens are stored securely in encrypted storage</li>
            <li>Papers are shared with other apps only when you choose to share or export them</li>
          </ul>
        </section>

        <section className="mt-8">
          <h2 className="text-xl font-medium text-gray-900 dark:text-gray-100">Changes to This Policy</h2>
          <p className="mt-3 text-gray-600 dark:text-gray-400">
            We may update this privacy policy from time to time. We will notify you of any
            significant changes by posting the new policy on this page with an updated date.
          </p>
        </section>

        <section className="mt-8">
          <h2 className="text-xl font-medium text-gray-900 dark:text-gray-100">Contact</h2>
          <p className="mt-3 text-gray-600 dark:text-gray-400">
            If you have questions about this privacy policy or your personal data, please
            contact us at{" "}
            <a href="mailto:privacy@carrelapp.com" className="text-primary-600 hover:underline dark:text-primary-400">
              privacy@carrelapp.com
            </a>
            .
          </p>
        </section>
      </div>
    </div>
  );
}
