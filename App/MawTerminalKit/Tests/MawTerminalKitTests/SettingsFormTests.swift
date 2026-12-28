import MawTerminalKit
import Testing

@Suite struct SettingsFormTests {
    let profiles = [Profile.localShell("/bin/zsh")]

    func form(_ change: (inout Settings) -> Void = { _ in }) -> SettingsForm {
        var settings = Settings()
        change(&settings)
        return SettingsForm(settings: settings, profiles: profiles)
    }

    @Test func pagesListTheirFields() {
        #expect(
            form().fields(on: .appearance).map(\.label) == [
                "theme", "font family", "font size", "cursor", "background opacity",
            ])
        #expect(
            form().fields(on: .general).map(\.label) == [
                "default profile", "local shell", "programs write clipboard", "show key hints",
                "confirm close", "confirm quit",
            ])
        #expect(form().fields(on: .keyboard).isEmpty)
        // The profiles themselves arrived with phase 11b; their own settings have not.
        #expect(
            SettingsPage.profiles.placeholder
                == "Settings for each profile arrive in a later version (roadmap phase 11).")
        #expect(SettingsPage.distributions.placeholder != nil)
        #expect(SettingsPage.appearance.placeholder == nil)
    }

    @Test func valuesAreFormattedForDisplay() {
        let fields = form { $0.backgroundOpacity = 0.85 }.fields(on: .appearance)
        #expect(fields.map(\.value) == ["maw Default", "IBM Plex Mono", "13", "block", "85%"])
    }

    @Test func themesCycleAndWrap() {
        let last = Theme.builtIn.last!.name
        #expect(form().stepping(.theme, forward: true).theme == "Catppuccin Mocha")
        #expect(form().stepping(.theme, forward: false).theme == last)
        #expect(form { $0.theme = last }.stepping(.theme, forward: true).theme == "maw Default")
    }

    @Test func numbersStepWithinTheirRanges() {
        #expect(form().stepping(.fontSize, forward: true).fontSize == 14)
        #expect(
            form { $0.fontSize = Settings.fontSizeRange.upperBound }
                .stepping(.fontSize, forward: true).fontSize == Settings.fontSizeRange.upperBound)
        #expect(form().stepping(.backgroundOpacity, forward: false).backgroundOpacity == 0.95)
        #expect(form().stepping(.backgroundOpacity, forward: true).backgroundOpacity == 1)
    }

    @Test func togglesAndConfirmationChoicesFlip() {
        #expect(form().stepping(.showKeyHints, forward: true).showKeyHints == false)
        #expect(
            form().stepping(.confirmClose, forward: true).confirmCloseWithRunningProcess == false)
        #expect(
            form().choosing(.confirmQuit, index: 1).confirmQuitWithRunningProcess == false)
    }

    @Test func choosingFromAListSetsTheValue() {
        #expect(form().choosing(.cursorShape, index: 2).cursorShape == .underline)
        #expect(form().choosing(.fontFamily, index: 2).fontFamily == "Menlo")
        #expect(form().choosing(.clipboardWrite, index: 2).clipboardWrite == .on)
        // An index outside the list changes nothing.
        #expect(form().choosing(.cursorShape, index: 9) == Settings())
    }

    @Test func aCustomFontFamilyIsOffered() {
        let fields = form { $0.fontFamily = "Fira Code" }.fields(on: .appearance)
        guard case .choice(let options, let selected) = fields[1].kind else {
            Issue.record("font family is not a choice")
            return
        }
        #expect(options.last == "Fira Code")
        #expect(selected == options.count - 1)
    }

    /// The options are the listed profiles. A setting that names a distribution the list does
    /// not contain shows that name, as the last option; one in another case shows the listed
    /// spelling.
    @Test func theDefaultProfileShowsTheSettingAmongTheGivenProfiles() {
        let profiles = Settings().profiles(distributions: ["Ubuntu-24.04"])
        func field(_ value: String) -> SettingsForm.Field? {
            var settings = Settings()
            settings.defaultProfile = value
            return SettingsForm(settings: settings, profiles: profiles).fields(on: .general).first
        }
        let options = profiles.map(\.paletteName)
        #expect(options.contains("Ubuntu-24.04") && !options.contains("Debian-13"))
        #expect(field("distribution:Debian-13")?.value == "Debian-13")
        #expect(
            field("distribution:Debian-13")?.kind
                == .choice(options: options + ["Debian-13"], selected: options.count))
        #expect(field("distribution:ubuntu-24.04")?.value == "Ubuntu-24.04")
        #expect(field("distribution:ubuntu-24.04")?.kind == .choice(options: options, selected: 1))
        let form = SettingsForm(settings: Settings(), profiles: profiles)
        #expect(
            form.choosing(.defaultProfile, index: 1).defaultProfile == "distribution:Ubuntu-24.04")
    }

    /// ←→ on a setting that names a distribution the list does not contain moves from that
    /// value: forward wraps to the first profile, back goes to the last listed one.
    @Test func steppingFromADistributionThatIsNotListedStartsFromIt() {
        var settings = Settings()
        settings.defaultProfile = "distribution:Debian-13"
        let form = SettingsForm(
            settings: settings, profiles: settings.profiles(distributions: ["Ubuntu-24.04"]))
        #expect(
            form.stepping(.defaultProfile, forward: true).defaultProfile
                == Profile.defaultDistributionID)
        #expect(
            form.stepping(.defaultProfile, forward: false).defaultProfile == Profile.localShellID)
        #expect(form.choosing(.defaultProfile, index: 3).defaultProfile == "distribution:Debian-13")
    }

    @Test func anEmptyLocalShellMeansTheLoginShell() {
        #expect(form().settingText(.localShell, to: "  /bin/bash ").localShell == "/bin/bash")
        #expect(
            form { $0.localShell = "/bin/bash" }.settingText(.localShell, to: "  ").localShell
                == nil)
        let shellField = form().fields(on: .general)[1]
        #expect(shellField.value.hasPrefix("login shell ("))
    }
}
