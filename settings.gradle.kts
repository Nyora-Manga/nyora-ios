rootProject.name = "nyora-native-engine"

// Self-contained GraalVM native-image module that compiles the Kotatsu parser
// engine (kotatsu-parsers-redo) to an iOS-linkable native static library, so the
// Nyora iOS app parses ~960 sources fully on-device with NO cloud helper. This
// module lives inside nyora-ios and depends on the PUBLISHED parser library — it
// does NOT depend on nyora-mac / nyora-shared.
