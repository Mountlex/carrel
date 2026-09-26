# Encryption declaration preparation

Prepared September 12, 2026 for Carrel App 1.1.0 (7), Apple ID 6758618954.

## Current status

The account holder subsequently asked to exclude France from this release. On September 12, 2026, App Store Connect availability was saved for 174 countries/regions and France was verified as unavailable. The build questionnaire was answered with standard algorithms beyond the Apple OS and **No** to distribution in France. The Missing Compliance warning cleared. After reloading, Add for Review succeeded and the submission draft marked version 1.1.0 (7) ready to submit. Final submission has not been performed.

No French documents were sent or uploaded. The filled but unsigned ANSSI form, technical dossier and unsent email remain under `/private/tmp/carrel-encryption/` for possible future use. They contain personal contact information and are outside the repository. The prior worldwide-including-France preparation has been superseded for this release.

## Technical evidence

- `Carrel/Carrel.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved` pins Convex Swift 0.8.1, revision `125b71b2f8725931a5b0e8252f0799ef2adad120`.
- Its `Package.swift` bundles `libconvexmobile-rs.xcframework`.
- The archived executable contains version strings for Convex Rust 0.10.3, rustls 0.23.32, tokio-rustls 0.26.4, tokio-tungstenite 0.28.0, and aws-lc-rs 1.14.1. TLS 1.2/1.3 paths and AWS-LC provider code are present. This is not limited to Apple operating-system encryption.
- The published Convex Rust 0.10.3 source uses `connect_async` in `src/sync/web_socket_manager.rs`; the Swift app supplies no custom TLS configuration.
- The rustls 0.23.32 AWS-LC provider source lists AES-GCM, ChaCha20-Poly1305, ECDHE and hybrid X25519/ML-KEM-768, SHA-2/HMAC/HKDF, and RSA/ECDSA/Ed25519 verification capabilities. The dossier distinguishes provider capabilities from algorithms negotiated on an individual connection.
- Native code also uses Apple CryptoKit SHA-256 and 32-byte `SecRandomCopyBytes` outputs to bind mobile sign-in requests, Apple Keychain for session storage, and URLSession for HTTPS.
- SHA-256 of the executable in `/private/tmp/Carrel-1.1.0-7.xcarchive/Products/Applications/Carrel.app/Carrel`: `5f78e0a71282e218e22d296a8acb4a2dee16d12106a0dd65451b5f392fccbcfb`.

## If France is added later

Revisit Apple's encryption questionnaire before enabling France. Review and, if still applicable, update the prepared ANSSI documents for the then-current build, arrange the account holder's signature and submission, and complete Apple's required documentation process. No ANSSI classification, receipt or approval has been claimed. Do not send the old draft automatically.

Sources: [Apple's encryption-document requirements](https://developer.apple.com/help/app-store-connect/reference/app-information/export-compliance-documentation-for-encryption/), [ANSSI forms and electronic submission](https://cyber.gouv.fr/reglementation/reglementation-identite-confiance-numerique/controles-reglementaires-cryptographie/controle-moyen-de-cryptologie/controle-reglementaire-cryptographie-formulaires/), [rustls provider source at 0.23.32](https://github.com/rustls/rustls/blob/v/0.23.32/rustls/src/crypto/aws_lc_rs/mod.rs).
