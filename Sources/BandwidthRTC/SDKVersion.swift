// The SDK version sent to the gateway on connect. It must equal the VERSION file at the package
// root followed by "-ios"; SDKVersionTests fails the build when the two differ, so a PR that bumps
// VERSION updates this line with it. It is a checked-in constant, not generated at build time, so
// apps that add this package need no build plugin (and so no plugin trust step in their CI).
enum SDKVersion {
    static let current = "1.6.1-ios"
}
