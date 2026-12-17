import SwiftUI

struct AddAccountView: View {
    private enum Method: String, Identifiable {
        case webLogin, cookie

        var id: String { rawValue }
    }

    @EnvironmentObject private var container: AppContainer
    @Environment(\.dismiss) private var dismiss
    @FocusState private var isEditingName: Bool
    @State private var accountName = ""
    @State private var previousAccountName = ""
    @State private var cookiePasteWarning = false
    @State private var ignoringProgrammaticNameEdit = false
    @State private var method: Method?
    @State private var didAddAccount = false

    private var labelLooksLikeCookie: Bool {
        cookiePasteWarning || DiagnosticRedaction.looksLikeCookie(accountName)
    }

    var body: some View {
        Form {
            Section {
                TextField("账号名称（可选）", text: $accountName)
                    .submitLabel(.done)
                    .focused($isEditingName)
                    .compatOnChange(of: accountName) { next in
                        let oldValue = previousAccountName
                        previousAccountName = next

                        if ignoringProgrammaticNameEdit {
                            ignoringProgrammaticNameEdit = false
                            return
                        }
                        if DiagnosticRedaction.looksLikeCookie(next) {
                            cookiePasteWarning = true
                            let reverted = DiagnosticRedaction.looksLikeCookie(oldValue) ? "" : oldValue
                            if reverted != next {
                                ignoringProgrammaticNameEdit = true
                                previousAccountName = reverted
                                accountName = reverted
                            }
                        } else {
                            cookiePasteWarning = false
                            let cleaned = next.replacingOccurrences(of: #"[\r\n]+"#, with: " ", options: .regularExpression)
                            let limited = String(cleaned.prefix(80))
                            if limited != next {
                                ignoringProgrammaticNameEdit = true
                                previousAccountName = limited
                                accountName = limited
                            }
                        }
                    }
            } header: {
                Text("账号信息")
            } footer: {
                if labelLooksLikeCookie {
                    Text("检测到粘贴了 Cookie，请点下方「导入 Cookie」粘贴。")
                        .foregroundStyle(AppTheme.danger)
                }
            }

            Section {
                Button {
                    choose(.webLogin)
                } label: {
                    Label("Google 网页登录", systemImage: "safari")
                }

                Button {
                    choose(.cookie)
                } label: {
                    Label("导入 Cookie", systemImage: "square.and.arrow.down")
                }
            } header: {
                Text("添加方式")
            }
        }
        .navigationTitle("添加账号")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .toolbar {
            if isEditingName {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { isEditingName = false }
                }
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .onSubmit { isEditingName = false }
        .sheet(item: $method, onDismiss: {
            if didAddAccount { dismiss() }
        }) { method in
            let safeLabel = DiagnosticRedaction.looksLikeCookie(accountName)
                ? ""
                : DiagnosticRedaction.sanitizeAccountLabel(accountName)
            let target = AccountSetupTarget.new(label: safeLabel)
            Group {
                switch method {
                case .webLogin:
                    LoginWebViewSheet(target: target, onAccountAdded: markAccountAdded)
                case .cookie:
                    CookieImportSheet(target: target, onAccountAdded: markAccountAdded)
                }
            }
            .appPresentationTheme()
        }
    }

    private func choose(_ method: Method) {
        isEditingName = false
        self.method = method
    }

    private func markAccountAdded() {
        didAddAccount = true
    }
}

private extension View {
    @ViewBuilder
    func compatOnChange<V: Equatable>(of value: V, perform action: @escaping (V) -> Void) -> some View {
        if #available(iOS 17.0, *) {
            onChange(of: value) { _, newValue in
                action(newValue)
            }
        } else {
            onChange(of: value, perform: action)
        }
    }
}
