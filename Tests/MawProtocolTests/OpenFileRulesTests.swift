import Testing

@testable import MawProtocol

/// The refused-type decision as a pure function, with types given as conformance predicates,
/// so that it runs without a type database (docs/decisions/0032-mac-file-checks.md).
@Suite struct OpenFileRulesTests {
    /// A type that conforms to exactly `identifiers`.
    static func type(_ identifiers: String...) -> (String) -> Bool {
        { identifiers.contains($0) }
    }

    /// The decision on a file of `kind` with only the attributes that a test names.
    static func refusal(
        _ kind: OpenFileAttributes.Kind, isExecutable: Bool = false, isMachO: Bool = false,
        isPackage: Bool = false, pathExtension: String = "",
        extensionTypes: [(String) -> Bool] = [], contentType: ((String) -> Bool)? = nil
    ) -> OpenRefusedKind? {
        OpenFileRules.refusal(
            for: OpenFileAttributes(
                kind: kind, isExecutable: isExecutable, isMachO: isMachO, isPackage: isPackage,
                pathExtension: pathExtension, extensionTypes: extensionTypes,
                contentType: contentType))
    }

    @Test func decidesInTheOrderOfTheChecks() {
        #expect(Self.refusal(.other, isPackage: true) == .special)
        #expect(Self.refusal(.regular, isExecutable: true) == .executable)
        #expect(Self.refusal(.regular, isMachO: true) == .executable)
        // Execute bits and headers concern regular files; a folder's are its search permission.
        #expect(Self.refusal(.directory, isExecutable: true) == nil)
        #expect(Self.refusal(.directory, isPackage: true) == .bundle)
        #expect(
            Self.refusal(.regular, pathExtension: "P7B", contentType: Self.type("public.font"))
                == .certificate)
        #expect(
            Self.refusal(
                .regular, pathExtension: "dmg", extensionTypes: [Self.type("com.apple.disk-image")],
                contentType: Self.type("public.font"))
                == .diskImage)
        #expect(Self.refusal(.regular, contentType: Self.type("public.font")) == .font)
        #expect(
            Self.refusal(
                .regular, pathExtension: "pdf", extensionTypes: [Self.type("com.adobe.pdf")],
                contentType: Self.type("com.adobe.pdf"))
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
