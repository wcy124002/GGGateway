import SwiftUI

struct TransientMessage: Identifiable {
    let id = UUID()
    let text: String
}

extension View {
    func dismissMessage(_ message: Binding<TransientMessage?>, after delay: Duration = .seconds(1.5)) -> some View {
        let id = message.wrappedValue?.id
        return task(id: id) {
            guard let id else { return }
            do { try await Task.sleep(for: delay) }
            catch { return }
            guard !Task.isCancelled, message.wrappedValue?.id == id else { return }
            withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { message.wrappedValue = nil }
        }
    }
}
