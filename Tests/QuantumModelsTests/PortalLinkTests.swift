import Testing
import QuantumUpdates
@testable import QuantumModels

@Suite struct PortalLinkTests {
    @Test func automaticFollowsTheInjectedDetection() {
        #expect(ModelsSheet.footerLink(.automatic, detector: .present) == .manage)
        #expect(ModelsSheet.footerLink(.automatic, detector: .absent) == .optional)
    }

    @Test func forcedModesIgnoreDetection() {
        #expect(ModelsSheet.footerLink(.shown, detector: .absent) == .manage)
        #expect(ModelsSheet.footerLink(.hidden, detector: .present) == .none)
        #expect(ModelsSheet.footerLink(.hidden, detector: .absent) == .none)
    }

    @Test func quietLinkTextAndURL() {
        #expect(QuantumPortal.optionalLinkTitle == "Optional · Quantum Portal")
        #expect(QuantumPortal.pageURL.absoluteString == "https://exalandru.com/quantum-portal")
    }

    @Test func downloadPagesAgreeWithTheSuiteAppWebsites() {
        for app in SuiteApp.all { #expect(UpdateApp.all.first { $0.id == app.id }?.downloadPage == app.website, "\(app.id)") }
    }
}
