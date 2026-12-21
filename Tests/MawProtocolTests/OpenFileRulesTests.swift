import Testing

@testable import MawProtocol

/// The refused-type decision as a pure function, with types given as conformance predicates,
/// so that it runs without a type database (docs/decisions/0032-mac-file-checks.md).
@Suite struct OpenFileRulesTests {
    /// A type that conforms to exactly `identifiers`.
    static func type(_ identifiers: String...) -> (String) -> Bool {
        { identifiers.contains($0) }
    }

    @Test func decidesInTheOrderOfTheChecks() {
        func refusal(_ file: OpenFileAttributes) -> OpenRefusedKind? {
            OpenFileRules.refusal(for: file)
        }
        #expect(refusal(OpenFileAttributes(kind: .other, isPackage: true)) == .special)
        #expect(refusal(OpenFileAttributes(kind: .regular, isExecutable: true)) == .executable)
        #expect(refusal(OpenFileAttributes(kind: .regular, isMachO: true)) == .executable)
        // Execute bits and headers concern regular files; a folder's are its search permission.
        #expect(refusal(OpenFileAttributes(kind: .directory, isExecutable: true)) == nil)
        #expect(refusal(OpenFileAttributes(kind: .directory, isPackage: true)) == .bundle)
        #expect(
            refusal(
                OpenFileAttributes(
                    kind: .regular, pathExtension: "P7B", contentType: Self.type("public.font")))
                == .certificate)
        #expect(
            refusal(
                OpenFileAttributes(
                    kind: .regular, pathExtension: "dmg",
                    extensionTypes: [Self.type("com.apple.disk-image")],
                    contentType: Self.type("public.font")))
                == .diskImage)
        #expect(
            refusal(OpenFileAttributes(kind: .regular, contentType: Self.type("public.font")))
                == .font)
        #expect(
            refusal(
                OpenFileAttributes(
                    kind: .regular, pathExtension: "pdf",
                    extensionTypes: [Self.type("com.adobe.pdf")],
                    contentType: Self.type("com.adobe.pdf")))
                == nil)
    }

    @Test func aTypeIsRefusedAsTheFirstKindItConformsTo() {
        // An installer package is a package too; the more specific kind comes first.
        #expect(
            RefusedTypes.kind(
                conformingTo: Self.type("com.apple.package", "com.apple.installer-package"))
                == .installer)
        #expect(RefusedTypes.kind(conformingTo: Self.type("public.plain-text")) == nil)
    }

    @Test func anExtensionIsRefusedAsTheFirstKindOfAnyOfItsTypes() {
        #expect(
            RefusedTypes.kind(
                ofExtension: "x",
                types: [Self.type("public.font"), Self.type("com.apple.disk-image")])
                == .diskImage)
        #expect(RefusedTypes.kind(ofExtension: "LDIF", types: []) == .contact)
        #expect(RefusedTypes.kind(ofExtension: "txt", types: [Self.type("public.text")]) == nil)
    }
}
