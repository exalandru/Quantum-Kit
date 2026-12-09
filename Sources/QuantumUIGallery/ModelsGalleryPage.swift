import QuantumModels
import QuantumUI
import SwiftUI

/// The in-app Models sheet over a stand-in app window, in the seven states of `models-sheet.html`.
struct ModelsGalleryPage: View {
    @State private var state: ModelsState = ModelsState(rawValue: ProcessInfo.processInfo.environment["QUANTUM_GALLERY_STATE"] ?? "") ?? .list
    @State private var models: AppModels?
    @State private var failure: String?
    private let bare = ProcessInfo.processInfo.environment["QUANTUM_GALLERY_STATE"] != nil

    var body: some View {
        VStack(spacing: 0) {
            if !bare { picker }
            ZStack(alignment: .top) {
                AppBackdrop()
                Theme.sheetBackdrop.padding(.top, 46)
                if let models {
                    ModelsSheet(models: models, portalLink: .shown, onDone: {}).padding(.top, 46)
                } else if let failure {
                    Text(failure).foregroundStyle(Theme.down).padding(.top, 200)
                }
            }
            .frame(width: 1440, height: 900)
        }
        .background(Theme.window)
        .task(id: state) {
            models = nil
            do { models = try await ModelsFixtures.make(state) } catch { failure = String(describing: error) }
        }
    }

    var picker: some View {
        HStack(spacing: Theme.s2) {
            QHeaderLabel("Models sheet")
            ForEach(ModelsState.allCases) { s in
                Button(s.title) { state = s }
                    .buttonStyle(.plain).font(Theme.fontSM(state == s ? .semibold : .regular))
                    .foregroundStyle(state == s ? Theme.accent : Theme.muted).padding(.horizontal, 14).frame(height: 30)
                    .background(Capsule().fill(state == s ? Theme.accentTint : Theme.sunken))
                    .overlay(Capsule().strokeBorder(state == s ? Theme.accentLine : Theme.line))
            }
            Spacer()
        }.padding(.horizontal, Theme.s3).frame(height: 44)
    }
}

/// Stand-in for the app window behind the sheet (the mockup draws a screenshot of Quantum Upscaler): toolbar and blurred panels.
private struct AppBackdrop: View {
    var body: some View {
        ZStack(alignment: .top) {
            Theme.bg
            HStack(alignment: .top, spacing: 20) {
                VStack(spacing: 14) { ForEach(0..<5, id: \.self) { _ in RoundedRectangle(cornerRadius: 12).fill(Theme.panel).frame(height: 110) } }.frame(width: 360)
                RoundedRectangle(cornerRadius: 12).fill(Theme.sunken).frame(maxWidth: .infinity).frame(height: 560)
                VStack(spacing: 14) { ForEach(0..<4, id: \.self) { _ in RoundedRectangle(cornerRadius: 12).fill(Theme.panel).frame(height: 120) } }.frame(width: 300)
            }.padding(.top, 70).padding(.horizontal, 20).blur(radius: 3)
            HStack(spacing: 8) {
                Circle().fill(Color(.sRGB, red: 1, green: 0.37, blue: 0.34)).frame(width: 12, height: 12)
                Circle().fill(Color(.sRGB, red: 1, green: 0.74, blue: 0.18)).frame(width: 12, height: 12)
                Circle().fill(Color(.sRGB, red: 0.16, green: 0.79, blue: 0.25)).frame(width: 12, height: 12)
                Text("Quantum Upscaler").font(Theme.fontSM(.semibold)).foregroundStyle(Theme.text).padding(.leading, 12)
                Spacer()
                QTag("1 running"); QTag("1 waiting")
                Button { } label: { Text("Start queue") }.buttonStyle(QButtonStyle(kind: .primary))
            }
            .padding(.horizontal, 16).frame(height: 46).background(Theme.panel)
        }
    }
}
