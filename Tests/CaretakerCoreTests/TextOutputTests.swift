import Testing
@testable import CaretakerCore

@Test func terminalNamesHaveControlAndFormatCharactersReplaced() {
    #expect(sanitizedName("evil\u{1B}[31m\n") == "evil?[31m?")
    #expect(sanitizedName("a\u{202E}b\u{7F}") == "a?b?")
    #expect(sanitizedName("Google Chrome Helper") == "Google Chrome Helper")
}
